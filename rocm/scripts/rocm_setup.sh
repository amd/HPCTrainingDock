#!/bin/bash

# Capture this script's absolute path BEFORE any cd, so the inline
# git-provenance block lower down can resolve the script in the repo
# even after the build has cd'd into a temp dir. (BASH_SOURCE[0] is
# whatever path was used to invoke the script -- often relative when
# called from main_setup.sh -- so we absolutize it once, here.)
LEAF_SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P)/$(basename "${BASH_SOURCE[0]}")"

# Variables controlling setup process
: ${ROCM_VERSION:="7.2.4"}
# Delta-release support: when set, the named ROCm version is installed FIRST and
# then ${ROCM_VERSION} is layered on top, merged into /opt/rocm-${ROCM_VERSION}.
# See: ROCm 7.2.2 release notes (https://github.com/ROCm/ROCm/releases/tag/rocm-7.2.2)
# for the canonical example of a "delta release" that ships only a few packages
# and is intended to overlay an existing base install.
: ${BASE_ROCM_VERSION:=""}
# When set, a tombstone modulefile is emitted at rocm/${SUPERSEDES_VERSION}.lua
# that prints a deprecation LmodMessage and load()s rocm/${ROCM_VERSION}.
: ${SUPERSEDES_VERSION:=""}
REPLACE=0
MODULE_PATH=/etc/lmod/modules/ROCm
#if [[ ! "${MODULEPATH}" == *"/etc/lmod/modules/ROCm"* ]]; then
#   MODULE_PATH=/etc/lmod/modules
#fi

INCLUDE_TOOLS=0
# Autodetect defaults
DISTRO=`cat /etc/os-release | grep '^NAME' | sed -e 's/NAME="//' -e 's/"$//' | tr '[:upper:]' '[:lower:]' `
DISTRO_VERSION=`cat /etc/os-release | grep '^VERSION_ID' | sed -e 's/VERSION_ID="//' -e 's/"$//' | tr '[:upper:]' '[:lower:]' `
DISTRO_CODENAME=`cat /etc/os-release | grep '^VERSION_CODENAME' | sed -e 's/VERSION_CODENAME=//' -e 's/"$//' | tr '[:upper:]' '[:lower:]' `

RHEL_COMPATIBLE=0
if [[ "${DISTRO}" = "red hat enterprise linux" || "${DISTRO}" = "rocky linux" || "${DISTRO}" == "almalinux" ]]; then
   RHEL_COMPATIBLE=1
fi

# Cray-system module flavor. On a Cray PE (HPE Cray) system the site modulefiles
# are classic Tcl (produced with craypkg-gen) and the module command cannot read
# Lmod .lua modulefiles. When targeting such a system we emit Tcl modulefiles
# modeled on the site /opt/modulefiles/{amd,rocm} layout instead of .lua.
#
# "Cray-ness" is a property of the TARGET, not necessarily the build host: the
# Docker/Podman build runs in a non-Cray container, so on-host autodetection
# would never fire there. We therefore honor an explicit override
# (CRAY_SYSTEM=1 in the environment, or --cray-modules on the command line) and
# fall back to autodetecting a Cray host (/opt/cray/pe, /etc/cray-release,
# $CRAYPE_VERSION) when no override is given.
: ${CRAY_SYSTEM:=""}

SUDO="sudo"
DEB_FRONTEND="DEBIAN_FRONTEND=noninteractive"

if [  -f /.singularity.d/Singularity ]; then
   SUDO=""
   DEB_FRONTEND=""
fi

# PKG_SUDO is independent of the install-path-derived SUDO: apt/dnf
# operate on root-owned /var/lib/{apt,dpkg,rpm} regardless of where the
# package files end up. See openmpi_setup.sh / audit_2026_05_01.md
# Issue 2.
PKG_SUDO=$([ "${EUID:-$(id -u)}" -eq 0 ] && echo "" || echo "sudo")


usage()
{
   echo "Usage:"
   echo "  --replace default off"
   echo "  --amdgpu-gfxmodel [ AMDGPU_GFXMODEL ] default autodetected "
   echo "  --rocm-version [ ROCM_VERSION ] default $ROCM_VERSION "
   echo "  --base-rocm-version [ VER ] for delta releases: install <VER> first, then merge $ROCM_VERSION on top (default: '')"
   echo "  --supersedes [ VER ] write a tombstone rocm/<VER>.lua that redirects to rocm/$ROCM_VERSION (default: '')"
   echo "  --python-version [ PYTHON_VERSION ] Python3 minor version, default not set"
   echo "  --module-path [ MODULE_PATH ] default $MODULE_PATH "
   echo "  --include-tools [INCLUDE_TOOLS] default $INCLUDE_TOOLS "
   echo "  --cray-modules: emit Cray-style Tcl modulefiles instead of Lmod .lua (also via CRAY_SYSTEM=1; autodetected on Cray PE hosts)"
   echo "  --help: this usage information"
   exit 1
}

send-error()
{
   usage
   echo -e "\nError: ${@}"
   exit 1
}

reset-last()
{
   last() { send-error "Unsupported argument :: ${1}"; }
}

n=0
while [[ $# -gt 0 ]]
do
   case "${1}" in
      "--help")
         usage
	 ;;
      "--amdgpu-gfxmodel")
          shift
          AMDGPU_GFXMODEL=${1}
          reset-last
          ;;
      "--module-path")
          shift
          MODULE_PATH=${1}
          reset-last
          ;;
      "--replace")
          REPLACE=1
          reset-last
          ;;
      "--rocm-version")
          shift
          ROCM_VERSION=${1}
          reset-last
          ;;
      "--base-rocm-version")
          shift
          BASE_ROCM_VERSION=${1}
          reset-last
          ;;
      "--supersedes")
          shift
          SUPERSEDES_VERSION=${1}
          reset-last
          ;;
      "--python-version")
          shift
          PYTHON_VERSION=${1}
          reset-last
          ;;
      "--include-tools")
          shift
          INCLUDE_TOOLS=${1}
          reset-last
          ;;
      "--cray-modules")
          CRAY_SYSTEM=1
          reset-last
          ;;
      "--*")
          send-error "Unsupported argument at position $((${n} + 1)) :: ${1}"
          ;;
      *)
          last ${1}
          ;;
   esac
   n=$((${n} + 1))
   shift
done

version-set()
{
   VERSION_MAJOR=$(echo ${DISTRO_VERSION} | sed 's/\./ /g' | awk '{print $1}')
   VERSION_MINOR=$(echo ${DISTRO_VERSION} | sed 's/\./ /g' | awk '{print $2}')
   VERSION_PATCH=$(echo ${DISTRO_VERSION} | sed 's/\./ /g' | awk '{print $3}')

   ROCM_MAJOR=$(echo ${ROCM_VERSION} | sed 's/\./ /g' | awk '{print $1}')
   ROCM_MINOR=$(echo ${ROCM_VERSION} | sed 's/\./ /g' | awk '{print $2}')
   ROCM_PATCH=$(echo ${ROCM_VERSION} | sed 's/\./ /g' | awk '{print $3}')
   if [ -n "${ROCM_PATCH}" ]; then
       ROCM_VERSN=$(( (${ROCM_MAJOR}*10000)+(${ROCM_MINOR}*100)+(${ROCM_PATCH}) ))
       ROCM_SEP="."
   else
       ROCM_VERSN=$(( (${ROCM_MAJOR}*10000)+(${ROCM_MINOR}*100) ))
       ROCM_SEP=""
   fi

   if [ "x${ROCM_PATCH}" == "x" ]; then
      AMDGPU_INSTALL_VERSION=${ROCM_MAJOR}.${ROCM_MINOR}.${ROCM_MAJOR}0${ROCM_MINOR}00-1
      AMDGPU_ROCM_VERSION=${ROCM_MAJOR}.${ROCM_MINOR}
   elif [ "${ROCM_PATCH}" == "0" ]; then
      AMDGPU_INSTALL_VERSION=${ROCM_MAJOR}.${ROCM_MINOR}.${ROCM_MAJOR}0${ROCM_MINOR}0${ROCM_PATCH}-1
      AMDGPU_ROCM_VERSION=${ROCM_MAJOR}.${ROCM_MINOR}
   else
      if [[ "${ROCM_MAJOR}" == "6" ]]; then
         AMDGPU_INSTALL_VERSION=${ROCM_MAJOR}.${ROCM_MINOR}.${ROCM_MAJOR}0${ROCM_MINOR}0${ROCM_PATCH}-1
      else
         AMDGPU_INSTALL_VERSION=${ROCM_MAJOR}.${ROCM_MINOR}.${ROCM_PATCH}.${ROCM_MAJOR}0${ROCM_MINOR}0${ROCM_PATCH}-1
      fi
      AMDGPU_ROCM_VERSION=${ROCM_MAJOR}.${ROCM_MINOR}.${ROCM_PATCH}
   fi
}

# Resolve the path to the delta-release registry file (checked into the repo
# at bare_system/rocm_delta_releases.conf). LEAF_SCRIPT_PATH is captured at
# the top of this file, so this works whether rocm_setup.sh is invoked from
# the host or from inside the build container (which has the repo ADDed at
# /home/sysadmin/{bare_system,rocm,...}).
DELTA_RELEASES_CONF="$(cd "$(dirname "${LEAF_SCRIPT_PATH}")/../../bare_system" 2>/dev/null && pwd)/rocm_delta_releases.conf"

# Look up a ROCm version in the delta-release registry. Echoes the cached base
# version on stdout if the version is known; returns non-zero otherwise.
delta-release-lookup()
{
   local _ver="$1"
   [ -f "${DELTA_RELEASES_CONF}" ] || return 1
   awk -F= -v v="${_ver}" '
      /^[[:space:]]*#/ {next}
      /^[[:space:]]*$/ {next}
      $1 == v {print $2; found=1; exit}
      END {exit !found}
   ' "${DELTA_RELEASES_CONF}"
}

# Informational check: count how many leaf packages AMD's meta-packages would
# pull for ${ROCM_VERSION}. Full releases land at ~90; delta releases at ~4.
# Threshold of 20 separates them with a wide safety margin.
#
# Reads bare_system/rocm_delta_releases.conf FIRST to avoid an apt query for
# already-registered versions. When a delta is detected for an unregistered
# version, prints the exact line to append to the conf file so the next run
# skips this work.
#
# Effects: log lines only. Does not modify build behavior -- the build is
# driven by --base-rocm-version / --supersedes passed by the caller (the
# sweep, run_rocm_build.sh, or a human).
detect_release_type()
{
   local _ver="${1:-${ROCM_VERSION}}"
   local _cached
   if _cached="$(delta-release-lookup "${_ver}")"; then
      echo "[rocm_setup] release-type: ${_ver} is a known delta release (base=${_cached}, cached in ${DELTA_RELEASES_CONF})"
      return 0
   fi

   # Not in registry; run apt's resolver to count what would actually install.
   # Only meaningful when apt is configured AND the ${_ver} repo is reachable.
   if ! command -v apt-get >/dev/null 2>&1; then
      echo "[rocm_setup] release-type: apt-get not present; skipping resolver check for ${_ver}"
      return 0
   fi
   local _metas=(rocm rocm-dev rocm-hip-sdk rocm-hip-libraries \
                 rocm-developer-tools rocm-ml-sdk rocm-openmp-sdk \
                 rocm-opencl-sdk rocm-language-runtime)
   local _args=()
   for _m in "${_metas[@]}"; do
      apt-cache show "${_m}${_ver}" >/dev/null 2>&1 && _args+=("${_m}${_ver}")
   done
   if [ ${#_args[@]} -eq 0 ]; then
      echo "[rocm_setup] release-type: no meta packages found in apt cache for ${_ver}; skipping resolver check"
      return 0
   fi
   local _count
   _count=$(${PKG_SUDO} apt-get install -s -y "${_args[@]}" 2>/dev/null \
            | grep -cE "^Inst [^ ]+${_ver}( |\.)")
   echo "[rocm_setup] release-type: apt resolver would install ${_count} package(s) tagged ${_ver}"
   if [ "${_count}" -lt 20 ] && [ "${_count}" -gt 0 ]; then
      # Heuristic for the base: prior patch in the same MAJOR.MINOR series.
      local _maj _min _pat _base="?"
      _maj=$(echo "${_ver}" | awk -F. '{print $1}')
      _min=$(echo "${_ver}" | awk -F. '{print $2}')
      _pat=$(echo "${_ver}" | awk -F. '{print $3}')
      if [ -n "${_pat}" ] && [ "${_pat}" -gt 0 ] 2>/dev/null; then
         _base="${_maj}.${_min}.$((_pat - 1))"
      fi
      echo "[rocm_setup] NOTICE: ROCm ${_ver} appears to be a delta release (resolver returned ${_count} packages)."
      echo "[rocm_setup] To cache this finding, add the following line to bare_system/rocm_delta_releases.conf:"
      echo "[rocm_setup]     ${_ver}=${_base}"
      echo "[rocm_setup] Future builds will then skip this detection step."
   fi
   return 0
}

rocm-repo-dist-set()
{
   if [ "${DISTRO}" = "ubuntu" ]; then
       DISTRO_CODENAME=`cat /etc/os-release | grep '^VERSION_CODENAME' | sed -e 's/VERSION_CODENAME="//' -e 's/"$//' | tr '[:upper:]' '[:lower:]' `
       ROCM_REPO_DIST=${DISTRO_CODENAME}
   elif [[ "${RHEL_COMPATIBLE}" == 1 ]]; then
       rhel-set
   elif [ "${DISTRO}" = "opensuse" ]; then
       opensuse-set
   fi
}

rhel-set()
{
   if [ -z "${VERSION_MINOR}" ]; then
       send-error "Please provide a major and minor version of the OS. Supported: >= 8.7, <= 9.1"
   fi

   # Components used to create the sub-URL below
   #   set <OS-DISTRO_VERSION> in amdgpu-install/<ROCM-VERSION>/rhel/<OS-DISTRO_VERSION>
   RPM_PATH=${VERSION_MAJOR}.${VERSION_MINOR}
   RPM_TAG=".el${VERSION_MAJOR}"

   # set the sub-URL in https://repo.radeon.com/amdgpu-install/<sub-URL>
   case "${ROCM_VERSION}" in
       5.4 | 5.4.*)
           ROCM_RPM=${ROCM_VERSION}/rhel/${RPM_PATH}/amdgpu-install-${ROCM_MAJOR}.${ROCM_MINOR}.${ROCM_VERSN}-1${RPM_TAG}.noarch.rpm
           ;;
       5.3 | 5.3.*)
           ROCM_RPM=${ROCM_VERSION}/rhel/${RPM_PATH}/amdgpu-install-${ROCM_MAJOR}.${ROCM_MINOR}.${ROCM_VERSN}-1${RPM_TAG}.noarch.rpm
           ;;
       5.2 | 5.2.* | 5.1 | 5.1.* | 5.0 | 5.0.* | 4.*)
           send-error "Invalid ROCm version ${ROCM_VERSION}. Supported: >= 5.3.0, <= 5.4.x"
           ;;
       0.0)
           ;;
       *)
           send-error "Unsupported combination :: ${DISTRO}-${DISTRO_VERSION} + ROCm ${ROCM_VERSION}"
           ;;
   esac

   # use Rocky Linux as a base image for RHEL builds
   DISTRO_BASE_IMAGE=rockylinux

}

opensuse-set()
{
   case "${DISTRO_VERSION}" in
       15.*)
           DISTRO_IMAGE="opensuse/leap"
           echo "DISTRO_IMAGE: ${DISTRO_IMAGE}"
           ;;
       *)
           send-error "Invalid opensuse version ${DISTRO_VERSION}. Supported: 15.x"
           ;;
   esac
   case "${ROCM_VERSION}" in
       5.4 | 5.4.*)
           ROCM_RPM=${ROCM_VERSION}/sle/${DISTRO_VERSION}/amdgpu-install-${ROCM_MAJOR}.${ROCM_MINOR}.${ROCM_VERSN}-1.noarch.rpm
           ;;
       5.3 | 5.3.*)
           ROCM_RPM=${ROCM_VERSION}/sle/${DISTRO_VERSION}/amdgpu-install-${ROCM_MAJOR}.${ROCM_MINOR}.${ROCM_VERSN}-1.noarch.rpm
           ;;
       5.2 | 5.2.*)
           ROCM_RPM=22.20${ROCM_SEP}${ROCM_PATCH}/sle/${DISTRO_VERSION}/amdgpu-install-22.20.${ROCM_VERSN}-1.noarch.rpm
           ;;
       5.1 | 5.1.*)
           ROCM_RPM=22.10${ROCM_SEP}${ROCM_PATCH}/sle/15/amdgpu-install-22.10${ROCM_SEP}${ROCM_PATCH}.${ROCM_VERSN}-1.noarch.rpm
           ;;
       5.0 | 5.0.*)
           ROCM_RPM=21.50${ROCM_SEP}${ROCM_PATCH}/sle/15/amdgpu-install-21.50${ROCM_SEP}${ROCM_PATCH}.${ROCM_VERSN}-1.noarch.rpm
           ;;
       4.5 | 4.5.*)
           ROCM_RPM=21.40${ROCM_SEP}${ROCM_PATCH}/sle/15/amdgpu-install-21.40${ROCM_SEP}${ROCM_PATCH}.${ROCM_VERSN}-1.noarch.rpm
           ;;
       0.0)
           ;;
       *)
           send-error "Unsupported combination :: ${DISTRO}-${DISTRO_VERSION} + ROCm ${ROCM_VERSION}"
       ;;
   esac
   PERL_REPO="SLE_${VERSION_MAJOR}_SP${VERSION_MINOR}"
}

if [[ "${RHEL_COMPATIBLE}" == 1 ]]; then
   ROCM_REPO_DIST=${DISTRO_VERSION}
else
   ROCM_REPO_DIST=`lsb_release -c | cut -f2`
fi

#echo "After autodetection"
#echo "DISTRO is $DISTRO"
#echo "DISTRO_VERSION is $DISTRO_VERSION"
#echo ""

#echo "ROCM_VERSION is $ROCM_VERSION"
#echo ""
#echo "ROCM_REPO_DIST is $ROCM_REPO_DIST"
#echo ""

# This sets variations of the ROCM_VERSION needed by installers
# AMDGPU_ROCM_VERSION
# AMDGPU_INSTALL_VERSION
version-set

# ROCm 7.12+ (the TheRock preview stream -- 7.12.0, 7.13.0 -- plus GA
# 7.14+ releases) uses a fundamentally different package distribution
# from the legacy 5.x-7.2 stream. Note that 7.12+ are NOT published on
# repo.radeon.com at all (the legacy amdgpu-install path 404s for them);
# they exist ONLY on the new repo.amd.com apt repos below, which is why
# the gate must catch 7.12+ and route them here:
#   * apt source lives at repo.amd.com/rocm/<repo>/<distro> where <repo>
#     is version-selected (see ROCM_PREVIEW_REPO in the branch below):
#       - packages-multi-arch  for GA 7.14+ (per-target suffixes, e.g. gfx942)
#       - packages             for 7.12/7.13 preview (gfx-family suffixes)
#     NOT repo.radeon.com/rocm/apt/<X.Y.Z>; the legacy host has no 7.12+ tree.
#   * GPG key at repo.amd.com/rocm/<repo>/gpg/rocm.gpg, installed to
#     /etc/apt/keyrings/amdrocm.gpg (separate keyring filename from the
#     legacy /etc/apt/keyrings/rocm.gpg so the two can coexist).
#   * amdgpu-install (series 31.30) is bypassed -- it builds malformed
#     package names for this tree; we apt-install the amdrocm-core-sdk<X.Y>
#     meta directly. Package names are gfx-tagged (e.g. amdrocm7.13-gfx94x
#     on packages/, amdrocm-core-sdk7.14-gfx942 on packages-multi-arch/).
#   * Packages install into /opt/rocm/core-<X.Y>/ (NOT /opt/rocm-<X.Y.Z>/).
#     We add compatibility symlinks below so the rest of this script and
#     all downstream rocm/, extras/, comm/, tools/ scripts that hard-code
#     /opt/rocm-${ROCM_VERSION} continue to work unmodified.
#   * Delta-release (--base-rocm-version) flow does not apply: AMD does
#     not currently ship deltas in this stream; we force it off.
#   * The legacy INCLUDE_TOOLS apt-install of omnitrace/rocprofiler-systems/
#     rocprof-compute does not apply: those packages do not exist under
#     the legacy names in the new repo. We force INCLUDE_TOOLS=0 here;
#     the rocm_patches.sh rocprof-compute overlay supplies the tool.
#
# Reference: https://rocm.docs.amd.com/en/7.13.0-preview/install/rocm.html
IS_ROCM_PREVIEW=0
ROCM_MAJORMINOR=""
if [ "$(printf '%s\n' "7.12" "${ROCM_VERSION}" | sort -V | head -n1)" = "7.12" ]; then
   IS_ROCM_PREVIEW=1
   ROCM_MAJORMINOR=$(echo "${ROCM_VERSION}" | awk -F. '{print $1"."$2}')
   if [ -n "${BASE_ROCM_VERSION}" ]; then
      echo "[rocm_setup] NOTE: --base-rocm-version=${BASE_ROCM_VERSION} is not applicable to ROCm 7.12+ preview; clearing it"
      BASE_ROCM_VERSION=""
   fi
fi

# If the caller did not specify --base-rocm-version, consult the registry.
# This makes the conf file the single source of truth: a sweep that calls
# rocm_setup.sh directly (without going through run_rocm_build_sweep.sh) still
# gets delta-release handling for any version listed in the conf.
if [ -z "${BASE_ROCM_VERSION}" ]; then
   if _cached_base="$(delta-release-lookup "${ROCM_VERSION}" 2>/dev/null)"; then
      echo "[rocm_setup] delta-release auto-config: ROCM_VERSION=${ROCM_VERSION} found in ${DELTA_RELEASES_CONF}; setting BASE_ROCM_VERSION=${_cached_base} SUPERSEDES_VERSION=${_cached_base}"
      BASE_ROCM_VERSION="${_cached_base}"
      [ -z "${SUPERSEDES_VERSION}" ] && SUPERSEDES_VERSION="${_cached_base}"
   fi
fi

echo ""
echo "=================================="
echo "Starting ROCm Install with"
echo "DISTRO: $DISTRO"
echo "DISTRO_VERSION: $DISTRO_VERSION"
echo "ROCM_REPO_DIST: $ROCM_REPO_DIST"
echo "ROCM_VERSION: $ROCM_VERSION"
echo "AMDGPU_ROCM_VERSION: $AMDGPU_ROCM_VERSION"
echo "AMDGPU_INSTALL_VERSION: $AMDGPU_INSTALL_VERSION"
echo "BASE_ROCM_VERSION: ${BASE_ROCM_VERSION:-<none>}"
echo "SUPERSEDES_VERSION: ${SUPERSEDES_VERSION:-<none>}"
echo "=================================="
echo ""

AMDGPU_GFXMODEL_STRING=`echo ${AMDGPU_GFXMODEL} | sed -e 's/;/_/g'`
CACHE_FILES=/CacheFiles/${DISTRO}-${DISTRO_VERSION}-rocm-${ROCM_VERSION}-${AMDGPU_GFXMODEL_STRING}

if [[ -d "/opt/rocm-${ROCM_VERSION}" ]] && [[ "${REPLACE}" == "0" ]] ; then
   echo "There is a previous installation and the replace flag is false"
   echo "  use --replace to request replacing the current installation"
   exit
fi

INSTALL_PATH=/opt/rocm-${ROCM_VERSION}

   if [[ -d "${INSTALL_PATH}" ]] && [[ "${REPLACE}" != "0" ]] ; then
      ${SUDO} rm -rf ${INSTALL_PATH}
   fi

   # Delta-release mode bypasses the cache: a cached tarball at
   # ${CACHE_FILES}/rocm-${ROCM_VERSION}.tgz may be a previous build that
   # predates the base+delta merge logic (e.g. ROCm 7.2.2's broken ~8GB
   # delta-only install), so always go through the fresh amdgpu-install +
   # merge path when --base-rocm-version is set. Also nuke the stale tarball
   # so deploy_package.sh rewrites it from the merged tree.
   if [[ -n "${BASE_ROCM_VERSION}" ]] && [[ -f ${CACHE_FILES}/rocm-${ROCM_VERSION}.tgz ]]; then
      echo "[rocm_setup] delta-release mode: removing stale cached tarball ${CACHE_FILES}/rocm-${ROCM_VERSION}.tgz to force a fresh base+delta+merge build"
      ${SUDO} rm -f "${CACHE_FILES}/rocm-${ROCM_VERSION}.tgz"
   fi

   if [[ -z "${BASE_ROCM_VERSION}" ]] && [[ -f ${CACHE_FILES}/rocm-${ROCM_VERSION}.tgz ]]; then
      echo ""
      echo "============================"
      echo " Installing Cached ROCm"
      echo "============================"
      echo ""

      #install the cached version
      echo "cached file is ${CACHE_FILES}/rocm-${ROCM_VERSION}.tgz"
      cd /opt
      ${SUDO} tar -xzf ${CACHE_FILES}/rocm-${ROCM_VERSION}.tgz
      ${SUDO} chown -R root:root ${INSTALL_PATH}
      if [ "${USER}" != "sysadmin" ]; then
         ${SUDO} rm ${CACHE_FILES}/rocm-${ROCM_VERSION}.tgz
      fi
      # update-alternatives registration disabled (2026-05-19).
      #
      # The ROCM_ALTERNATIVES_BIN_LIST below was curated for ROCm 5.x-7.2
      # and unconditionally registers /usr/bin -> /opt/rocm-${ROCM_VERSION}/bin
      # for every entry. ROCm 7.13's package layout drops the .bin/.pl
      # hipcc/hipconfig variants, retires the roc-obj* legacy obj utilities,
      # and replaces rocprof/rocprofv2/rocsys with the rocprofiler-sdk
      # entrypoints -- producing 14 non-fatal `update-alternatives: error:
      # alternative path ... doesn't exist` lines in slurm-10068-rocm-sweep.out.
      # The user-facing tools we actually expose go through the modulefile
      # PATH prepend (base/bin), so the /usr/bin alternatives links were
      # never load-bearing in this build path. Comment out to silence the
      # noise and avoid registering links that may become stale across
      # version swaps.
      #
      # ROCM_ALTERNATIVES_BIN_LIST="amd-smi clinfo hipcc hipcc.bin hipcc_cmake_linker_helper hipcc.pl hipconfig hipconfig.bin hipconfig.pl hipconvertinplace-perl.sh hipconvertinplace.sh hipdemangleatp hipexamine-perl.sh hipexamine.sh hipify-clang hipify-perl roccoremerge rocgdb rocm_agent_enumerator rocminfo rocm-smi roc-obj roc-obj-extract roc-obj-ls rocprof rocprofv2 rocsys"
      # for file in $ROCM_ALTERNATIVES_BIN_LIST
      # do
      #    ${SUDO} update-alternatives --install /usr/bin/$file $file /opt/rocm-${ROCM_VERSION}/bin/$file 100
      # done
      # ${SUDO} update-alternatives --install /opt/rocm rocm /opt/rocm-${ROCM_VERSION} 100
      :  # explicit no-op so the surrounding `if`-branch is non-empty

   else

      if [[ "${IS_ROCM_PREVIEW}" == "1" ]]; then
         # ------------------------------------------------------------------
         # ROCm 7.12+ TECH PREVIEW INSTALL PATH (TheRock stream: 7.12, 7.13, ...)
         # ------------------------------------------------------------------
         # Sourced from https://rocm.docs.amd.com/en/7.13.0-preview/install/rocm.html
         # (fam=instinct, i=pkgman). Supported on BOTH Ubuntu (apt) and
         # RHEL-compatible distros -- RHEL / Rocky / AlmaLinux (dnf); the version/
         # gfx/meta selection is distro-agnostic and shared, with only the package
         # manager, dist tag and repo registration differing per branch below.
         # Distinct from the legacy 5.x-7.2 install flow because:
         #   * Different repository host       (repo.amd.com vs repo.radeon.com)
         #   * Different keyring filename      (amdrocm.gpg vs rocm.gpg)
         #   * Different installer series      (31.30   vs   X.Y matching ROCm)
         #   * Required --rocmrelease=X.Y      (short form, e.g. 7.13, NOT 7.13.0)
         #   * Required --gfxversion=<suffix>  (see ROCM_PREVIEW_REPO below)
         #   * Different install root          (/opt/rocm/core-X.Y/ vs /opt/rocm-X.Y.Z/)
         #
         # VERSION-AWARE REPO SELECTION: the amdrocm-core-sdk<X.Y>-<suffix> meta
         # name is shared across all streams, but the HOST, PATH and signing-key
         # differ by version. 7.12/7.13 live on repo.amd.com/rocm/packages (gfx
         # FAMILY suffixes, e.g. amdrocm-core-sdk7.13-gfx94x); 7.14 on repo.amd.com/
         # rocm/packages-multi-arch (specific gfx target); 10.0+ on the redesigned
         # stable.repo.amd.com/rocm/core/packages (specific gfx target, new key
         # path). The full coordinate table + sort -V gates are in the
         # ROCM_PREVIEW_HOST/REPO_PATH/GPG_URL block below.
         #
         # We layer compatibility symlinks at the end so the rest of this
         # script (modulefile generation, amdclang autodetection, etc.) and
         # all downstream package scripts continue to use /opt/rocm-${ROCM_VERSION}
         # paths unmodified.
         echo ""
         echo "============================================================"
         echo " ROCm 7.12+ TECH PREVIEW install path"
         echo " ROCM_VERSION=${ROCM_VERSION}, ROCM_MAJORMINOR=${ROCM_MAJORMINOR}"
         echo "============================================================"
         echo ""

         # ---- Version-aware repo + gfx suffix + meta package (distro-agnostic) --
         # These depend only on the ROCm version and the requested gfx target, so
         # compute them ONCE here; the apt (Ubuntu) and dnf (RHEL) branches below
         # share the resulting ROCM_PREVIEW_REPO / ROCM_PREVIEW_GFX / ROCM_PREVIEW_META.
         #
         # Repo COORDINATES by version. THREE regimes now exist, differing in
         # host, path AND signing-key URL (sort -V gates: ROCM_VERSION >= V iff
         # V is the first line of `printf 'V\n<ver>\n' | sort -V`):
         #   * 7.12/7.13 preview -> repo.amd.com/rocm/packages
         #                          key rocm/packages/gpg/rocm.gpg, gfx FAMILY suffix
         #   * 7.14 GA (multi)   -> repo.amd.com/rocm/packages-multi-arch
         #                          key rocm/packages-multi-arch/gpg/rocm.gpg, SPECIFIC gfx
         #   * >= 10.0 GA (core) -> stable.repo.amd.com/rocm/core/packages
         #                          key rocm/gpg/packages.gpg, SPECIFIC gfx
         # The 10.0 "unified / ROCm Core SDK" GA moved OFF repo.amd.com/rocm/
         # packages-multi-arch (which tops out at 7.14) to the redesigned
         # stable.repo.amd.com/rocm/core/packages tree with a new signing-key path
         # (rocm/gpg/packages.gpg). Bare repo.amd.com 403s on the core/ path; the
         # stable.repo.amd.com host is required. The meta-package name is unchanged
         # (amdrocm-core-sdk<X.Y>-<gfx>, e.g. amdrocm-core-sdk10.0-gfx942) and the
         # install still drops into /opt/rocm/core-<X.Y>. Prior to this branch the
         # >=7.14 path pointed 10.0.0 at packages-multi-arch and apt 404'd the
         # (real, but elsewhere-published) package -- see slurm-19226-rocm-sweep.out.
         # Ref: https://rocm.docs.amd.com/en/docs-10.0.0/install/rocm.html
         ROCM_PREVIEW_SPECIFIC_GFX=0
         if [ "$(printf '%s\n' "10.0" "${ROCM_VERSION}" | sort -V | head -n1)" = "10.0" ]; then
            ROCM_PREVIEW_REPO="core/packages"
            ROCM_PREVIEW_HOST="stable.repo.amd.com"
            ROCM_PREVIEW_REPO_PATH="rocm/core/packages"
            ROCM_PREVIEW_GPG_URL="https://stable.repo.amd.com/rocm/gpg/packages.gpg"
            ROCM_PREVIEW_SPECIFIC_GFX=1
         elif [ "$(printf '%s\n' "7.14" "${ROCM_VERSION}" | sort -V | head -n1)" = "7.14" ]; then
            ROCM_PREVIEW_REPO="packages-multi-arch"
            ROCM_PREVIEW_HOST="repo.amd.com"
            ROCM_PREVIEW_REPO_PATH="rocm/packages-multi-arch"
            ROCM_PREVIEW_GPG_URL="https://repo.amd.com/rocm/packages-multi-arch/gpg/rocm.gpg"
            ROCM_PREVIEW_SPECIFIC_GFX=1
         else
            ROCM_PREVIEW_REPO="packages"
            ROCM_PREVIEW_HOST="repo.amd.com"
            ROCM_PREVIEW_REPO_PATH="rocm/packages"
            ROCM_PREVIEW_GPG_URL="https://repo.amd.com/rocm/packages/gpg/rocm.gpg"
         fi
         echo "[rocm_setup] preview: using repo https://${ROCM_PREVIEW_HOST}/${ROCM_PREVIEW_REPO_PATH} for ROCm ${ROCM_VERSION}"

         # AMDGPU_GFXMODEL is a semicolon-separated list like "gfx942" or
         # "gfx942;gfx90a". Use the first ;-separated target as the install gfx;
         # operators wanting multi-target should run separate builds. The package
         # SUFFIX depends on which repo we selected:
         #   * packages-multi-arch (GA 7.14+): packages are tagged with the SPECIFIC
         #     gfx target (e.g. amdrocm-core-sdk7.14-gfx942) -> use it verbatim.
         #   * packages (7.12/7.13 preview): packages are tagged with the gfx FAMILY,
         #     not the specific target:
         #       gfx94x  (covers gfx940/gfx941/gfx942/gfx94X => MI300A/X)
         #       gfx95x  (covers gfx950 family)
         #       gfx101x (covers gfx1010/gfx1011/gfx1012/...)
         #       gfx103x (covers gfx1030/gfx1031/...)
         #       gfx110x (covers gfx1100/gfx1101/gfx1102/gfx1103)
         #       gfx120x (covers gfx1200/gfx1201)
         #     Some gfx names have their own package and are NOT collapsed into a
         #     family: gfx908, gfx90a, gfx950, gfx1150, gfx1151, gfx1152.
         _first_gfx="${AMDGPU_GFXMODEL%%;*}"
         if [ -z "${_first_gfx}" ]; then
            send-error "ROCm ${ROCM_VERSION} preview: AMDGPU_GFXMODEL is empty; cannot pick gfx package suffix"
         fi
         if [ "${ROCM_PREVIEW_SPECIFIC_GFX}" = "1" ]; then
            # Specific target verbatim (e.g. gfx942, gfx950, gfx90a, gfx1100).
            # Both packages-multi-arch (7.14) and core/packages (10.0+) tag their
            # packages with the exact gfx target -- verified amdrocm-core-sdk10.0-gfx942
            # exists in stable.repo.amd.com/rocm/core/packages/ubuntu2404.
            ROCM_PREVIEW_GFX="${_first_gfx}"
         else
            case "${_first_gfx}" in
               gfx908|gfx90a|gfx950|gfx1150|gfx1151|gfx1152)
                  ROCM_PREVIEW_GFX="${_first_gfx}" ;;
               gfx94[0-9])  ROCM_PREVIEW_GFX="gfx94x"  ;;
               gfx95[0-9])  ROCM_PREVIEW_GFX="gfx95x"  ;;
               gfx101[0-9]) ROCM_PREVIEW_GFX="gfx101x" ;;
               gfx103[0-9]) ROCM_PREVIEW_GFX="gfx103x" ;;
               gfx110[0-9]) ROCM_PREVIEW_GFX="gfx110x" ;;
               gfx120[0-9]) ROCM_PREVIEW_GFX="gfx120x" ;;
               *)           ROCM_PREVIEW_GFX="${_first_gfx}" ;;
            esac
         fi
         unset _first_gfx

         # Canonical SDK meta-package. Installed directly (both branches below)
         # rather than via amdgpu-install 31.30, whose 7.13-era name construction
         # is broken -- it appends the full X.Y.Z after the gfx family and even
         # contains a typo ("amdrocm-devoper-tools7.13.0"), 404-ing every package
         # (observed in slurm-10042-rocm-sweep.out, 2026-05-19). The meta-package's
         # dependency chain transitively pulls the dev tree (amdrocm-core-dev[el]
         # => base + llvm + runtime + every -dev lib + opencl-dev),
         # amdrocm-developer-tools (profiler + smi base), amdrocm-rdc and
         # amdrocm-opencl -- equivalent coverage to the legacy amdgpu-install
         # --usecase=rocm,rocmdev,rocmdevtools,hiplibsdk,openclsdk,mlsdk. The deb
         # (Ubuntu) and rpm (RHEL) trees share this amdrocm-core-sdk<X.Y>-<suffix>
         # name (verified against the repodata Requires on both).
         ROCM_PREVIEW_META="amdrocm-core-sdk${ROCM_MAJORMINOR}-${ROCM_PREVIEW_GFX}"

         if [ "${DISTRO}" == "ubuntu" ]; then
            ${PKG_SUDO} apt-get update

            # Defeat the interactive tzdata "Geographic area:" prompt that
            # amdgpu-install (via inner sudo apt-get) would otherwise hit
            # when tzdata is pulled in as a transitive dep. Same root cause
            # as in the legacy branch below; do it once here.
            echo "Etc/UTC" | ${SUDO} tee /etc/timezone > /dev/null
            ${SUDO} ln -fs /usr/share/zoneinfo/Etc/UTC /etc/localtime
            ${PKG_SUDO} DEBIAN_FRONTEND=noninteractive apt-get install -q -y tzdata
            ${PKG_SUDO} DEBIAN_FRONTEND=noninteractive dpkg-reconfigure --frontend=noninteractive tzdata

            # Prereqs (libatomic1 + libquadmath0 are called out by the
            # 7.13 docs; libdrm-dev + logrotate match the legacy branch).
            ${PKG_SUDO} DEBIAN_FRONTEND=noninteractive apt-get install -q -y \
               libdrm-dev logrotate wget gnupg ca-certificates libatomic1 libquadmath0

            # Map DISTRO_VERSION -> repo.amd.com apt dist tag.
            case "${DISTRO_VERSION}" in
               22.04*) ROCM_AMD_DIST_TAG="ubuntu2204" ;;
               24.04*) ROCM_AMD_DIST_TAG="ubuntu2404" ;;
               26.04*) ROCM_AMD_DIST_TAG="ubuntu2604" ;;
               *) send-error "ROCm ${ROCM_VERSION} preview: unsupported Ubuntu ${DISTRO_VERSION}; supported: 22.04 / 24.04 / 26.04" ;;
            esac

            # Install the new repo.amd.com GPG key into a distinct keyring
            # file (amdrocm.gpg) so it coexists with the legacy rocm.gpg
            # keyring (used by 5.x-7.2 repos at repo.radeon.com). The signing
            # key is the same across packages/ and packages-multi-arch/, but we
            # fetch it from the selected repo for consistency.
            ${SUDO} mkdir --parents --mode=0755 /etc/apt/keyrings
            wget -q -O - "${ROCM_PREVIEW_GPG_URL}" \
               | gpg --dearmor \
               | ${SUDO} tee /etc/apt/keyrings/amdrocm.gpg > /dev/null

            # Register the apt source at repo.amd.com. packages/ is single-arch
            # (instinct/radeon/ryzen, x86_64); packages-multi-arch/ carries the
            # GA 7.14+ tree (per-target suffixes). We pin arch=amd64 for our
            # x86_64 HPC builds either way.
            echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/amdrocm.gpg] https://${ROCM_PREVIEW_HOST}/${ROCM_PREVIEW_REPO_PATH}/${ROCM_AMD_DIST_TAG} stable main" \
               | ${SUDO} tee /etc/apt/sources.list.d/amdrocm-preview.list > /dev/null
            ${PKG_SUDO} apt-get update

            echo "[rocm_setup] preview: apt-get install ${ROCM_PREVIEW_META} (installing the meta-package directly, bypassing amdgpu-install)"
            ${PKG_SUDO} DEBIAN_FRONTEND=noninteractive apt-get install -q -y \
               "${ROCM_PREVIEW_META}"

         elif [[ "${RHEL_COMPATIBLE}" == 1 ]]; then
            # ---- RHEL-compatible (RHEL / Rocky / AlmaLinux) dnf preview path ----
            # Mirrors the Ubuntu apt path above against the RHEL rpm trees at
            # repo.amd.com/rocm/${ROCM_PREVIEW_REPO}/rhel<major>/x86_64/. The rpm
            # meta-package name is identical to the deb (amdrocm-core-sdk<X.Y>-<gfx>)
            # and the tree drops into the same /opt/rocm/core-<X.Y> layout, so the
            # shared layout-reconciliation below is distro-agnostic. As on Ubuntu we
            # bypass the broken amdgpu-install 31.30 and dnf the meta-package
            # directly (see the ROCM_PREVIEW_META comment above). Ref:
            # https://rocm.docs.amd.com/en/${ROCM_VERSION}.0-preview/install/rocm.html (os=rhel, i=pkgman)

            # Some ROCm -devel deps live in CodeReady Builder / CRB. Enable it
            # (repo id is `crb` on Rocky/Alma, ubi-*-codeready-builder-rpms on RHEL
            # UBI); ignore the id that does not exist here. Mirrors the legacy branch.
            ${PKG_SUDO} dnf config-manager --set-enabled crb 2>/dev/null || true
            ${PKG_SUDO} dnf config-manager --set-enabled ubi-9-codeready-builder-rpms 2>/dev/null || true
            ${PKG_SUDO} /usr/bin/crb enable 2>/dev/null || true

            # Prereqs (RHEL names): libatomic + libquadmath are called out by the
            # 7.13 docs; the rest are TLS + basic tooling. All in base/appstream.
            ${PKG_SUDO} dnf install -y \
               ca-certificates libatomic libquadmath wget

            # Map DISTRO_VERSION -> repo.amd.com rhel dist tag by MAJOR version
            # (rhel8 / rhel9 / rhel10). AlmaLinux / Rocky report 8.x / 9.x / 10.x
            # and are ABI-compatible with the matching rhel<major> rpm tree.
            case "${DISTRO_VERSION%%.*}" in
               8)  ROCM_AMD_DIST_TAG="rhel8"  ;;
               9)  ROCM_AMD_DIST_TAG="rhel9"  ;;
               10) ROCM_AMD_DIST_TAG="rhel10" ;;
               *) send-error "ROCm ${ROCM_VERSION} preview: unsupported RHEL-family version ${DISTRO_VERSION}; supported majors: 8 / 9 / 10" ;;
            esac

            # Register the dnf repo (host/path/key resolved above per stream).
            # gpgcheck=1 verifies package signatures against the ASCII-armored key
            # (ROCM_PREVIEW_GPG_URL); dnf -y auto-imports it on first use.
            ${SUDO} tee /etc/yum.repos.d/amdrocm-preview.repo > /dev/null <<AMDROCM_PREVIEW_REPO
[amdrocm-preview]
name=AMD ROCm ${ROCM_PREVIEW_REPO} (${ROCM_AMD_DIST_TAG})
baseurl=https://${ROCM_PREVIEW_HOST}/${ROCM_PREVIEW_REPO_PATH}/${ROCM_AMD_DIST_TAG}/x86_64
enabled=1
priority=50
gpgcheck=1
gpgkey=${ROCM_PREVIEW_GPG_URL}
AMDROCM_PREVIEW_REPO
            cat /etc/yum.repos.d/amdrocm-preview.repo
            ${PKG_SUDO} dnf clean expire-cache >/dev/null 2>&1 || true

            echo "[rocm_setup] preview: dnf install ${ROCM_PREVIEW_META} (installing the meta-package directly, bypassing amdgpu-install)"
            ${PKG_SUDO} dnf install -y "${ROCM_PREVIEW_META}"

         else
            send-error "ROCm ${ROCM_VERSION} preview: unsupported distro '${DISTRO}' (need ubuntu or a RHEL-compatible distro)"
         fi

         # ---- Layout reconciliation (distro-agnostic /opt operations) --------
         # The amdrocm-core-sdk* tree installs into /opt/rocm/core-${ROCM_MAJORMINOR}/
         # (preview layout) but every downstream script in this repo (modulefile
         # writer below, deploy_package.sh's `find -type d` packager, the host
         # extract phase in run_rocm_build.sh, etc.) expects the legacy
         # /opt/rocm-${ROCM_VERSION}/ layout to be a REAL directory. `find -maxdepth
         # 1 -type d` does not match symlinks, so a symlink at
         # /opt/rocm-${ROCM_VERSION} would be invisible to deploy_package.sh and
         # rocm-${ROCM_VERSION}.tgz would come out empty.
         #
         # Fix: make /opt/rocm-${ROCM_VERSION} the canonical real directory (mv the
         # freshly-installed tree there), and put a compatibility symlink back at
         # the preview drop site so any tool that hardcodes the new path still
         # resolves. Both endpoints live on the same /opt filesystem, so the mv is
         # a near-instant rename (no data copy).
         #
         # The drop-site basename is not documented stably -- the tree may use
         # /opt/rocm/core-${X.Y.Z} (matching the package version field, e.g.
         # 7.14.0-3) or /opt/rocm/core-${X.Y} (truncated to major.minor). Auto-detect
         # both. We also accept a /opt/rocm-${ROCM_VERSION} real dir in case a future
         # release skips the /opt/rocm/core-* indirection.
         NEW_ROCM_ROOT=""
         for _cand in \
            "/opt/rocm/core-${ROCM_VERSION}" \
            "/opt/rocm/core-${ROCM_MAJORMINOR}" \
            "/opt/rocm-${ROCM_VERSION}" ; do
            if [ -d "${_cand}" ] && [ ! -L "${_cand}" ]; then
               NEW_ROCM_ROOT="${_cand}"
               break
            fi
         done
         unset _cand
         if [ -z "${NEW_ROCM_ROOT}" ]; then
            echo "[rocm_setup] preview: post-install dir scan for diagnostics:"
            ls -la /opt /opt/rocm 2>&1 || true
            send-error "ROCm ${ROCM_VERSION} preview install failed: no real directory at /opt/rocm/core-{${ROCM_VERSION},${ROCM_MAJORMINOR}} or /opt/rocm-${ROCM_VERSION} after ${ROCM_PREVIEW_META} install"
         fi
         echo "[rocm_setup] preview: detected install drop at ${NEW_ROCM_ROOT}"

         if [ "${NEW_ROCM_ROOT}" != "${INSTALL_PATH}" ]; then
            if [ -e "${INSTALL_PATH}" ] && [ ! -L "${INSTALL_PATH}" ]; then
               # Stale /opt/rocm-${ROCM_VERSION} from a previous (broken) run --
               # replace it. -L guard avoids removing the symlink in the
               # re-run-same-build case.
               ${SUDO} rm -rf "${INSTALL_PATH}"
            elif [ -L "${INSTALL_PATH}" ]; then
               ${SUDO} rm -f "${INSTALL_PATH}"
            fi
            ${SUDO} mv "${NEW_ROCM_ROOT}" "${INSTALL_PATH}"
            ${SUDO} ln -sfn "${INSTALL_PATH}" "${NEW_ROCM_ROOT}"
         fi
         # Convenience llvm/ symlink (legacy layout) inside the real tree -- 7.1x
         # ships clang under lib/llvm/ so legacy callers of <root>/llvm/bin/amdclang
         # would otherwise 404. -e guards against re-creating it on a rerun.
         if [ ! -e "${INSTALL_PATH}/llvm" ] && [ -d "${INSTALL_PATH}/lib/llvm" ]; then
            ${SUDO} ln -sf lib/llvm "${INSTALL_PATH}/llvm"
         fi
         echo "[rocm_setup] preview: canonical real tree at ${INSTALL_PATH}; compat symlink ${NEW_ROCM_ROOT} -> ${INSTALL_PATH}"

         # The legacy INCLUDE_TOOLS path tries to install rocprofiler-systems /
         # rocprofiler-compute packages that do not exist under those names in the
         # new repo.amd.com stream. rocm_patches.sh's rocprof-compute overlay
         # provides the user-facing tool for 7.x anyway -- the inline step here was
         # always a no-op for >=7.1. Force off.
         INCLUDE_TOOLS=0

      else
         # ------------------------------------------------------------------
         # LEGACY ROCm 5.x-7.2 INSTALL PATH (unchanged)
         # ------------------------------------------------------------------

# if ROCM_VERSION is greater than 6.1.2, the awk command will give the ROCM_VERSION number
# if ROCM_VERSION is less than or equal to 6.1.2, the awk command result will be blank
      result=$( [ "$(printf '%s\n%s\n' "$ROCM_VERSION" "6.1.2" | sort -V | tail -n1)" != "6.1.2" ] && printf '%s' "$ROCM_VERSION" || : ) && echo $result
      if [[ "${result}" ]]; then # ROCM_VERSION >= 6.2
         INCLUDE_TOOLS=1
      fi

      if [ "${DISTRO}" == "ubuntu" ]; then
         ${PKG_SUDO} apt-get update

         # KNOWN ENV LEAK: amdgpu-install (invoked below) internally calls
         # `sudo apt-get install`, and the inner sudo strips DEBIAN_FRONTEND
         # from the outer process even when we wrap with
         # `DEBIAN_FRONTEND=... sudo amdgpu-install ...`. tzdata gets pulled
         # in as a transitive dep of ROCm packages (or of x11-common, libpq5,
         # etc. in the same install txn) and triggers an interactive
         # "Geographic area:" prompt that hangs the build forever. Pre-install
         # + pre-configure tzdata up front so dpkg never has to ask.
         #
         # Required for both delta-release and full-release builds: full
         # releases (e.g. ROCm 7.2.3) hit this on the first `amdgpu-install
         # --rocmrelease=<ver>` call below; delta releases (e.g. 7.2.2 -> 7.2.1
         # base) hit it on the base install in the BASE_ROCM_VERSION branch.
         # Doing it once here covers both paths.
         echo "[rocm_setup] pre-configuring tzdata to defeat interactive prompt during ROCm install"
         echo "Etc/UTC" | ${SUDO} tee /etc/timezone > /dev/null
         ${SUDO} ln -fs /usr/share/zoneinfo/Etc/UTC /etc/localtime
         ${PKG_SUDO} DEBIAN_FRONTEND=noninteractive apt-get install -q -y tzdata
         ${PKG_SUDO} DEBIAN_FRONTEND=noninteractive dpkg-reconfigure --frontend=noninteractive tzdata

         ${PKG_SUDO} DEBIAN_FRONTEND=noninteractive apt-get install -y libdrm-dev logrotate

         #mkdir --parents --mode=0755 /etc/apt/keyrings
         #${SUDO} mkdir --parents --mode=0755 /etc/apt/keyrings

         # The installation below makes use of an AMD provided install script

         result1=$( [ "$(printf '%s\n%s\n' "$ROCM_VERSION" "6.3.0" | sort -V | tail -n1)" != "6.3.0" ] && printf '%s' "$ROCM_VERSION" || : ) && echo "result at line 300 is ",$result1
         result2=$( [ "$(printf '%s\n%s\n' "$ROCM_VERSION" "6.3.5" | sort -V | tail -n1)" != "6.3.5" ] && printf '%s' "$ROCM_VERSION" || : ) && echo "result at line 301 is ",$result2
         if [[ "${result1}" != "$ROCM_VERSION" ]] && [[ "${result2}" ]]; then # ROCM_VERSION < 6.3.0 and > 6.3.5
            # Get the key for the ROCm software
            wget -q -O - https://repo.radeon.com/rocm/rocm.gpg.key | gpg --dearmor | ${SUDO} tee /etc/apt/keyrings/rocm.gpg > /dev/null
         fi

         # Update package list
         ${PKG_SUDO} apt-get update

         # Get the amdgpu-install script
         wget -q https://repo.radeon.com/amdgpu-install/${AMDGPU_ROCM_VERSION}/${DISTRO}/${ROCM_REPO_DIST}/amdgpu-install_${AMDGPU_INSTALL_VERSION}_all.deb

         # Run the amdgpu-install script. We have already installed the kernel driver, so use we use --no-dkms
         ${PKG_SUDO} DEBIAN_FRONTEND=noninteractive apt-get install -q -y --allow-downgrades ./amdgpu-install_${AMDGPU_INSTALL_VERSION}_all.deb

         # Delta-release support: install the base version FIRST so the delta
         # (rocm-llvm + rocm-core + rocm-device-libs only, for the 7.2.2 case)
         # has a real ROCm tree to layer onto when merged below. amdgpu-install
         # with --rocmrelease registers the corresponding apt source on the fly.
         #
         # KNOWN AMD BUG: The amdgpu-install package for ROCm 7.2.2 adds an
         # apt source for repo.radeon.com/graphics/7.2.2/ubuntu that returns
         # 404 (AMD never published a graphics driver tagged "7.2.2"; the
         # graphics tree is keyed off the AMDGPU driver version like "30.30.2"
         # instead). This makes every subsequent apt-get update -- including
         # the one amdgpu-install runs internally during --rocmrelease=<base>
         # -- fail and abort the install. Disable any broken graphics/<v>
         # source before running the base install. Safe to leave disabled
         # since we don't install graphics drivers in this build path.
         if [ -n "${BASE_ROCM_VERSION}" ]; then
            # KNOWN AMD BUG #1: The amdgpu-install package for ROCm 7.2.2 adds
            # an apt source for repo.radeon.com/graphics/7.2.2/ubuntu that
            # returns 404 (AMD never published a graphics driver tagged "7.2.2";
            # the graphics tree is keyed off the AMDGPU driver version like
            # "30.30.2" instead). This makes every subsequent apt-get update
            # fail. Disable any broken graphics/<v> source. Safe to leave
            # disabled since we don't install graphics drivers in this path.
            echo "[rocm_setup] delta-release mode: disabling broken repo.radeon.com/graphics/<v>/ubuntu apt sources before base install"
            for _src in /etc/apt/sources.list.d/*.list; do
               [ -f "${_src}" ] || continue
               if grep -qE 'repo\.radeon\.com/graphics/[^/]+/ubuntu' "${_src}"; then
                  ${SUDO} sed -i.delta-bak -E \
                     's|^(deb.*repo\.radeon\.com/graphics/[^/]+/ubuntu.*)$|# disabled by rocm_setup delta-release path: \1|' \
                     "${_src}"
                  echo "[rocm_setup]   disabled graphics source in ${_src}"
               fi
            done
            unset _src

            # KNOWN AMD BUG #2: `amdgpu-install --rocmrelease=<base>` does NOT
            # dynamically add the apt source for <base>. Only the installer's
            # own tagged version (the DELTA, e.g. 7.2.2) has a configured
            # source after `apt install amdgpu-install_<delta>.deb`. So we
            # add the BASE rocm apt source manually before the base install.
            # The GPG keyring at /etc/apt/keyrings/rocm.gpg was set up by an
            # earlier block (or by the delta amdgpu-install .deb).
            echo "[rocm_setup] delta-release mode: adding rocm/apt/${BASE_ROCM_VERSION} apt source for base install"
            if [ ! -f /etc/apt/keyrings/rocm.gpg ]; then
               ${SUDO} mkdir -p /etc/apt/keyrings
               wget -q -O - https://repo.radeon.com/rocm/rocm.gpg.key | gpg --dearmor | ${SUDO} tee /etc/apt/keyrings/rocm.gpg > /dev/null
            fi
            echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/rocm.gpg] https://repo.radeon.com/rocm/apt/${BASE_ROCM_VERSION} ${ROCM_REPO_DIST} main" \
               | ${SUDO} tee /etc/apt/sources.list.d/rocm-${BASE_ROCM_VERSION}.list > /dev/null
            ${PKG_SUDO} DEBIAN_FRONTEND=noninteractive apt-get update

            # tzdata pre-configuration to defeat the interactive
            # "Geographic area:" prompt during the base amdgpu-install is
            # done unconditionally near the top of this Ubuntu branch (see
            # the "KNOWN ENV LEAK" block earlier). No per-branch fix needed
            # here.

            echo "[rocm_setup] delta-release mode: pre-installing base ROCm ${BASE_ROCM_VERSION} before ${ROCM_VERSION}"
            ${PKG_SUDO} DEBIAN_FRONTEND=noninteractive amdgpu-install -q -y \
               --usecase=hiplibsdk,rocmdev,rocmdevtools,lrt,openclsdk,openmpsdk,mlsdk \
               --no-dkms --rocmrelease=${BASE_ROCM_VERSION}
            if [ ! -d "/opt/rocm-${BASE_ROCM_VERSION}" ]; then
               send-error "Base ROCm install failed: /opt/rocm-${BASE_ROCM_VERSION} not present after amdgpu-install"
            fi
         fi
      elif [[ "${RHEL_COMPATIBLE}" == 1 ]]; then
	 # CRB repo id is `crb` on rocky/alma but `ubi-9-codeready-builder-rpms`
	 # on Red Hat UBI; enable whichever exists (ignore the absent one).
	 ${PKG_SUDO} dnf config-manager --set-enabled crb 2>/dev/null || true
	 ${PKG_SUDO} dnf config-manager --set-enabled ubi-9-codeready-builder-rpms 2>/dev/null || true
	 ${PKG_SUDO} /usr/bin/crb enable 2>/dev/null || true
         ${PKG_SUDO} dnf install -y python3-setuptools python3-wheel python3-devel
#	 ${PKG_SUDO} dnf --enablerepo=crb install python3-wheel -y
#	 ${PKG_SUDO} dnf install python3-setuptools python3-wheel -y

	 ${SUDO} touch /etc/yum.repos.d/rocm.repo
	 ${SUDO} chmod a+w /etc/yum.repos.d/rocm.repo

	 cat <<-EOF | ${SUDO} tee -a /etc/yum.repos.d/rocm.repo
	[ROCm-${AMDGPU_ROCM_VERSION}]
	name=ROCm${AMDGPU_ROCM_VERSION}
	baseurl=https://repo.radeon.com/rocm/rhel9/${AMDGPU_ROCM_VERSION}/main
	enabled=1
	priority=50
	gpgcheck=1
	gpgkey=https://repo.radeon.com/rocm/rocm.gpg.key
EOF
         cat /etc/yum.repos.d/rocm.repo

	 echo "${PKG_SUDO} dnf install -y https://repo.radeon.com/amdgpu-install/${AMDGPU_ROCM_VERSION}/rhel/${DISTRO_VERSION}/amdgpu-install-${AMDGPU_INSTALL_VERSION}.el9.noarch.rpm"
	 ${PKG_SUDO} dnf install -y https://repo.radeon.com/amdgpu-install/${AMDGPU_ROCM_VERSION}/rhel/${DISTRO_VERSION}/amdgpu-install-${AMDGPU_INSTALL_VERSION}.el9.noarch.rpm

         # Delta-release support (RHEL-compatible path): see Ubuntu branch above.
         if [ -n "${BASE_ROCM_VERSION}" ]; then
            echo "[rocm_setup] delta-release mode: pre-installing base ROCm ${BASE_ROCM_VERSION} before ${ROCM_VERSION}"
            ${PKG_SUDO} amdgpu-install -q -y \
               --usecase=hiplibsdk,rocmdev,rocmdevtools,lrt,openclsdk,openmpsdk,mlsdk \
               --no-dkms --rocmrelease=${BASE_ROCM_VERSION}
            if [ ! -d "/opt/rocm-${BASE_ROCM_VERSION}" ]; then
               send-error "Base ROCm install failed: /opt/rocm-${BASE_ROCM_VERSION} not present after amdgpu-install"
            fi
         fi
      fi
# if ROCM_VERSION is greater than 6.1.2, the awk command will give the ROCM_VERSION number
# if ROCM_VERSION is less than or equal to 6.1.2, the awk command result will be blank
      result=$( [ "$(printf '%s\n%s\n' "$ROCM_VERSION" "6.1.2" | sort -V | tail -n1)" != "6.1.2" ] && printf '%s' "$ROCM_VERSION" || : ) && echo $result
      if [[ "${result}" ]]; then # ROCM_VERSION >= 6.2
         result=`echo $DISTRO_VERSION | awk '$1>24.00'` && echo $result
         if [[ "${result}" ]]; then
            # rocm-asan not available in Ubuntu 24.04
            amdgpu-install -q -y --usecase=hiplibsdk,rocmdev,rocmdevtools,lrt,openclsdk,openmpsdk,mlsdk --no-dkms --rocmrelease=${ROCM_VERSION}
	 else
            # removing asan to reduce image size
            #amdgpu-install -q -y --usecase=hiplibsdk,rocmdev,lrt,openclsdk,openmpsdk,mlsdk,asan --no-dkms
            amdgpu-install -q -y --usecase=hiplibsdk,rocmdev,rocmdevtools,lrt,openclsdk,openmpsdk,mlsdk --no-dkms --rocmrelease=${ROCM_VERSION}
            #${PKG_SUDO} apt-get install rocm_bandwidth_test
	 fi
         if [ "${DISTRO}" == "ubuntu" ]; then
            ${PKG_SUDO} apt-get install -y rocm-llvm-dev${ROCM_VERSION} rocm-device-libs${ROCM_VERSION} rocm-core${ROCM_VERSION} rocm-llvm${ROCM_VERSION}
         #elif [[ "${RHEL_COMPATIBLE}" == 1 ]]; then
            # error message that rocm-llvm-dev does not exist
            #${PKG_SUDO} dnf install -y rocm-llvm-dev
	 fi
      else # ROCM_VERSION < 6.2
         amdgpu-install -q -y --usecase=hiplibsdk,rocm --no-dkms --rocmrelease=${ROCM_VERSION}
      fi

#      if [[ ! -f /opt/rocm-${ROCM_VERSION}/.info/version-dev ]]; then
#         # Required by DeepSpeed
#	 # Exists in Ubuntu 24.04 and not 22.04
#         ${SUDO} ln -s /opt/rocm-${ROCM_VERSION}/.info/version /opt/rocm-${ROCM_VERSION}/.info/version-dev
#      fi

      rm -rf amdgpu-install_${AMDGPU_INSTALL_VERSION}_all.deb
      fi   # end IS_ROCM_PREVIEW preview-vs-legacy wrap
   fi
   if [[ "${IS_ROCM_PREVIEW}" != "1" ]]; then
      # Legacy belt-and-suspenders extra amdgpu-install (unchanged): a
      # second pass with the explicit rocm/hip/hiplibsdk usecases catches
      # any package that didn't make it into the first invocation's
      # usecase set. Skipped for ROCm 7.12+ preview because the new
      # amdgpu-install's --rocmrelease=X.Y.Z form would mis-resolve
      # (the new amdrocm packages are tagged X.Y, not X.Y.Z).
      amdgpu-install -q -y --usecase=rocm,hip,hiplibsdk --no-dkms --rocmrelease=${ROCM_VERSION}
   fi

   # Delta-release merge: when --base-rocm-version was supplied, the base was
   # installed at /opt/rocm-${BASE_ROCM_VERSION} above and the delta packages
   # have landed at /opt/rocm-${ROCM_VERSION}. Merge the base into the delta
   # tree with the delta taking precedence (rsync --ignore-existing), then
   # remove the base tree so deploy_package.sh tarballs only the merged tree.
   if [ -n "${BASE_ROCM_VERSION}" ] && [ -d "/opt/rocm-${BASE_ROCM_VERSION}" ]; then
      echo ""
      echo "================================================"
      echo " Merging base ROCm ${BASE_ROCM_VERSION} into ${ROCM_VERSION}"
      echo "================================================"
      echo ""
      if ! command -v rsync >/dev/null 2>&1; then
         if [ "${DISTRO}" == "ubuntu" ]; then
            ${PKG_SUDO} DEBIAN_FRONTEND=noninteractive apt-get install -q -y rsync
         elif [[ "${RHEL_COMPATIBLE}" == 1 ]]; then
            ${PKG_SUDO} dnf install -y rsync
         fi
      fi
      # --ignore-existing: delta files at /opt/rocm-${ROCM_VERSION} win over
      # base files of the same relative path. -a preserves perms/symlinks.
      ${SUDO} rsync -a --ignore-existing \
         "/opt/rocm-${BASE_ROCM_VERSION}/" \
         "/opt/rocm-${ROCM_VERSION}/"
      echo "[rocm_setup] removing base tree /opt/rocm-${BASE_ROCM_VERSION} (now merged into /opt/rocm-${ROCM_VERSION})"
      ${SUDO} rm -rf "/opt/rocm-${BASE_ROCM_VERSION}"

      # Delta-merge orphan-shared-lib cleanup. ONLY fires in this
      # delta-release branch (gated by --base-rocm-version).
      #
      # Why this is needed: `rsync --ignore-existing` only suppresses
      # overwrites of IDENTICALLY NAMED paths. When the base and the
      # delta SDKs ship the same library at different patch versions --
      # e.g. ${BASE_ROCM_VERSION}=7.2.1 contributes
      #   librocm_smi64.so.1.0.70201
      # and ${ROCM_VERSION}=7.2.2 contributes
      #   librocm_smi64.so.1.0.70202
      # -- BOTH versioned files end up side-by-side in the merged lib
      # dir. The SONAME symlink (librocm_smi64.so.1) resolves to the
      # DELTA file because the symlink existed in BOTH trees and
      # --ignore-existing kept delta's. Bazel's rocm_configure glob
      # then aborts the tensorflow build with
      #   Error in fail: attribute srcs: Trying to link twice a library
      #     with the same identifier '.../librocm_smi64.so.1.0',files:
      #     .../librocm_smi64.so.1.0.70202 and
      #     .../librocm_smi64.so.1.0.70201
      # (slurm-9002 / log_tensorflow_05_11_2026.txt:504 from the
      # 2026-05-11 sweep).
      #
      # Walk each canonical ROCm lib dir, follow every SONAME symlink
      # (form: lib*.so.MAJOR, single integer after .so.) to its real
      # file, and rm any sibling versioned file (lib*.so.MAJOR.*) that
      # is NOT the resolved target. Conservative: only files with the
      # exact same lib-prefix as a live SONAME symlink are considered,
      # and only real (non-symlink) files are removed.
      echo ""
      echo "================================================"
      echo " Delta-merge orphan-shared-lib cleanup"
      echo "================================================"
      stale_total=0
      for LIB_DIR in \
         "/opt/rocm-${ROCM_VERSION}/lib" \
         "/opt/rocm-${ROCM_VERSION}/lib64" \
         "/opt/rocm-${ROCM_VERSION}/llvm/lib" ; do
         [ -d "${LIB_DIR}" ] || continue
         [ -L "${LIB_DIR}" ] && continue   # skip e.g. lib64 -> lib symlink
         for soname in "${LIB_DIR}"/*.so.*; do
            [ -L "${soname}" ] || continue
            bn="$(basename "${soname}")"
            after_so="${bn#*.so.}"
            case "${after_so}" in
               *.*) continue ;;            # multi-component .so.X.Y.* -- not a SONAME symlink
            esac
            [[ "${after_so}" =~ ^[0-9]+$ ]] || continue
            tgt="$(readlink "${soname}")"
            [ "${tgt:0:1}" = "/" ] || tgt="${LIB_DIR}/${tgt}"
            _hops=0
            while [ -L "${tgt}" ] && [ ${_hops} -lt 10 ]; do
               next="$(readlink "${tgt}")"
               if [ "${next:0:1}" = "/" ]; then
                  tgt="${next}"
               else
                  tgt="$(dirname "${tgt}")/${next}"
               fi
               _hops=$((_hops + 1))
            done
            keep="$(basename "${tgt}")"
            for sib in "${soname}".*; do
               [ -f "${sib}" ] && [ ! -L "${sib}" ] || continue
               sibname="$(basename "${sib}")"
               [ "${sibname}" = "${keep}" ] && continue
               # Safety filter: only remove pure-numeric-version-suffix
               # siblings (e.g. librocm_smi64.so.1.0.70201). Skip files
               # with non-numeric suffixes such as `.orig` (rocm_patches.sh
               # swap_sdk_lib_symlink rollback backups), `.debug`, etc.
               suffix="${sib#${soname}.}"
               [[ "${suffix}" =~ ^[0-9.]+$ ]] || continue
               echo "[rocm_setup] delta-merge cleanup: rm ${sib}"
               echo "                                  (SONAME ${bn} -> ${keep})"
               ${SUDO} rm -f "${sib}"
               stale_total=$((stale_total + 1))
            done
         done
      done
      echo "[rocm_setup] delta-merge cleanup: removed ${stale_total} orphan versioned shared-lib file(s)"

      echo "[rocm_setup] merged tree size:"
      ${SUDO} du -sh "/opt/rocm-${ROCM_VERSION}" || true
   fi
#else
#   echo "DISTRO version ${DISTRO} not recognized or supported"
#   exit
#fi

# rocm-validation-suite is optional
#apt-get install -qy rocm-validation-suite

# Uncomment the appropriate one for your system if you want
# to hardwire the code generation
#RUN echo "gfx90a" > /opt/rocm/bin/target.lst
#RUN echo "gfx908" >>/opt/rocm/bin/target.lst
#RUN echo "gfx906" >>/opt/rocm/bin/target.lst
#RUN echo "gfx1030" >>/opt/rocm/bin/target.lst

#ENV ROCM_TARGET_LST=/opt/rocm/bin/target.lst

#RUN mkdir -p rocinfo \
#    && cd rocinfo \
#    && git clone  https://github.com/RadeonOpenCompute/rocminfo.git \
#    && cd rocminfo  \
#    && ls -lsa  \
#    && mkdir -p build \
#    && cd build  \
#    && cmake -DCMAKE_PREFIX_PATH=/opt/rocm .. \
#    && make install

#RUN if [ "${ROCM_VERSION}" != "0.0" ]; then \
#        if [ -d /etc/apt/trusted.gpg.d ]; then \
#            wget -q -O - https://repo.radeon.com/rocm/rocm.gpg.key | gpg --dearmor > /etc/apt/trusted.gpg.d/rocm.gpg; \
#        else \
#            wget -q -O - https://repo.radeon.com/rocm/rocm.gpg.key | apt-key add -; \
#        fi && \
#        echo "deb [arch=amd64] https://repo.radeon.com/rocm/apt/${ROCM_REPO_VERSION}/ ${ROCM_REPO_DIST} main" | tee /etc/apt/sources.list.d/rocm.list && \
#        apt-get update && \
#        apt-get dist-upgrade -y && \
#        apt-get install -y hsa-amd-aqlprofile hsa-rocr-dev hsakmt-roct-dev && \
#        apt-get install -y hip-base hip-runtime-amd hip-dev && \
#        apt-get install -y rocm-llvm rocm-core rocm-smi-lib rocm-device-libs && \
#        apt-get install -y roctracer-dev rocprofiler-dev rccl-dev ${EXTRA_PACKAGES} && \
#        apt-get install -y rocfft  hipfft  rocm-libs rocsolver rocblas && \
#        apt-get install -y rocminfo rocm-bandwidth-test  && \
#        if [ "$(echo ${ROCM_VERSION} | awk -F '.' '{print $1}')" -lt "5" ]; then apt-get install -y rocm-dev; fi && \
#        apt-get autoclean; \
#    fi

# Derive the rocm modulefile token to (re-)load. Three sources, in
# decreasing order of authority:
#   1. LMOD's LOADEDMODULES: the literal modulefile name currently
#      loaded (e.g. rocm/therock-afar-23.2.1). Only source that
#      handles the therock-afar dual scheme where install dir is
#      rocm-therock-afar-<NUMERIC> but the module is keyed on the
#      release tag (rocm/therock-afar-<RELEASE>).
#   2. ROCM_PATH basename: install-dir basename minus the `rocm-`
#      prefix. Correct for regular releases + afar (install-dir
#      basename == module name) but wrong for therock-afar.
#   3. rocm/${ROCM_VERSION}: standalone-invocation fallback when
#      neither LOADEDMODULES nor ROCM_PATH is populated.
ROCM_MODULE_NAME=""
if [[ -n "${LOADEDMODULES:-}" ]]; then
   _OLD_IFS="${IFS}"; IFS=":"
   for _m in ${LOADEDMODULES}; do
      case "${_m}" in
         rocm/*) ROCM_MODULE_NAME="${_m}"; break ;;
      esac
   done
   IFS="${_OLD_IFS}"; unset _OLD_IFS _m
fi
if [[ -z "${ROCM_MODULE_NAME}" ]]; then
   if [[ -n "${ROCM_PATH:-}" ]]; then
      _rp_bn="${ROCM_PATH##*/}"
      ROCM_MODULE_NAME="rocm/${_rp_bn#rocm-}"
      unset _rp_bn
   else
      ROCM_MODULE_NAME="rocm/${ROCM_VERSION}"
   fi
fi

# Provenance: capture this leaf script's git state for the modulefile
# whatis() line below. Uses LEAF_SCRIPT_PATH (absolute path captured
# at the top of this script before any cd) so this works even after
# the script has cd'd into a temp build dir. Self-contained: falls
# back to "unknown" when run from a stripped-of-.git context (Docker
# layer, release tarball, or git binary missing).
LEAF_SCRIPT_NAME="$(basename "${LEAF_SCRIPT_PATH}")"
LEAF_SCRIPT_COMMIT=unknown
LEAF_SCRIPT_DIRTY=unknown
_leaf_dir="$(dirname "${LEAF_SCRIPT_PATH}")"
if [ -d "${_leaf_dir}" ] && command -v git >/dev/null 2>&1 \
   && git -C "${_leaf_dir}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
   _commit="$(git -C "${_leaf_dir}" log -n 1 --pretty=format:%H -- "${LEAF_SCRIPT_PATH}" 2>/dev/null)"
   [ -n "${_commit}" ] && LEAF_SCRIPT_COMMIT="${_commit}"
   unset _commit
   if [ -n "$(git -C "${_leaf_dir}" status --porcelain -- "${LEAF_SCRIPT_PATH}" 2>/dev/null)" ]; then
      LEAF_SCRIPT_DIRTY=dirty
   else
      LEAF_SCRIPT_DIRTY=clean
   fi
fi
unset _leaf_dir

# set up up module files

# Resolve the Cray module flavor now: autodetect a Cray PE host only when no
# explicit override (CRAY_SYSTEM=1 / --cray-modules) was supplied.
if [ -z "${CRAY_SYSTEM}" ]; then
   if [ -d /opt/cray/pe ] || [ -f /etc/cray-release ] || [ -n "${CRAYPE_VERSION:-}" ]; then
      CRAY_SYSTEM=1
   else
      CRAY_SYSTEM=0
   fi
fi
if [[ "${CRAY_SYSTEM}" == 1 ]]; then
   echo "[rocm_setup] Cray system: emitting Tcl (craypkg-gen style) modulefiles"
else
   echo "[rocm_setup] non-Cray system: emitting Lmod .lua modulefiles"
fi

# ── rocpd: make the OTF2 output backend an OPTIONAL import ───────────────
# ROCm 10.1's rocprofiler-sdk rocpd bindings regressed: rocpd/__main__.py's
# main() eagerly does `from . import otf2`, and rocpd/otf2.py has a top-level
# `import otf2` -- the EXTERNAL Score-P OTF2 python package, which ROCm does
# NOT ship. So EVERY rocpd invocation, even `rocpd --version`, crashes with
# "ModuleNotFoundError: No module named 'otf2'" (Rocprofv3_Rocpd test). ROCm
# <=7.2.x did not import otf2 from __main__ at all, so they were unaffected.
# (Validated on rocm-10.1.0a20260815: with otf2 stubbed the shipped
# `rocpd --version` prints rocm_version: 10.1.0; the OTF2 backend is only
# needed for `rocpd convert --output-format otf2`.) Guard the top-level import
# so the submodule loads without the external package and only raises a clear
# error if OTF2 output is actually requested. Runs post-install for BOTH the
# cached and fresh-install paths; the tree is root-owned here, hence ${SUDO}.
# Idempotent (skips once _HAVE_OTF2 is present) and version-agnostic
# (self-heals wherever the unguarded `import otf2` exists).
for _rocpd_otf2 in /opt/rocm-${ROCM_VERSION}/lib/python*/site-packages/rocpd/otf2.py \
                   /opt/rocm-${ROCM_VERSION}/lib/python*/dist-packages/rocpd/otf2.py; do
   [ -f "${_rocpd_otf2}" ] || continue
   if grep -q '^import otf2$' "${_rocpd_otf2}" && ! grep -q '_HAVE_OTF2' "${_rocpd_otf2}"; then
      echo "[rocm_setup] rocpd: guarding optional OTF2 import in ${_rocpd_otf2}"
      ${SUDO} python3 - "${_rocpd_otf2}" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
old = ("import os\n"
       "import otf2\n"
       "from otf2.enums import LocationType, LocationGroupType, RegionRole, Paradigm\n")
if old not in s:
    print("  [rocpd] top-import anchor not found; leaving %s unchanged" % p, file=sys.stderr)
    sys.exit(0)
new = ("import os\n"
       "try:\n"
       "    import otf2\n"
       "    from otf2.enums import LocationType, LocationGroupType, RegionRole, Paradigm\n"
       "    _HAVE_OTF2 = True\n"
       "except ImportError as _otf2_err:  # OTF2 output backend is optional\n"
       "    otf2 = None\n"
       "    LocationType = LocationGroupType = RegionRole = Paradigm = None\n"
       "    _HAVE_OTF2 = False\n"
       "    _OTF2_IMPORT_ERROR = _otf2_err\n")
s = s.replace(old, new, 1)
anchor = "def write_otf2(importData, config):\n"
guard = (anchor +
         "    if not _HAVE_OTF2:\n"
         "        raise ImportError(\n"
         "            \"OTF2 output requires the 'otf2' Python package, which is not \"\n"
         "            \"installed in this ROCm environment. Install it to use \"\n"
         "            \"--output-format otf2.\"\n"
         "        ) from _OTF2_IMPORT_ERROR\n")
if anchor in s:
    s = s.replace(anchor, guard, 1)
open(p, "w").write(s)
print("  [rocpd] patched %s" % p)
PYEOF
   fi
done

# Root of the module tree (before the per-package leaf is appended), used by the
# Cray branch to place the separate 'amd' (compiler) base module alongside 'rocm'.
MODULE_ROOT=${MODULE_PATH}

# Create a module file for rocm sdk
MODULE_PATH=${MODULE_PATH}/rocm

${SUDO} mkdir -p ${MODULE_PATH}

# autodetecting default version for distro and getting available gcc version list
GCC_BASE_VERSION=`ls /usr/bin/gcc-* | cut -f2 -d'-' | grep '^[[:digit:]]' | head -1`

# HSA_NO_SCRATCH_RECLAIM=1 is needed for good RCCL performance on ROCm >= 7.13.0.
# The ubuntu base module below sets it unconditionally (RCCL fix from commit
# dad2069); for the RHEL and Cray base modules we gate it to >= 7.13.0 so older
# versions are left untouched. sort -V puts "7.13.0" first iff ROCM_VERSION >= 7.13.0.
HSA_SCRATCH_LUA=""
HSA_SCRATCH_TCL=""
if [ "$(printf '%s\n' "7.13.0" "${ROCM_VERSION}" | sort -V | head -n1)" = "7.13.0" ]; then
   HSA_SCRATCH_LUA='setenv("HSA_NO_SCRATCH_RECLAIM","1")'
   HSA_SCRATCH_TCL='setenv HSA_NO_SCRATCH_RECLAIM 1'
fi

# rocprofiler-sdk LIBRARY_PATH fix, gated to the ROCm 10.x nightly snapshots
# that need it. From snapshot date 20260909 onward the SDK ships a broken
# rocprofiler-sdk CMake config: lib/cmake/rocprofiler-sdk/Modules/
# rocprofiler-sdk-utilities.cmake calls rocprofiler_sdk_load_spm_min_amdgpu_
# driver_version() at find_package() time, which message(FATAL_ERROR)s because
# spm_runner_preflight.py is not installed anywhere in the tree. That makes
# meson's dependency('rocprofiler-sdk', method:'cmake') return not-found, so
# HPCToolkit falls back to cc.find_library('rocprofiler-sdk'), which searches
# LIBRARY_PATH (link-time) -- NOT CPATH/LD_LIBRARY_PATH -- and cannot locate
# librocprofiler-sdk.so, dying at meson.build:667. Adding $ROCM_PATH/lib to
# LIBRARY_PATH lets that fallback resolve the lib. The defect is date-based and
# spans the nightly version bump: verified broken on 10.1.0a20260909/a20260910
# AND on the 10.2.0 line that superseded 10.1 from a20260911 (10.2.0a20260916
# still ships the FATAL call and no spm_runner_preflight.py). Deliberately NOT
# added for a20260908 and earlier (they detect via the CMake config) and we do
# not otherwise widen the link-time search for the ~40 packages built under this
# module. Remove this gate once the SDK ships spm_runner_preflight.py again.
# Verify: `find_package(rocprofiler-sdk CONFIG)` against the SDK FATAL_ERRORs on
# 10.1.0a20260909+ and 10.2.0a*, but returns 1.4.1 on 10.1.0a20260908.
ROCPROFILER_SDK_LIBPATH_LUA=""
case "${ROCM_VERSION}" in
   10.[0-9]*.0a[0-9]*)
      _rps_snap="${ROCM_VERSION##*a}"
      if [[ "${_rps_snap}" =~ ^[0-9]{8}$ ]] && [ "${_rps_snap}" -ge 20260909 ]; then
         ROCPROFILER_SDK_LIBPATH_LUA='prepend_path("LIBRARY_PATH", pathJoin(base, "lib"))'
      fi
      unset _rps_snap
      ;;
esac

# RCCL LL-protocol correctness guard, gated to the ROCm 10.1 line (release and
# its nightlies). Multi-node all_reduce silently returns wrong data whenever the
# tuner picks the Tree algorithm with the LL protocol, which it does for every
# buffer from 2 KB to 512 KB: whole aligned 512-byte chunks come back without one
# peer node's contribution and nothing raises an error, so a check that inspects
# only element zero sees a clean result. The cause is a compiler regression, not
# an RCCL source change -- 10.1's Clang 24 splits the 128-bit nontemporal poll
# load in RCCL's readLLFinish into plain dwords and drops the nontemporal bit, so
# the data consumed was loaded in an earlier iteration than the flags that
# validated it (ROCM-31751). The cross-node symptom is ROCM-33688, fixVersion
# 10.2.0, which is why the gate stops at the 10.1 line. Only all_reduce is
# affected and only across nodes; Ring+LL is clean because readLLFinish runs only
# for the second and later receive peer, which only Tree has. AMD's 10.1.0
# release note scopes this to gfx950, but it reproduces on gfx942 across nodes.
# Dropping LL is not a performance trade: 2-32 KB all_reduce is also ~55x faster
# without it. pushenv (not setenv) so an unload restores whatever the user had;
# to opt out for a session, export NCCL_PROTO AFTER the module load. The Cray Tcl
# base module deliberately gets no equivalent: pushenv needs Environment Modules
# 4.0+, which is not guaranteed on the Cray PE systems this branch targets.
# Verify with the HPCTrainingExamples test
# tests/pytorch_rccl_multinode_allreduce_regression.sh, which needs an
# allocation of at least two nodes.
NCCL_PROTO_LUA=""
case "${ROCM_VERSION}" in
   10.1.0|10.1.0a[0-9]*)
      NCCL_PROTO_LUA='pushenv("NCCL_PROTO", "LL128,Simple")'
      ;;
esac

if [[ "${CRAY_SYSTEM}" == 1 ]]; then
# ---- Cray base 'rocm' module (Tcl), modeled on /opt/modulefiles/rocm/<v> ----
# AMD_CURPATH uses the container-form /opt/rocm-<v> placeholder; run_rocm_build.sh
# Phase 3.5 rewrites it to the real install prefix. The MODULEPATH additions are
# self-locating (derived from this file's own path) so they need no rewriting:
# this file lands at <module-root>/base/rocm/<v>, so three dirname's give the
# module-root that contains rocm-<v>/ and rocmplus-<v>/.
${SUDO} mkdir -p ${MODULE_ROOT}/amd
cat <<-EOF | ${SUDO} tee ${MODULE_PATH}/${ROCM_VERSION}
	#%Module
	#
	# rocm module (${ROCM_VERSION}) -- modeled on the Cray system module
	# /opt/modulefiles/rocm/<v> (craypkg-gen), retargeted to this ROCm install.
	# Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})

	conflict rocm

	proc ModulesHelp {} {
	    puts stderr "Defines the system paths and variables for the ROCm ${ROCM_VERSION} Toolkit."
	}

	module-whatis "The module file defines the system paths and variables for the ROCm Toolkit."

	set MOD_LEVEL         ${ROCM_VERSION}
	set AMD_CURPATH       /opt/rocm-${ROCM_VERSION}
	set PKG_CONFIG_PREFIX /usr/lib64

	set CPE_PRODUCT_NAME      CRAY_ROCM
	set CPE_PKGCONFIG_LIB     rocm-\$MOD_LEVEL
	set CPE_PKGCONFIG_PATH    \$PKG_CONFIG_PREFIX/pkgconfig

	set AMD_LIB           \$AMD_CURPATH/lib
	set AMD_BIN           \$AMD_CURPATH/bin
	set AMD_INCLUDE       \$AMD_CURPATH/include
	set AMD_MAN           \$AMD_CURPATH/share/man
	set AMD_ROCP_LIB      \$AMD_CURPATH/lib/rocprofiler
	set AMD_ROCP_INCLUDE  \$AMD_CURPATH/include/rocprofiler
	set AMD_ROCT_LIB      \$AMD_CURPATH/lib/roctracer
	set AMD_ROCT_INCLUDE  \$AMD_CURPATH/include/roctracer
	set AMD_HIP_CMAKE     \$AMD_CURPATH/lib/cmake/hip
	set AMD_HIP_INCLUDE   \$AMD_CURPATH/include/hip

	setenv CRAY_ROCM_DIR      \$AMD_CURPATH
	setenv CRAY_ROCM_PREFIX   \$AMD_CURPATH
	setenv CRAY_ROCM_VERSION  \$MOD_LEVEL
	setenv ROCM_PATH          \$AMD_CURPATH
	setenv HIP_LIB_PATH       \$AMD_LIB
	${HSA_SCRATCH_TCL}

	prepend-path PATH         \$AMD_BIN
	prepend-path MANPATH      \$AMD_MAN
	prepend-path CMAKE_PREFIX_PATH \$AMD_HIP_CMAKE
	prepend-path C_INCLUDE_PATH      \$AMD_INCLUDE
	prepend-path CPLUS_INCLUDE_PATH  \$AMD_INCLUDE
	prepend-path CPATH        \$AMD_INCLUDE

	setenv CRAY_ROCM_INCLUDE_OPTS "-I\$AMD_INCLUDE -I\$AMD_ROCP_INCLUDE -I\$AMD_ROCT_INCLUDE -I\$AMD_HIP_INCLUDE -D__HIP_PLATFORM_AMD__"
	setenv CRAY_ROCM_POST_LINK_OPTS    "-L\$AMD_LIB -L\$AMD_ROCP_LIB -L\$AMD_ROCT_LIB -lamdhip64"

	prepend-path LD_LIBRARY_PATH    \$AMD_LIB
	prepend-path LD_LIBRARY_PATH    \$AMD_ROCP_LIB
	prepend-path LD_LIBRARY_PATH    \$AMD_ROCT_LIB
	prepend-path LD_LIBRARY_PATH    \$AMD_CURPATH/lib/rocprofiler-systems

	append-path PE_PRODUCT_LIST     \$CPE_PRODUCT_NAME
	prepend-path PKG_CONFIG_PATH    \$CPE_PKGCONFIG_PATH
	prepend-path PE_PKGCONFIG_LIBS  \$CPE_PKGCONFIG_LIB

	# Expose the component (rocm-<v>) and add-on (rocmplus-<v>) modulefile trees,
	# matching the Lmod base/rocm behavior. Self-locating: no path rewrite needed.
	set _self    [file normalize \${ModulesCurrentModulefile}]
	set _modroot [file dirname [file dirname [file dirname \$_self]]]
	prepend-path MODULEPATH   \$_modroot/rocm-${ROCM_VERSION}
	prepend-path MODULEPATH   \$_modroot/rocmplus-${ROCM_VERSION}
EOF

# ---- Cray base 'amd' (LLVM compiler) module (Tcl), from /opt/modulefiles/amd/<v> ----
cat <<-EOF | ${SUDO} tee ${MODULE_ROOT}/amd/${ROCM_VERSION}
	#%Module
	#
	# amd module (${ROCM_VERSION}) -- modeled on the Cray system module
	# /opt/modulefiles/amd/<v> (craypkg-gen), retargeted to this ROCm install.
	# Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})

	conflict amd

	proc ModulesHelp {} {
	    puts stderr "Defines paths/variables for the AMD ROCM LLVM Compilers (${ROCM_VERSION})."
	}

	module-whatis "AMD LLVM Compiler"

	set AMD_LEVEL ${ROCM_VERSION}
	set AMD_CURPATH /opt/rocm-${ROCM_VERSION}

	set AMD_BIN          \$AMD_CURPATH/bin
	set AMD_LIB          \$AMD_CURPATH/lib
	set AMD_LLVM         \$AMD_CURPATH/llvm

	prepend-path PATH                \$AMD_BIN
	# Deliberately do NOT export \$AMD_CURPATH/llvm/include onto C_INCLUDE_PATH /
	# CPLUS_INCLUDE_PATH: that tree carries the compiler's bundled libc++ (c++/v1)
	# plus its whole internal header set. clang finds those via its own driver/
	# resource-dir; exposing them globally injects a second C++ stdlib into every
	# compile, which collides with the OS libstdc++ pinned via --gcc-install-dir
	# and corrupts the clang frontend. Keep one stdlib only.
	prepend-path CMAKE_PREFIX_PATH   \$AMD_CURPATH

	setenv ROCM_COMPILER_PATH        \$AMD_LLVM
	setenv ROCM_COMPILER_VERSION     \$AMD_LEVEL
	setenv CRAY_AMD_COMPILER_PREFIX  \$AMD_CURPATH
	setenv CRAY_AMD_COMPILER_VERSION \$AMD_LEVEL

	# Deliberately do NOT put \$AMD_CURPATH/llvm/lib on LD_LIBRARY_PATH: it holds
	# the compiler's own libLLVM/libclang-cpp, which clang/amdclang locate via
	# their RUNPATH (\$ORIGIN/../lib). Exposing it globally lets a different
	# LLVM's libLLVM (mixed SDK+compiler env) shadow the SDK clang's own and
	# dlopen a mismatched libLLVM -> clang heap-corruption crash. \$AMD_LIB
	# (HIP runtime) is harmless and kept.
	prepend-path LD_LIBRARY_PATH     \$AMD_LIB
EOF
elif [ "${DISTRO}" == "ubuntu" ]; then
# The - option suppresses tabs
cat <<-EOF | ${SUDO} tee ${MODULE_PATH}/${ROCM_VERSION}.lua
	whatis("Name: ROCm")
	whatis("Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})")
	whatis("Version: ${ROCM_VERSION}")
	whatis("Category: AMD")
	whatis("ROCm")
	whatis("Set HIPCC_VERBOSE=7 to see what hipcc is doing for the compilation and link")

	local base = "/opt/rocm-${ROCM_VERSION}"
	-- Self-locating module root: this file is deployed at <mroot>/base/rocm/<v>.lua,
	-- so three dirname's of its own path yield <mroot>, which holds base/,
	-- rocm-<v>/ and rocmplus-<v>/. Deriving mbase from myFileName() (instead of a
	-- baked-in absolute path that Phase 3.5 must rewrite) makes this module immune
	-- to relocation: it always points at the tree it actually lives in, so a stale
	-- copy left on MODULEPATH can never drag in a foreign ROCm stack.
	local mbase = myFileName():gsub("/[^/]*\$",""):gsub("/[^/]*\$",""):gsub("/[^/]*\$","")

	prepend_path("LD_LIBRARY_PATH", pathJoin(base, "lib"))
	-- Vendored system libs (rocm_sysdeps); fixes a former "liblib/..." typo
	-- that pointed at a non-existent path. isDir-guarded so it self-activates
	-- only on SDKs that actually ship rocm_sysdeps and is a no-op elsewhere.
	if isDir(pathJoin(base, "lib/rocm_sysdeps/lib")) then
	   prepend_path("LD_LIBRARY_PATH", pathJoin(base, "lib/rocm_sysdeps/lib"))
	end
	prepend_path("LD_LIBRARY_PATH", pathJoin(base, "lib/rocprofiler-systems"))
	prepend_path("C_INCLUDE_PATH", pathJoin(base, "include"))
	prepend_path("CPLUS_INCLUDE_PATH", pathJoin(base, "include"))
	prepend_path("CPATH", pathJoin(base, "include"))
	prepend_path("PATH", pathJoin(base, "bin"))
	prepend_path("INCLUDE", pathJoin(base, "include"))
	${ROCPROFILER_SDK_LIBPATH_LUA}
	${NCCL_PROTO_LUA}
	setenv("HSA_NO_SCRATCH_RECLAIM","1")
	setenv("HIPCC_COMPILE_FLAGS_APPEND","--gcc-install-dir=/usr/lib/gcc/x86_64-linux-gnu/${GCC_BASE_VERSION}")
	setenv("HIPCC_LINK_FLAGS_APPEND","--gcc-install-dir=/usr/lib/gcc/x86_64-linux-gnu/${GCC_BASE_VERSION}")
	-- amdflang reads neither HIPCC_*_FLAGS_APPEND nor CCC_OVERRIDE_OPTIONS, so the
	-- library search path is the only way to reach it from a modulefile. The flang
	-- driver emits -lquadmath itself, and clang selects the HIGHEST-numbered GCC it
	-- finds, which on a host whose newest GCC lacks libquadmath.so leaves that -l
	-- unresolvable. LIBRARY_PATH is appended AFTER the driver's own -L entries, so
	-- it can only resolve what nothing earlier provides.
	prepend_path("LIBRARY_PATH","/usr/lib/gcc/x86_64-linux-gnu/${GCC_BASE_VERSION}")
	-- NOTE: CCC_OVERRIDE_OPTIONS is intentionally NOT set here. It pins the
	-- gcc-install-dir for DIRECT amdclang calls (which HIPCC_*_FLAGS_APPEND
	-- miss, e.g. UCC's ec/rocm HIP kernels), but clang UNCONDITIONALLY echoes
	-- "### CCC_OVERRIDE_OPTIONS: ..." to stderr on every invocation, which
	-- corrupts the compiler-output parsing of downstream configure scripts
	-- (broke PETSc's HIP probe on every version). The pin now lives only in
	-- the one build that needs it -- UCC, in comm/scripts/openmpi_setup.sh.
	prepend_path("MODULEPATH", pathJoin(mbase, "rocm-${ROCM_VERSION}"))
	prepend_path("MODULEPATH", pathJoin(mbase, "rocmplus-${ROCM_VERSION}"))
	setenv("ROCM_PATH", base)
	family("GPUSDK")
EOF
elif [[ "${RHEL_COMPATIBLE}" == 1 ]]; then
# The - option suppresses tabs
cat <<-EOF | ${SUDO} tee ${MODULE_PATH}/${ROCM_VERSION}.lua
	whatis("Name: ROCm")
	whatis("Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})")
	whatis("Version: ${ROCM_VERSION}")
	whatis("Category: AMD")
	whatis("ROCm")
	whatis("Set HIPCC_VERBOSE=7 to see what hipcc is doing for the compilation and link")

	local base = "/opt/rocm-${ROCM_VERSION}"
	-- Self-locating module root: this file is deployed at <mroot>/base/rocm/<v>.lua,
	-- so three dirname's of its own path yield <mroot>, which holds base/,
	-- rocm-<v>/ and rocmplus-<v>/. Deriving mbase from myFileName() (instead of a
	-- baked-in absolute path that Phase 3.5 must rewrite) makes this module immune
	-- to relocation: it always points at the tree it actually lives in, so a stale
	-- copy left on MODULEPATH can never drag in a foreign ROCm stack.
	local mbase = myFileName():gsub("/[^/]*\$",""):gsub("/[^/]*\$",""):gsub("/[^/]*\$","")

	prepend_path("LD_LIBRARY_PATH", pathJoin(base, "lib"))
	prepend_path("LD_LIBRARY_PATH", pathJoin(base, "lib/rocprofiler-systems"))
	prepend_path("C_INCLUDE_PATH", pathJoin(base, "include"))
	prepend_path("CPLUS_INCLUDE_PATH", pathJoin(base, "include"))
	prepend_path("CPATH", pathJoin(base, "include"))
	prepend_path("PATH", pathJoin(base, "bin"))
	prepend_path("INCLUDE", pathJoin(base, "include"))
	${ROCPROFILER_SDK_LIBPATH_LUA}
	${NCCL_PROTO_LUA}
	${HSA_SCRATCH_LUA}
	prepend_path("MODULEPATH", pathJoin(mbase, "rocm-${ROCM_VERSION}"))
	prepend_path("MODULEPATH", pathJoin(mbase, "rocmplus-${ROCM_VERSION}"))
	setenv("ROCM_PATH", base)
	family("GPUSDK")
EOF
fi

# Delta-release tombstone: when --supersedes is set, write a deprecation
# modulefile at rocm/<SUPERSEDES_VERSION>.lua that redirects to the merged
# tree provided by this build. Overwrites any prior rocm/<SUPERSEDES_VERSION>.lua
# on the host when the modules tarball is extracted. The tombstone has NO
# family() call -- load("rocm/${ROCM_VERSION}") inherits family("GPUSDK")
# from the target module, avoiding family-collision errors.
if [ -n "${SUPERSEDES_VERSION}" ] && [ "${SUPERSEDES_VERSION}" != "${ROCM_VERSION}" ]; then
   echo "[rocm_setup] writing tombstone modulefile: rocm/${SUPERSEDES_VERSION} -> rocm/${ROCM_VERSION}"
if [[ "${CRAY_SYSTEM}" == 1 ]]; then
cat <<-EOF | ${SUDO} tee ${MODULE_PATH}/${SUPERSEDES_VERSION}
	#%Module
	# ROCm ${SUPERSEDES_VERSION} is superseded by ${ROCM_VERSION}; load that instead.
	# Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})
	module-whatis "ROCm ${SUPERSEDES_VERSION} [superseded by ${ROCM_VERSION}]"
	puts stderr "[NOTICE] rocm/${SUPERSEDES_VERSION} is superseded by rocm/${ROCM_VERSION}; loading rocm/${ROCM_VERSION} instead."
	module load rocm/${ROCM_VERSION}
EOF
else
cat <<-EOF | ${SUDO} tee ${MODULE_PATH}/${SUPERSEDES_VERSION}.lua
	whatis("Name: ROCm (DEPRECATED)")
	whatis("Version: ${SUPERSEDES_VERSION} [superseded by ${ROCM_VERSION}]")
	whatis("Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})")
	whatis("Category: AMD")
	whatis("ROCm ${SUPERSEDES_VERSION} is superseded by ${ROCM_VERSION}")
	whatis("Reason: see https://github.com/ROCm/ROCm/releases/tag/rocm-${ROCM_VERSION}")

	LmodMessage("[NOTICE] rocm/${SUPERSEDES_VERSION} is superseded by rocm/${ROCM_VERSION}; loading rocm/${ROCM_VERSION} instead.")
	load("rocm/${ROCM_VERSION}")
EOF
fi
fi

# Create a module file for amdclang compiler
export MODULE_PATH=/etc/lmod/modules/ROCm/amdclang

${SUDO} mkdir -p ${MODULE_PATH}
AMDCLANG_VERSION=`/opt/rocm-${ROCM_VERSION}/llvm/bin/amdclang --version |head -1 | cut -f 4 -d' ' | tr -d -c '[:digit:]\.'`

# The - option suppresses tabs
if [[ "${CRAY_SYSTEM}" == 1 ]]; then
cat <<-EOF | ${SUDO} tee ${MODULE_PATH}/${ROCM_VERSION}
	#%Module
	#
	# amdclang component module (${AMDCLANG_VERSION}) -- Tcl. Exposed via MODULEPATH
	# when the base rocm/${ROCM_VERSION} module is loaded.
	# Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})

	conflict amdclang

	module-whatis "AMDCLANG ${AMDCLANG_VERSION} (AMD LLVM compiler drivers)"

	prereq rocm/${ROCM_VERSION}

	set base      /opt/rocm-${ROCM_VERSION}/llvm
	set rocm_base /opt/rocm-${ROCM_VERSION}

	setenv CC          \$base/bin/amdclang
	setenv CXX         \$base/bin/amdclang++
	setenv FC          \$base/bin/amdflang
	setenv OMPI_CC     \$base/bin/amdclang
	setenv OMPI_CXX    \$base/bin/amdclang++
	setenv OMPI_FC     \$base/bin/amdflang
	setenv F77         \$base/bin/amdflang
	setenv F90         \$base/bin/amdflang
	setenv STDPAR_PATH \$rocm_base/include/thrust/system/hip/hipstdpar
	setenv STDPAR_CXX  \$base/bin/amdclang++
	prepend-path PATH            \$base/bin
	prepend-path LD_LIBRARY_PATH \$base/lib
	prepend-path LD_RUN_PATH     \$base/lib
	prepend-path CPATH           \$base/include
EOF
else
cat <<-EOF | ${SUDO} tee ${MODULE_PATH}/${AMDCLANG_VERSION}-${ROCM_VERSION}.lua
	whatis("Name: AMDCLANG")
	whatis("Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})")
	whatis("Version: ${AMDCLANG_VERSION}")
	whatis("Category: AMD")
	whatis("AMDCLANG")

	local base = "/opt/rocm-${ROCM_VERSION}/llvm"
	local rocm_base = "/opt/rocm-${ROCM_VERSION}"
	local mbase = "/etc/lmod/modules/ROCm/amdclang"

	setenv("CC", pathJoin(base, "bin/amdclang"))
	setenv("CXX", pathJoin(base, "bin/amdclang++"))
	setenv("FC", pathJoin(base, "bin/amdflang"))
	setenv("OMPI_CC", pathJoin(base, "bin/amdclang"))
	setenv("OMPI_CXX", pathJoin(base, "bin/amdclang++"))
	setenv("OMPI_FC", pathJoin(base, "bin/amdflang"))
	setenv("F77", pathJoin(base, "bin/amdflang"))
	setenv("F90", pathJoin(base, "bin/amdflang"))
	setenv("STDPAR_PATH", pathJoin(rocm_base, "include/thrust/system/hip/hipstdpar"))
	setenv("STDPAR_CXX", pathJoin(base, "bin/amdclang++"))
	prepend_path("PATH", pathJoin(base, "bin"))
	prepend_path("LD_LIBRARY_PATH", pathJoin(base, "lib"))
	prepend_path("LD_RUN_PATH", pathJoin(base, "lib"))
	prepend_path("CPATH", pathJoin(base, "include"))
	prereq("${ROCM_MODULE_NAME}")
	family("compiler")
EOF
fi

# Create a module file for hipfort package
export MODULE_PATH=/etc/lmod/modules/ROCm/hipfort

${SUDO} mkdir -p ${MODULE_PATH}

# The - option suppresses tabs
if [[ "${CRAY_SYSTEM}" == 1 ]]; then
cat <<-EOF | ${SUDO} tee ${MODULE_PATH}/${ROCM_VERSION}
	#%Module
	#
	# hipfort component module (${ROCM_VERSION}) -- Tcl.
	# Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})

	module-whatis "ROCm HIPFort ${ROCM_VERSION}"

	# hipfort builds on the AMD LLVM compiler drivers
	module load amdclang/${ROCM_VERSION}

	set base /opt/rocm-${ROCM_VERSION}

	append-path  LD_LIBRARY_PATH \$base/lib
	setenv LIBS        "-L\$base/lib -lhipfort-amdgcn"
	setenv HIPFORT_LIB \$base/lib
	setenv HIPFORT_INC \$base/include/hipfort
	setenv HIPFORT_FFLAGS "-I\$base/include/hipfort/amdgcn"
	append-path -d " " FFLAGS  "-I\$base/include/hipfort/amdgcn"
	append-path -d " " FCFLAGS "-I\$base/include/hipfort/amdgcn"
EOF
else
cat <<-EOF | ${SUDO} tee ${MODULE_PATH}/${ROCM_VERSION}.lua
	whatis("Name: ROCm HIPFort")
	whatis("Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})")
	whatis("Version: ${ROCM_VERSION}")
	load("amdclang")
	local base = "/opt/rocm-${ROCM_VERSION}"
	append_path("LD_LIBRARY_PATH", pathJoin(base, "/lib"))
	setenv("LIBS", "-L" .. pathJoin(base, "/lib") .. " -lhipfort-amdgcn")
	setenv("HIPFORT_LIB", pathJoin(base, "/lib"))
	setenv("HIPFORT_INC", pathJoin(base, "/include/hipfort"))
	setenv("HIPFORT_FFLAGS", "-I" .. pathJoin(base, "/include/hipfort/amdgcn"))
	append_path("FFLAGS",  "-I" .. pathJoin(base, "/include/hipfort/amdgcn"), " ")
	append_path("FCFLAGS", "-I" .. pathJoin(base, "/include/hipfort/amdgcn"), " ")
EOF
fi

# Create a module file for opencl compiler
export MODULE_PATH=/etc/lmod/modules/ROCm/opencl

${SUDO} mkdir -p ${MODULE_PATH}

# The - option suppresses tabs
if [[ "${CRAY_SYSTEM}" == 1 ]]; then
cat <<-EOF | ${SUDO} tee ${MODULE_PATH}/${ROCM_VERSION}
	#%Module
	#
	# opencl component module (${ROCM_VERSION}) -- Tcl.
	# Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})

	conflict opencl

	module-whatis "ROCm OpenCL ${ROCM_VERSION}"

	set base /opt/rocm-${ROCM_VERSION}/opencl

	prepend-path PATH \$base/bin
EOF
else
cat <<-EOF | ${SUDO} tee ${MODULE_PATH}/${ROCM_VERSION}.lua
	whatis("Name: ROCm OpenCL")
	whatis("Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})")
	whatis("Version: ${ROCM_VERSION}")
	whatis("Category: AMD")
	whatis("ROCm OpenCL")

	local base = "/opt/rocm-${ROCM_VERSION}/opencl"
	local mbase = " /etc/lmod/modules/ROCm/opencl"

	prepend_path("PATH", pathJoin(base, "bin"))
	family("OpenCL")
EOF
fi

echo "DEBUG INCLUDE_TOOLS is ${INCLUDE_TOOLS}"

if [ "${INCLUDE_TOOLS}" = "1" ]; then

   # if ROCM_VERSION is greater than equal to 7.1.0, the sort by version will give the smaller ROCM_VERSION number
   if [ "$(printf '%s\n' "7.1.0" "$ROCM_VERSION" | sort -V | head -n1)" != "7.1.0" ]; then

      TOOL_NAME=omnitrace
      TOOL_EXEC_NAME=omnitrace
      TOOL_NAME_MC=Omnitrace
      TOOL_NAME_UC=OMNITRACE
      # if ROCM_VERSION is greater than 6.2.9, the check yields the ROCM_VERSION number (else blank)
      result=$( [ "$(printf '%s\n%s\n' "$ROCM_VERSION" "6.2.9" | sort -V | tail -n1)" != "6.2.9" ] && printf '%s' "$ROCM_VERSION" || : ) && echo $result
      if [[ "${result}" ]]; then
         TOOL_NAME=rocprofiler-systems
         TOOL_EXEC_NAME=rocprof-sys-avail
         TOOL_NAME_MC=Rocprofiler-systems
         TOOL_NAME_UC=ROCPROFILER_SYSTEMS
      fi

      echo ""
      echo "=================================="
      echo "Starting ROCm ${TOOL_NAME_MC} Install with"
      echo "DISTRO: $DISTRO"
      echo "DISTRO_VERSION: $DISTRO_VERSION"
      echo "ROCM_VERSION: $ROCM_VERSION"
      echo "AMDGPU_ROCM_VERSION: $AMDGPU_ROCM_VERSION"
      echo "AMDGPU_INSTALL_VERSION: $AMDGPU_INSTALL_VERSION"
      echo "=================================="
      echo ""

      # if ROCM_VERSION is greater than 6.1.2, the awk command will give the ROCM_VERSION number
      # if ROCM_VERSION is less than or equal to 6.1.2, the awk command result will be blank
      result=$( [ "$(printf '%s\n%s\n' "$ROCM_VERSION" "6.1.2" | sort -V | tail -n1)" != "6.1.2" ] && printf '%s' "$ROCM_VERSION" || : ) && echo $result
      if [[ "${result}" == "" ]]; then
         echo "ROCm built-in ${TOOL_NAME_MC} version cannot be installed on ROCm versions before 6.2.0"
         exit
      fi
      if [[ -f /opt/rocm-${ROCM_VERSION}/bin/${TOOL_EXEC_NAME} ]] ; then
         echo "ROCm built-in ${TOOL_NAME_MC} already installed"
      else
         if [ "${DISTRO}" == "ubuntu" ]; then
            # Install this built-in tool WITHOUT letting apt evict the
            # version-suffixed ROCm dev stack. The unversioned
            # rocprofiler-systems / rocprofiler-compute (and legacy omnitrace /
            # omniperf) debs depend on the UNVERSIONED rocm-core / hsa-rocr /
            # rocprofiler / roctracer / rocm-smi-lib / rocminfo, which conflict
            # with the *${ROCM_VERSION} packages that make up this SDK. Without
            # --no-remove, apt is free to "resolve" that conflict by REMOVING
            # the versioned dev packages (hip-dev, rocm-hip-sdk,
            # rocm-hip-runtime-dev, rocm-opencl-dev, migraphx/mivisionx/rpp-dev,
            # ...) and then fail to unpack the unversioned replacements (dpkg
            # file-overwrite errors), leaving the SDK with NO HIP headers/cmake.
            # That is exactly what corrupted the rocm-6.3.3 SDK (apt removed
            # hip-dev6.3.3 & co, the replacement unpack failed, and every
            # downstream HIP/MPI build then broke). --no-remove makes apt abort
            # BEFORE touching anything when the plan would remove packages, so
            # the versioned dev tree is always preserved. On 6.3.2/6.3.4 apt did
            # not need to remove anything, so this is a no-op for them.
            #
            # A non-zero rc is non-fatal on purpose: keeping the SDK dev tree
            # complete matters far more than this optional built-in tool, which
            # is also provided from source (tools/scripts/rocprof-sys_setup.sh,
            # rocprof-compute_setup.sh). The prior unguarded call already failed
            # with dpkg errors on 6.3.2/6.3.3/6.3.4 without aborting the build,
            # so tolerating the rc preserves that behavior.
            if ! ${PKG_SUDO} DEBIAN_FRONTEND=noninteractive apt-get install -q -y --no-remove ${TOOL_NAME}; then
               echo "WARNING: skipping built-in ${TOOL_NAME_MC}: 'apt-get install ${TOOL_NAME}' would remove version-suffixed ROCm packages (blocked by --no-remove). SDK dev tree preserved; build ${TOOL_NAME_MC} from source instead." >&2
            fi
         fi
      fi

      # if ROCM_VERSION is greater than equal to 7.1.0, the sort by version will give the smaller ROCM_VERSION number
      if [ "$(printf '%s\n' "7.1.0" "$ROCM_VERSION" | sort -V | head -n1)" != "7.1.0" ]; then
         if [[ -f /opt/rocm-${ROCM_VERSION}/bin/${TOOL_EXEC_NAME} ]] ; then
            export MODULE_PATH=/etc/lmod/modules/ROCm/${TOOL_NAME}
            ${SUDO} mkdir -p ${MODULE_PATH}
            # The - option suppresses tabs
         cat <<-EOF | ${SUDO} tee ${MODULE_PATH}/${ROCM_VERSION}.lua
	whatis("Name: ${TOOL_NAME}")
	whatis("Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})")
	whatis("Version: ${ROCM_VERSION}")
	whatis("Category: AMD")
	whatis("${TOOL_NAME}")

        -- Export environmental variables
        local topDir="/opt/rocm-${ROCM_VERSION}"
        local binDir="/opt/rocm-${ROCM_VERSION}/bin"
        local shareDir="/opt/rocm-${ROCM_VERSION}/share/${TOOL_NAME}"

        setenv("${TOOL_NAME_UC}_DIR",topDir)
        setenv("${TOOL_NAME_UC}_BIN",binDir)
        setenv("${TOOL_NAME_UC}_SHARE",shareDir)
        prepend_path("PATH", pathJoin(shareDir, "bin"))

	prereq("${ROCM_MODULE_NAME}")
	setenv("ROCP_METRICS", pathJoin(os.getenv("ROCM_PATH"), "/lib/rocprofiler/metrics.xml"))
EOF

         fi
      fi
   fi

   TOOL_NAME=omniperf
   TOOL_EXEC_NAME=omniperf
   TOOL_NAME_MC=Omniperf
   TOOL_NAME_UC=OMNIPERF
   # if ROCM_VERSION is greater than 6.2.9, the check yields the ROCM_VERSION number (else blank)
   result=$( [ "$(printf '%s\n%s\n' "$ROCM_VERSION" "6.2.9" | sort -V | tail -n1)" != "6.2.9" ] && printf '%s' "$ROCM_VERSION" || : ) && echo $result
   if [[ "${result}" ]]; then
      TOOL_NAME=rocprofiler-compute
      TOOL_EXEC_NAME=rocprof-compute
      TOOL_NAME_MC=Rocprofiler-compute
      TOOL_NAME_UC=ROCPROFILER_COMPUTE
   fi

   echo ""
   echo "=================================="
   echo "Starting ROCm ${TOOL_NAME_MC} Install with"
   echo "DISTRO: $DISTRO"
   echo "DISTRO_VERSION: $DISTRO_VERSION"
   echo "ROCM_VERSION: $ROCM_VERSION"
   echo "=================================="
   echo ""

   # ROCm 7.1.0+: the rocprof-compute nuitka onefile build that used to
   # live inline here has been moved to rocm/scripts/rocm_patches.sh
   # (rocm/sources/rocm-patches/rocprof-compute/{build,install}.sh).
   # That overlay both builds the nuitka onefile and prepends its bin/
   # to PATH in the rocm/X.Y.Z module, so there is nothing for
   # rocm_setup.sh to do here -- the SDK already ships the Python
   # wrapper at ${ROCM_PATH}/bin/rocprof-compute via amdgpu-install,
   # and rocm_patches.sh's overlay supersedes it via PATH ordering.
   # See rocm_patches.sh's rocm_version_to_patches() for the dispatch
   # table.
   if [ "$(printf '%s\n' "7.1.0" "$ROCM_VERSION" | sort -V | head -n1)" = "7.1.0" ]; then
      echo "[rocm_setup] rocprof-compute build for ROCm ${ROCM_VERSION} is handled by rocm_patches.sh; skipping inline nuitka build"

   else

      # if ROCM_VERSION is greater than 6.1.2, the awk command will give the ROCM_VERSION number
      # if ROCM_VERSION is less than or equal to 6.1.2, the awk command result will be blank
      result=$( [ "$(printf '%s\n%s\n' "$ROCM_VERSION" "6.1.2" | sort -V | tail -n1)" != "6.1.2" ] && printf '%s' "$ROCM_VERSION" || : ) && echo $result
      if [[ "${result}" == "" ]]; then
         echo "ROCm built-in ${TOOL_NAME_MC} version cannot be installed on ROCm versions before 6.2.0"
         exit
      fi
      if [[ -f /opt/rocm-${ROCM_VERSION}/bin/${TOOL_EXEC_NAME} ]] ; then
         echo "ROCm built-in ${TOOL_NAME_MC} already installed"
      else
         if [ "${DISTRO}" == "ubuntu" ]; then
            # Install this built-in tool WITHOUT letting apt evict the
            # version-suffixed ROCm dev stack. The unversioned
            # rocprofiler-systems / rocprofiler-compute (and legacy omnitrace /
            # omniperf) debs depend on the UNVERSIONED rocm-core / hsa-rocr /
            # rocprofiler / roctracer / rocm-smi-lib / rocminfo, which conflict
            # with the *${ROCM_VERSION} packages that make up this SDK. Without
            # --no-remove, apt is free to "resolve" that conflict by REMOVING
            # the versioned dev packages (hip-dev, rocm-hip-sdk,
            # rocm-hip-runtime-dev, rocm-opencl-dev, migraphx/mivisionx/rpp-dev,
            # ...) and then fail to unpack the unversioned replacements (dpkg
            # file-overwrite errors), leaving the SDK with NO HIP headers/cmake.
            # That is exactly what corrupted the rocm-6.3.3 SDK (apt removed
            # hip-dev6.3.3 & co, the replacement unpack failed, and every
            # downstream HIP/MPI build then broke). --no-remove makes apt abort
            # BEFORE touching anything when the plan would remove packages, so
            # the versioned dev tree is always preserved. On 6.3.2/6.3.4 apt did
            # not need to remove anything, so this is a no-op for them.
            #
            # A non-zero rc is non-fatal on purpose: keeping the SDK dev tree
            # complete matters far more than this optional built-in tool, which
            # is also provided from source (tools/scripts/rocprof-sys_setup.sh,
            # rocprof-compute_setup.sh). The prior unguarded call already failed
            # with dpkg errors on 6.3.2/6.3.3/6.3.4 without aborting the build,
            # so tolerating the rc preserves that behavior.
            if ! ${PKG_SUDO} DEBIAN_FRONTEND=noninteractive apt-get install -q -y --no-remove ${TOOL_NAME}; then
               echo "WARNING: skipping built-in ${TOOL_NAME_MC}: 'apt-get install ${TOOL_NAME}' would remove version-suffixed ROCm packages (blocked by --no-remove). SDK dev tree preserved; build ${TOOL_NAME_MC} from source instead." >&2
            fi
         fi
      fi

      if [[ "${USER}" != "root" ]]; then
         ${SUDO} chmod -R a+w /opt/rocm-${ROCM_VERSION}
      fi

      PYTHON=python3
      if [ "${PYTHON_VERSION}" != "" ]; then
         PYTHON=python3.${PYTHON_VERSION}
      fi

      ${PYTHON} -m pip install -t /opt/rocm-${ROCM_VERSION}/libexec/${TOOL_NAME}/python-libs -r /opt/rocm-${ROCM_VERSION}/libexec/${TOOL_NAME}/requirements.txt

#     if [[ -f /opt/rocm-${ROCM_VERSION}/bin/${TOOL_EXEC_NAME} ]] ; then

#        python3 -m venv rocprof-compute-exec
#        source rocprof-compute-exec/bin/activate
#        pip install pyinstaller
#        pip install -r /opt/rocm-${ROCM_VERSION}/libexec/rocprofiler-compute/requirements.txt

#        if [[ -f /opt/rocm-${ROCM_VERSION}/libexec/rocprofiler-compute/VERSION.sha ]]; then
#           pyinstaller --onefile /opt/rocm-${ROCM_VERSION}/libexec/rocprofiler-compute/rocprof-compute \
#             --add-data "/opt/rocm-${ROCM_VERSION}/libexec/rocprofiler-compute/utils:utils" \
#             --add-data "/opt/rocm-${ROCM_VERSION}/libexec/rocprofiler-compute/VERSION:." \
#             --add-data "/opt/rocm-${ROCM_VERSION}/libexec/rocprofiler-compute/VERSION.sha:." \
#             --distpath rocprof-compute-exec/dist
#        else
#           pyinstaller --onefile /opt/rocm-${ROCM_VERSION}/libexec/rocprofiler-compute/rocprof-compute \
#             --add-data "/opt/rocm-${ROCM_VERSION}/libexec/rocprofiler-compute:." \
#             --distpath rocprof-compute-exec/dist
#             #--add-data "/opt/rocm-${ROCM_VERSION}/libexec/rocprofiler-compute/utils:utils" \
#             #--add-data "/opt/rocm-${ROCM_VERSION}/libexec/rocprofiler-compute/rocprof_compute_soc:rocprof_compute_soc" \
#        fi

#        ls -RC rocprof-compute-exec/dist/
#        rocprof-compute-exec/dist/rocprof-compute --version
#        ${SUDO} cp rocprof-compute-exec/dist/rocprof-compute /opt/rocm-${ROCM_VERSION}/bin/rocprof-compute.exe
#        #${SUDO} rm -f /opt/rocm-${ROCM_VERSION}/bin/rocprof-compute
#        #cd /opt/rocm-${ROCM_VERSION}/bin && ${SUDO} ln -s rocprof-compute.exe rocprof-compute && cd -
#        rocprof-compute --version
#        deactivate
#        rm -rf rocprof-compute-exec

#        # Restore original version
#        #${SUDO} rm -f /opt/rocm-${ROCM_VERSION}/bin/rocprof-compute
#        #cd /opt/rocm-${ROCM_VERSION}/bin && ${SUDO} ln -s ../libexec/rocprofiler-compute rocprof-compute && cd -
#     fi

      if [[ "${USER}" != "root" ]]; then
         ${SUDO} chmod go-w /opt/rocm-${ROCM_VERSION}
      fi

      # The legacy ROCm/rocprofiler-compute/${ROCM_VERSION}.lua submodule
      # generation has been retired (2026-05-14).  The base rocm/${ROCM_VERSION}
      # modulefile already provides rocprof-compute via:
      #   1.  prepend_path("PATH", pathJoin(base, "bin"))  -- the SDK's
      #       /opt/rocm-${ROCM_VERSION}/bin (a nuitka onefile for 7.x,
      #       a Python wrapper for 6.x), and
      #   2.  (when the rocm_patches.sh rocprof-compute overlay is
      #       installed for this ROCm release) prepend_path("PATH",
      #       <rocm-patches-X.Y.Z>/rocprof-compute/bin), which lands FIRST
      #       in resolved PATH and supplies the patched nuitka onefile.
      # The submodule was a workaround from the Python-rocprof-compute era
      # (PYTHONPATH=<rocm>/libexec/rocprofiler-compute/python-libs) and is
      # now strictly vestigial: every test or user script that did
      # `module load rocprofiler-compute` only relied on it to put
      # rocprof-compute on PATH, which the base rocm module already does.
      # See HPCTrainingExamples tests/rocprof-compute_*_check.sh for the
      # corresponding test-side cleanup.
   fi
fi
