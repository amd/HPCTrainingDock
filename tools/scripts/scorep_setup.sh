#!/bin/bash

# ----------------------------------------------------------------------------
# ensure_os_packages PKG... -- make sure OS packages are present.
#
# dpkg-query decides whether apt is needed at all, so a host that already has
# the prerequisites skips apt entirely, even when the caller holds sudo. If a
# package is genuinely missing and this process cannot elevate, stop here and
# name the exact command an administrator has to run, instead of failing later
# with a compile or link error that does not say what is actually wrong.
#
# Defined inline on purpose: these setup scripts are meant to stay usable on
# their own, detached from the rest of the repository.
# ----------------------------------------------------------------------------
ensure_os_packages() {
   local pkg
   local -a missing=()
   for pkg in "$@"; do
      [ -n "${pkg}" ] || continue
      if command -v dpkg-query >/dev/null 2>&1; then
         dpkg-query -W -f='${Status}' "${pkg}" 2>/dev/null \
            | grep -q '^install ok installed$' || missing+=("${pkg}")
      elif command -v rpm >/dev/null 2>&1; then
         rpm -q "${pkg}" >/dev/null 2>&1 || missing+=("${pkg}")
      fi
   done
   [ "${#missing[@]}" -eq 0 ] && return 0

   local elevate=""
   if [ "${EUID:-$(id -u)}" -ne 0 ]; then
      if sudo -n true 2>/dev/null; then
         elevate="sudo"
      else
         {
            echo ""
            echo "ERROR: $(basename "${0}") requires OS packages that are not installed:"
            printf '         %s\n' "${missing[@]}"
            echo ""
            echo "       This account cannot install them here (no passwordless sudo)."
            echo "       Ask a system administrator to run:"
            echo ""
            if command -v dpkg-query >/dev/null 2>&1; then
               echo "         sudo apt-get install -y ${missing[*]}"
            else
               echo "         sudo yum install -y ${missing[*]}"
            fi
            echo ""
         } >&2
         exit 1
      fi
   fi

   if command -v dpkg-query >/dev/null 2>&1; then
      ${elevate} apt-get -q -y update
      ${elevate} DEBIAN_FRONTEND=noninteractive apt-get install -q -y "${missing[@]}"
   else
      ${elevate} yum install -y "${missing[@]}"
   fi
}

# Capture this script's absolute path BEFORE any cd, so the inline
# git-provenance block lower down can resolve the script in the repo
# even after the build has cd'd into a temp dir. (BASH_SOURCE[0] is
# whatever path was used to invoke the script -- often relative when
# called from main_setup.sh -- so we absolutize it once, here.)
LEAF_SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P)/$(basename "${BASH_SOURCE[0]}")"

# Fail fast on errors and surface failures inside pipes. Not using -u
# (nounset) because some conditional code paths rely on unset variables.
set -eo pipefail

# ── Preflight: declare and load required Lmod modules ─────────────────
# Inlined (formerly bare_system/lib/preflight.sh) so this script is
# self-contained and can be copied/run standalone. preflight_modules
# loads each module in order; on the first failure it prints the Lmod
# diagnostic and returns MISSING_PREREQ_RC=42, which the parent
# main_setup.sh re-classifies as SKIPPED rather than FAILED.
MISSING_PREREQ_RC=42
if ! type module >/dev/null 2>&1; then
   [ -r /etc/profile.d/lmod.sh ]            && . /etc/profile.d/lmod.sh
   [ -r /usr/share/lmod/lmod/init/bash ]    && . /usr/share/lmod/lmod/init/bash
fi
preflight_modules() {
   [ "$#" -eq 0 ] && return 0
   if ! type module >/dev/null 2>&1; then
      echo "ERROR: Lmod 'module' command not available; needed:$(printf ' %s' "$@")" >&2
      return ${MISSING_PREREQ_RC}
   fi
   echo "preflight: required modules:$(printf ' %s' "$@")"
   local m err
   err=$(mktemp -t preflight.XXXXXX.err 2>/dev/null || echo /tmp/preflight.$$.err)
   for m in "$@"; do
      if ! module load "${m}" 2>"${err}"; then
         echo "ERROR: required module '${m}' could not be loaded." >&2
         [ -s "${err}" ] && sed 's/^/  module> /' "${err}" >&2
         rm -f "${err}"
         return ${MISSING_PREREQ_RC}
      fi
   done
   rm -f "${err}"
   echo "preflight: all required modules loaded."
}

# Variables controlling setup process
# Skip rocminfo autodetect if --amdgpu-gfxmodel was supplied. Under
# `set -eo pipefail`, an unguarded rocminfo can kill the script when
# the SDK is built against a newer glibc than the host (ROCm 7.2.3
# binaries need GLIBC_2.38; jammy has 2.35). Audited in 7.2.3 sweep.
if [[ " $* " == *" --amdgpu-gfxmodel "* ]]; then
   AMDGPU_GFXMODEL=""
else
   AMDGPU_GFXMODEL=$(rocminfo 2>/dev/null | grep gfx | sed -e 's/Name://' | head -1 | sed 's/ //g' || true)
fi
MODULE_PATH=/etc/lmod/modules/ROCmPlus/scorep
BUILD_SCOREP=0
ROCM_VERSION=6.2.0
SUDO="sudo"
DEB_FRONTEND="DEBIAN_FRONTEND=noninteractive"
MPI_MODULE="openmpi"
MPI_CONFIG=""
# ── Score-P version / source selection ───────────────────────────────
# Default: the stable tagged release (SCOREP_VERSION=9.4 + empty
# SCOREP_BRANCH -> tags/scorep-9.4/scorep-9.4.tar.gz).
#
# Ubuntu-24.04 exception (applied by the gate right after the distro
# autodetect below): ROCm >=7.2 regressed the OMPT device-tracing
# interface so that async data-copy records can come back with
# reversed/absent timestamps (ROCm/ROCm#6006 and #6005). Under
# scorep-amdflang the Fortran OpenMP-target Jacobi then prints
#   AMDGPU message: "unknown or internal error" WARNING Could not
#   retrieve data-copy timestamps: HSA_STATUS_ERROR
# and Score-P 9.4 SEGFAULTS while feeding the bad record into the
# timeline (nightly Score-P_CPU_Profile red on every ROCm 7.2.x / 7.12
# / 7.13 build; green on <=7.1.1, which predate the ROCm regression).
# Score-P MR704 fixes the crash by ignoring records whose
# end_time < start_time
# (src/adapters/ompt/scorep_ompt_events_device_data_op.inc.c). MR704 is
# merged on the development branch (package version 11.0-dev) but is NOT
# in any tagged release yet -- 9.4 is the newest tag and still crashes.
#
# SCOREP_BRANCH selects the source:
#   non-empty -> branches/<branch>/latest.tar.gz. A MOVING snapshot
#                whose top-level dir is sources.<git-short-sha> (not
#                scorep-<ver>), handled at extraction time via
#                tar --strip-components=1 below.
#   empty     -> the tagged tags/scorep-<ver>/scorep-<ver>.tar.gz.
# SCOREP_VERSION is the install/module LABEL (drives scorep-v<ver>, the
# modulefile name, and the build-cache key). The 24.04 gate sets it to
# the snapshot's real package version 11.0-dev so it neither collides
# with nor restores the buggy 9.4 install/cache. Override either value
# on any distro with --scorep-version / --scorep-branch.
SCOREP_VERSION=9.4
SCOREP_BRANCH=
SCOREP_PATH=/opt/rocmplus-${ROCM_VERSION}/scorep-v${SCOREP_VERSION}
PDT_PATH=/opt/rocmplus-${ROCM_VERSION}/pdt
SCOREP_PATH_INPUT=""
PDT_PATH_INPUT=""
# --install-path: parent dir; the script appends both
# scorep-v${SCOREP_VERSION} and pdt itself. Used by main_setup.sh so
# the orchestrator never has to know the version. Per-component
# --scorep-install-path-no-version / --pdt-install-path-no-version (full leaf dirs) still
# win when set.
ROCMPLUS_PATH_INPUT=""
# --replace 1: rm -rf the prior scorep-v${SCOREP_VERSION} install dir
# and its modulefile before building. PDT is intentionally NOT removed
# (it's a build-time-only dep shared across scorep AND tau versions);
# rebuild it explicitly with --replace-pdt 1 if needed.
# --keep-failed-installs 1: skip EXIT-trap fail-cleanup. See
# hypre_setup.sh for the full design rationale.
REPLACE=0
REPLACE_PDT=0
KEEP_FAILED_INSTALLS=0
# ── CubeGUI AppImage (convenience CUBE profile viewer) ────────────────
# Score-P writes CUBE4 profiles (profile.cubex) that are opened in CubeGUI,
# which is not packaged on the cluster (see
# MPI-examples/cg-solver-example/docs/PROFILER_ISSUES.md §2.1 and
# docs/profilers/scorep.md §6). Fetch the official self-contained AppImage,
# extract it headlessly (--appimage-extract needs no FUSE), and expose a
# `cubegui` launcher on the Score-P module PATH so a site no longer needs a
# separate CubeGUI install. Best-effort: any fetch/extract failure warns but
# never fails the Score-P install. Disable with --install-cubegui 0.
INSTALL_CUBEGUI=1
CUBEGUI_VERSION=4.9.1

if [  -f /.singularity.d/Singularity ]; then
   SUDO=""
   DEB_FRONTEND=""
fi

# Autodetect defaults
DISTRO=`cat /etc/os-release | grep '^NAME' | sed -e 's/NAME="//' -e 's/"$//' | tr '[:upper:]' '[:lower:]' `
DISTRO_VERSION=`cat /etc/os-release | grep '^VERSION_ID' | sed -e 's/VERSION_ID="//' -e 's/"$//' | tr '[:upper:]' '[:lower:]' `

# ── Ubuntu 24.04: build the MR704 dev snapshot (see the Score-P version
# comment above) ─────────────────────────────────────────────────────
# Gate the less-stable moving 11.0-dev/master snapshot to Ubuntu 24.04
# only -- the OS where the nightly Score-P_CPU_Profile regression is red
# on ROCm >=7.2 -- and leave every other distro/version on the stable
# 9.4 tag. This sets DEFAULTS only; --scorep-version / --scorep-branch
# parsed below still win (set them together for a coherent override).
if [ "${DISTRO}" = "ubuntu" ] && [ "${DISTRO_VERSION}" = "24.04" ]; then
   SCOREP_VERSION=11.0-dev
   SCOREP_BRANCH=master
   SCOREP_PATH=/opt/rocmplus-${ROCM_VERSION}/scorep-v${SCOREP_VERSION}
fi

usage()
{
   echo "Usage:"
   echo "  WARNING: when specifying --scorep-install-path-no-version, --pdt-install-path-no-version  and --module-path, the directories have to already exist because the script checks for write permissions"
   echo "  --build-scorep: set to 1 to build Score-P, default is 0"
   echo "  --scorep-version [SCOREP_VERSION] install/module label, default is $SCOREP_VERSION "
   echo "  --scorep-branch [ SCOREP_BRANCH ] build from branches/<branch>/latest.tar.gz snapshot; empty builds the tagged scorep-<version>, default is '$SCOREP_BRANCH' "
   echo "  --module-path [ MODULE_PATH ] default $MODULE_PATH "
   echo "  --scorep-install-path-no-version [ SCOREP_PATH_INPUT ] default $SCOREP_PATH "
   echo "  --pdt-install-path-no-version [ PDT_PATH_INPUT ] default $PDT_PATH "
   echo "  --install-path [ ROCMPLUS_PATH_INPUT ] parent dir; if set, fills both component install paths from \${ROCMPLUS_PATH}/{scorep-v\${SCOREP_VERSION},pdt}"
   echo "  --mpi-module [ MPI_MODULE ] default $MPI_MODULE "
   echo "  --mpi-config [ MPI_CONFIG ] what to pass to --with-mpi= when configuring score-p, default is $MPI_MODULE "
   echo "  --rocm-version [ ROCM_VERSION ] default $ROCM_VERSION "
   echo "  --amdgpu-gfxmodel [ AMDGPU_GFXMODEL ] default autodetected "
   echo "  --replace [ 0|1 ] remove prior scorep install + modulefile before building, default $REPLACE (PDT NOT removed)"
   echo "  --replace-pdt [ 0|1 ] also remove and rebuild the shared PDT install, default $REPLACE_PDT"
   echo "  --keep-failed-installs [ 0|1 ] skip EXIT-trap cleanup of partial install on failure, default $KEEP_FAILED_INSTALLS"
   echo "  --install-cubegui [ 0|1 ] fetch+extract the CubeGUI AppImage and put a 'cubegui' launcher on the module PATH, default $INSTALL_CUBEGUI"
   echo "  --cubegui-version [ CUBEGUI_VERSION ] CubeGUI AppImage version to fetch, default $CUBEGUI_VERSION"
   echo "  --help: print this usage information"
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
      "--amdgpu-gfxmodel")
          shift
          AMDGPU_GFXMODEL=${1}
          reset-last
          ;;
      "--build-scorep")
          shift
          BUILD_SCOREP=${1}
          reset-last
          ;;
      "--scorep-version")
          shift
          SCOREP_VERSION=${1}
          reset-last
          ;;
      "--scorep-branch")
          shift
          SCOREP_BRANCH=${1}
          reset-last
          ;;
      "--help")
          usage
          ;;
      "--module-path")
          shift
          MODULE_PATH=${1}
          reset-last
          ;;
      "--scorep-install-path-no-version")
          shift
          SCOREP_PATH_INPUT=${1}
          reset-last
          ;;
      "--pdt-install-path-no-version")
          shift
          PDT_PATH_INPUT=${1}
          reset-last
          ;;
      "--install-path")
          shift
          ROCMPLUS_PATH_INPUT=${1}
          reset-last
          ;;
     "--mpi-module")
          shift
          MPI_MODULE=${1}
          reset-last
          ;;
     "--mpi-config")
          shift
          MPI_CONFIG=${1}
          reset-last
          ;;
      "--rocm-version")
          shift
          ROCM_VERSION=${1}
          reset-last
          ;;
      "--replace")
          shift
          REPLACE=${1}
          reset-last
          ;;
      "--replace-pdt")
          shift
          REPLACE_PDT=${1}
          reset-last
          ;;
      "--keep-failed-installs")
          shift
          KEEP_FAILED_INSTALLS=${1}
          reset-last
          ;;
      "--install-cubegui")
          shift
          INSTALL_CUBEGUI=${1}
          reset-last
          ;;
      "--cubegui-version")
          shift
          CUBEGUI_VERSION=${1}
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

# Path resolution precedence: per-component --scorep-install-path-no-version /
# --pdt-install-path-no-version (full leaf dirs) win, then --install-path (parent
# dir; we append the version-suffixed leaf names from this script's
# defaults), then the legacy /opt/rocmplus-X default. Lets main_setup.sh
# stay version-agnostic for scorep while still allowing operators to
# pin one component without rebuilding the other.
SCOREP_PATH=/opt/rocmplus-${ROCM_VERSION}/scorep-v${SCOREP_VERSION}
PDT_PATH=/opt/rocmplus-${ROCM_VERSION}/pdt
if [ "${ROCMPLUS_PATH_INPUT}" != "" ]; then
   SCOREP_PATH=${ROCMPLUS_PATH_INPUT}/scorep-v${SCOREP_VERSION}
   PDT_PATH=${ROCMPLUS_PATH_INPUT}/pdt
fi
if [ "${SCOREP_PATH_INPUT}" != "" ]; then
   SCOREP_PATH=${SCOREP_PATH_INPUT}
fi
if [ "${PDT_PATH_INPUT}" != "" ]; then
   PDT_PATH=${PDT_PATH_INPUT}
fi

# ── Sudo decision: drop sudo when the install tree is user-owned ──────
# The leaf default is SUDO=sudo (cleared only inside a Singularity
# container above). On a cluster with no passwordless sudo and a
# user-owned install/module tree (this Cray's /shareddata), the ${SUDO}
# rm/mkdir/make-install/chown blocks below die on a password prompt
# (job 7984: "sudo: a password is required"), even though the tree is
# fully writable. Probe the nearest existing ancestor of the install
# dir for user-writability and drop sudo when we own it. Mirrors the
# kokkos / magma / petsc / rocshmem writability probes. EUID 0 (root)
# never needs sudo. The modulefile write has its own PKG_SUDO_MOD
# EUID-based guard further down, so this only governs the install dirs.
_probe_writable() {  # $1 = path; echoes "" if writable else "sudo"
   local p="$1"
   if [ "${EUID:-$(id -u)}" -eq 0 ]; then echo ""; return; fi
   while [ ! -e "${p}" ]; do p="$(dirname "${p}")"; done
   local t
   t=$(mktemp --tmpdir="${p}" .scorep-probe.XXXXXX 2>/dev/null || true)
   if [ -n "${t}" ] && [ -f "${t}" ]; then rm -f "${t}"; echo ""; else echo "sudo"; fi
}
if [ -n "${SUDO}" ]; then   # not already cleared (e.g. Singularity)
   SUDO="$(_probe_writable "${SCOREP_PATH}")"
   if [ -z "${SUDO}" ]; then
      echo "scorep: install tree ancestor of ${SCOREP_PATH} is user-writable; not using sudo for install"
   else
      echo "scorep: install tree ancestor of ${SCOREP_PATH} not user-writable; using sudo for install"
   fi
fi

# ── Cray AMD-new env: prefer the loaded mpich-wrappers MPI ───────────
# In a PrgEnv-amd-new context the active MPI is mpich-wrappers (a
# from-source MPICH built with FC=amdflang, so its mpicc/mpicxx drive
# amdclang/amdflang). The leaf default MPI_MODULE=openmpi would instead
# `module load openmpi` and pull a GNU-based openmpi whose mpicxx wraps
# gcc -- ScoreP's HIP adapter then aborts configure with "only a
# Clang-based compiler is supported, got gnu" (job 7985). When the
# operator did not override --mpi-module and a mpich-wrappers module is
# already loaded, adopt its exact loaded token (+ the generic "mpich"
# MPI_CONFIG mapped below) so ScoreP builds against the amdclang-based
# wrappers. No-op off a Cray (no mpich-wrappers loaded).
if [ "${MPI_MODULE}" = "openmpi" ] && [ -n "${LOADEDMODULES:-}" ]; then
   _OLD_IFS="$IFS"; IFS=":"
   for _m in ${LOADEDMODULES}; do
      case "${_m}" in
         mpich-wrappers/*|mpich-wrappers) MPI_MODULE="${_m}"; break ;;
      esac
   done
   IFS="${_OLD_IFS}"; unset _OLD_IFS _m
   if [ "${MPI_MODULE}" != "openmpi" ]; then
      echo "scorep: Cray AMD-new env detected; using loaded MPI module '${MPI_MODULE}' (amdclang-based; avoids GNU openmpi HIP-compiler reject)"
   fi
fi

# ── BUILD_SCOREP=0 short-circuit: operator opt-out (see hypre_setup.sh) ─
NOOP_RC=43
if [ "${BUILD_SCOREP}" = "0" ]; then
   echo "[scorep BUILD_SCOREP=0] operator opt-out; skipping (no source build, no cache restore)."
   exit ${NOOP_RC}
fi

# ── Escalating remove ────────────────────────────────────────────────
# Remove a path, escalating to sudo when a plain/${SUDO} rm leaves it
# behind. _probe_writable picks "no sudo" when the PARENT (rocmplus-<ver>)
# is user-writable, but an earlier sudo install can leave a ROOT-OWNED
# scorep-v<ver> child that the un-sudo'd rm cannot delete -- which failed
# scorep on 7.12.0 (job 13334: "rm: cannot remove '.../scorep-v9.4':
# Permission denied"). Try the probe-chosen path first, then escalate.
_rm_rf_force() {
   local p="$1"
   [ -e "$p" ] || return 0
   ${SUDO} rm -rf "$p" 2>/dev/null || true
   if [ -e "$p" ] && command -v sudo >/dev/null 2>&1; then
      echo "scorep: '${p}' survived rm (likely a root-owned leftover); escalating to sudo"
      sudo rm -rf "$p"
   fi
}

# ── --replace: remove prior install + modulefile BEFORE building ─────
# Only this version's scorep-v${SCOREP_VERSION} dir + matching .lua are
# removed. PDT (shared with TAU, build-only dep) stays unless
# --replace-pdt 1 is also given.
if [ "${REPLACE}" = "1" ]; then
   echo "[scorep --replace 1] removing prior install + modulefile if present"
   echo "  install dir: ${SCOREP_PATH}"
   echo "  modulefile:  ${MODULE_PATH}/${SCOREP_VERSION}.lua"
   _rm_rf_force "${SCOREP_PATH}"
   ${SUDO} rm -f  "${MODULE_PATH}/${SCOREP_VERSION}.lua"
fi
if [ "${REPLACE_PDT}" = "1" ]; then
   echo "[scorep --replace-pdt 1] removing prior PDT install"
   echo "  install dir: ${PDT_PATH}"
   ${SUDO} rm -rf "${PDT_PATH}"
fi

# ── Existence guard (see hypre_setup.sh) ─────────────────────────────
# Only the scorep half is checked: PDT is a shared build-time dep also
# used by tau and is intentionally preserved across re-installs (the
# tau script will rebuild PDT for itself if needed). If scorep-v${VER}
# is on disk we have nothing to do here — even if PDT is absent, that
# is tau's problem, not ours.
NOOP_RC=43
if [ -d "${SCOREP_PATH}" ]; then
   echo ""
   echo "[scorep existence-check] ${SCOREP_PATH} already installed; skipping."
   echo "                         pass --replace 1 to force a clean rebuild of this version."
   echo "                         (PDT existence not part of this check; see scorep_setup.sh comments.)"
   echo ""
   exit ${NOOP_RC}
fi

# ── EXIT trap: fail-cleanup of partial scorep install + modulefile ───
# PDT is intentionally NOT cleaned on failure: it's a shared
# build-time dep across scorep+tau and a successful PDT build is
# expensive to recreate. Replaces main_setup.sh PKG_CLEAN_*[scorep].
_scorep_on_exit() {
   local rc=$?
   # attempted-but-failed marker (inventory 'F' glyph): persistent sibling
   # of the install dir that survives the removal below; cleared on success.
   _fail_marker="$(dirname "${SCOREP_PATH}")/scorep.FAILED"
   if [ ${rc} -ne 0 ]; then
      ${SUDO} mkdir -p "$(dirname "${SCOREP_PATH}")" 2>/dev/null || true
      ${SUDO} tee "${_fail_marker}" >/dev/null 2>/dev/null <<MARKER_EOF || true
FAILED package: scorep
ROCm SDK:        ${ROCM_PATH:-unknown}
ROCm token:      ${ROCM_VERSION:-unknown}
Date:            $(date -u +%Y-%m-%dT%H:%M:%SZ)
Setup script:    scorep_setup.sh (EXIT-trap fail marker)
Reason:          build exited rc=${rc}; partial install wiped (see log_scorep_*.txt).
MARKER_EOF
   else
      ${SUDO} rm -f "${_fail_marker}"
   fi
   if [ ${rc} -ne 0 ] && [ "${KEEP_FAILED_INSTALLS}" != "1" ]; then
      echo "[scorep fail-cleanup] rc=${rc}: removing partial install + modulefile (PDT preserved)"
      _rm_rf_force "${SCOREP_PATH}"
      ${SUDO} rm -f  "${MODULE_PATH}/${SCOREP_VERSION}.lua"
   elif [ ${rc} -ne 0 ]; then
      echo "[scorep fail-cleanup] rc=${rc} but KEEP_FAILED_INSTALLS=1: leaving artifacts on disk"
   fi
   return ${rc}
}
trap _scorep_on_exit EXIT

echo ""
echo "==================================="
echo "Starting SCORE-P Install with"
echo "ROCM_VERSION: $ROCM_VERSION"
echo "BUILD_SCOREP: $BUILD_SCOREP"
echo "SCOREP_PATH: $SCOREP_PATH"
echo "PDT_PATH: $PDT_PATH"
echo "REPLACE: $REPLACE"
echo "REPLACE_PDT: $REPLACE_PDT"
echo "KEEP_FAILED_INSTALLS: $KEEP_FAILED_INSTALLS"
echo "==================================="
echo ""

AMDGPU_GFXMODEL_STRING=`echo ${AMDGPU_GFXMODEL} | sed -e 's/;/_/g'`
CACHE_FILES=/CacheFiles/${DISTRO}-${DISTRO_VERSION}-rocm-${ROCM_VERSION}-${AMDGPU_GFXMODEL_STRING}

if [ "${BUILD_SCOREP}" = "0" ]; then

   echo "SCORE-P will not be built, according to the specified value of BUILD_SCOREP"
   echo "BUILD_SCOREP: $BUILD_SCOREP"
   exit

else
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

   if [ -f "${CACHE_FILES}/scorep-v${SCOREP_VERSION}.tgz" ]; then
      echo ""
      echo "============================"
      echo " Installing Cached SCORE-P "
      echo "============================"
      echo ""

      # Install the cached version. Cache tar must be named
      # scorep-v${SCOREP_VERSION}.tgz and contain a top-level
      # directory scorep-v${SCOREP_VERSION}/ so it lands directly
      # at ${SCOREP_PATH} when extracted under /opt/rocmplus-X.
      # (PDT, the build-time-only dep, is NOT in this tar; if a
      # scorep cache build needed PDT it should ship its own
      # pdt.tgz alongside this one -- not currently supported.)
      cd /opt/rocmplus-${ROCM_VERSION}
      tar -xpzf "${CACHE_FILES}/scorep-v${SCOREP_VERSION}.tgz"
      if [ "${USER}" != "sysadmin" ]; then
         ${SUDO} rm -f "${CACHE_FILES}/scorep-v${SCOREP_VERSION}.tgz"
      fi

   else

      echo ""
      echo "==============================="
      echo "        Building SCORE-P       "
      echo "==============================="
      echo ""

      CUR_DIR=`pwd`

      # MPI is preflighted as a soft dep -- the script has an apt-get
      # fallback if the MPI_MODULE module isn't available, so we do not
      # gate on it here. rocm + amdclang are hard deps.
      REQUIRED_MODULES=( "${ROCM_MODULE_NAME}" "amdclang" )
      preflight_modules "${REQUIRED_MODULES[@]}" || exit $?


     # don't use sudo if user has write access to both install paths
      if [ -d "$SCOREP_PATH" ]; then
         if [ -d "$PDT_PATH" ]; then
            # don't use sudo if user has write access to both install paths
            if [ -w ${SCOREP_PATH} ]; then
               if [ -w ${PDT_PATH} ]; then
                  SUDO=""
                  echo "WARNING: not using sudo since user has write access to install path, if no $MPI_MODULE module is found MPI will not be installed"
               else
                  echo "WARNING: using install paths that require sudo"
               fi
            fi
         fi
      else
         # if install paths do not both exist yet
         echo "WARNING: using sudo, make sure you have sudo privileges"
      fi

      ${SUDO} mkdir -p ${SCOREP_PATH}
      ${SUDO} mkdir -p ${PDT_PATH}

      # open permissions to use spack to install PDT
      if [[ "${USER}" != "root" ]]; then
	 ${SUDO} chmod -R a+rwX ${PDT_PATH}
	 ${SUDO} chmod -R a+rwX ${SCOREP_PATH}
      fi

      # Build everything (spack clone for PDT install, scorep tarball,
      # ~4500 .o intermediates, configure scratch) under /tmp on
      # compute-node local disk. This avoids two problems:
      #   1. NFS round-trip cost on every write (S6.C audit basis).
      #   2. Concurrent rocm-version builds (e.g. one job for
      #      /nfsapps/opt/rocmplus-7.0.2 and another for
      #      /shared/apps/ubuntu/rocmplus-7.2.1) racing on
      #      ${PWD}/spack and breaking with "fatal: destination
      #      path 'spack' already exists" when the second one starts.
      # Only `spack install pdt` and `make install` writes hit NFS,
      # via the absolute install_tree.root and --prefix paths.
      # Combined EXIT trap covers SCOREP_BUILD_DIR + the two spack
      # user-scope isolation dirs created below in the PDT branch
      # (the :-/nonexistent fallbacks make the trap safe even when
      # PDT was cached and the spack vars were never set).
      SCOREP_BUILD_DIR=$(mktemp -d -t scorep-build.XXXXXX)
      trap '${SUDO} rm -rf "${SCOREP_BUILD_DIR:-/nonexistent}" "${SPACK_USER_CONFIG_PATH:-/nonexistent}" "${SPACK_USER_CACHE_PATH:-/nonexistent}"' EXIT
      cd "${SCOREP_BUILD_DIR}"

#----- begin PDT install
      if [ -d "${PDT_PATH}" ] && [ "$(ls -A ${PDT_PATH})" ]; then
         echo "PDT_PATH ${PDT_PATH} already exists and is non-empty, skipping PDT install"
         PDT_PATH_ORIGINAL=$PDT_PATH
      else
         # Spack user-scope isolation: redirect ~/.spack to per-job
         # throwaway dirs under /tmp so that (a) `spack external find
         # --all` writes its packages.yaml into the throwaway dir
         # instead of polluting ~/.spack/packages.yaml across rocm
         # versions, and (b) any pre-existing ~/.spack/config.yaml
         # (e.g. an install_tree.root left by a prior rocm-version
         # build) is invisible to this spack invocation. Without this,
         # spack's user scope OUT-RANKS the per-clone defaults file
         # we sed below, and `spack location -i pdt` returns an
         # install dir from another rocm tree (observed: 7.0.1 module
         # pointed at /nfsapps/opt/rocmplus-7.0.2/pdt/...).
         SPACK_USER_CONFIG_PATH=$(mktemp -d -t spack-user-config.XXXXXX)
         SPACK_USER_CACHE_PATH=$(mktemp -d -t spack-user-cache.XXXXXX)
         export SPACK_USER_CONFIG_PATH SPACK_USER_CACHE_PATH

         # We are already in ${SCOREP_BUILD_DIR} (under /tmp) per the
         # mktemp + cd above, so the spack clone lands there and is
         # cleaned up by the EXIT trap. This also avoids the
         # "destination path 'spack' already exists" collision when
         # multiple concurrent rocm-version builds race on the shared
         # HPCTrainingDock checkout.
         git clone --depth 1 https://github.com/spack/spack.git

         # load spack environment
         source spack/share/spack/setup-env.sh

         # find already installed libs for spack
         spack external find --all

         # change spack install dir for PDT
         sed -i 's|$spack/opt/spack|'"${PDT_PATH}"'|g' spack/etc/spack/defaults/base/config.yaml 

         # install PDT with spack
         spack install pdt

         # get PDT install dir created by spack
         PDT_PATH_ORIGINAL=$PDT_PATH
         PDT_PATH=$(spack location -i pdt)
      fi
#----- end PDT install
      export PATH=$PDT_PATH/bin:$PATH

      # install OpenMPI if not in the system already.
      # The previous `if [[ ${SUDO} != "" ]]` guard skipped libopenmpi-dev
      # whenever the install path was admin-writable -- a separate
      # concern from apt sudo authority. PKG_SUDO routes apt through
      # sudo unless we're already root. See openmpi_setup.sh /
      # audit_2026_05_01.md Issue 2.
      module load ${MPI_MODULE}
      if [[ `which mpicc | wc -l` -eq 0 ]]; then
         PKG_SUDO=$([ "${EUID:-$(id -u)}" -eq 0 ] && echo "" || echo "sudo")
         ${PKG_SUDO} apt-get update
         ensure_os_packages libopenmpi-dev
      fi

      if [[ $MPI_CONFIG == "" ]]; then
         if [[ $MPI_MODULE == "openmpi" ]]; then
            MPI_CONFIG="openmpi"
         elif [[ $MPI_MODULE == "cray-mpich" ]]; then
            MPI_CONFIG="cray"
         elif [[ $MPI_MODULE == "mpich" || $MPI_MODULE == mpich-wrappers* ]]; then
            # mpich-wrappers is a from-source MPICH (ABI-compatible) built
            # with FC=amdflang; ScoreP's generic "mpich" suite handles its
            # mpicc/mpicxx/mpifort wrappers (which drive amdclang/amdflang).
            MPI_CONFIG="mpich"
         else
            echo " ERROR: --mpi-config not specified at input and not detected through $MPI_MODULE module"
            exit 1
         fi
      fi

      # SCOREP_BUILD_DIR was created and cd'd into ABOVE the PDT
      # install branch (so the spack clone also lands under /tmp).
      # We may currently be inside ${SCOREP_BUILD_DIR}/spack from
      # the PDT install path; cd back to the top of the build dir.
      cd "${SCOREP_BUILD_DIR}"

      # Resolve the source tarball URL: a moving branch snapshot when
      # SCOREP_BRANCH is set (default 'master', carries the MR704 ROCm
      # >=7.2 OMPT crash fix -- see the SCOREP_BRANCH comment at the top),
      # otherwise the tagged release. The branch snapshot's top-level dir
      # is sources.<git-short-sha> rather than scorep-<ver>, so we strip
      # it uniformly below instead of assuming a directory name.
      SCOREP_BASE_URL=https://perftools.pages.jsc.fz-juelich.de/cicd/scorep
      if [ -n "${SCOREP_BRANCH}" ]; then
         SCOREP_TARBALL_URL="${SCOREP_BASE_URL}/branches/${SCOREP_BRANCH}/latest.tar.gz"
      else
         SCOREP_TARBALL_URL="${SCOREP_BASE_URL}/tags/scorep-${SCOREP_VERSION}/scorep-${SCOREP_VERSION}.tar.gz"
      fi
      echo "scorep: fetching source from ${SCOREP_TARBALL_URL}"
      # S6.E: -q to drop ~440 lines of dot-progress noise for a ~21MB
      # download. Audited as S6.E in slurm-7934-rocmplus-7.0.2.out
      # (lines 48-493 of log_scorep_04_30_2026.txt).
      wget -q "${SCOREP_TARBALL_URL}" -O scorep-src.tar.gz
      # Extract into a fixed dir with --strip-components=1 so the single
      # top-level directory (scorep-<ver> for a tag, sources.<sha> for a
      # branch snapshot) is peeled off and the build path is stable and
      # name-agnostic. tar -xf (not -xvf): the verbose flag dumps ~4500
      # file lines into the per-package log (audited S6.D in
      # slurm-7934-rocmplus-7.0.2.out).
      mkdir scorep-src
      tar -xf scorep-src.tar.gz -C scorep-src --strip-components=1
      cd scorep-src
      mkdir build
      cd build

      # ── Pin the GCC toolchain for Clang-based CC/CXX ─────────────────
      # amdclang/amdclang++ auto-select the HIGHEST GCC install found
      # under /usr/lib/gcc/x86_64-linux-gnu for their libstdc++ headers.
      # On a compute node carrying an out-of-band newer GCC (observed:
      # a non-dpkg gcc-13 on one MI300A node but not its sibling) than
      # the installed libstdc++ runtime, the GCC-13 <iostream> header
      # emits a reference to std::ios_base_library_init()
      # (_ZSt21ios_base_library_initv, GLIBCXX_3.4.32) that the image's
      # 12.3.0 libstdc++.so.6 does not define -> CubeLib/ScoreP dies at
      # link with "undefined reference to _ZSt21ios_base_library_initv"
      # on that node only. Pin Clang to the GCC 12 toolchain (matches the
      # Ubuntu 22.04 image libstdc++ runtime) so the build is reproducible
      # regardless of stray toolchains on a given node. Guarded: only for
      # a Clang-based CC and only when the target GCC dir exists -- GCC
      # drivers and Fortran (amdflang) are left untouched (FC is not
      # pinned; Fortran does not pull the libstdc++ <iostream> header).
      GCC_INSTALL_DIR=/usr/lib/gcc/x86_64-linux-gnu/12
      GCC_TOOLCHAIN_PIN=""
      if [ -d "${GCC_INSTALL_DIR}" ] && [ -n "${CC:-}" ] && "${CC}" --version 2>/dev/null | grep -qiE 'clang'; then
         GCC_TOOLCHAIN_PIN="--gcc-install-dir=${GCC_INSTALL_DIR}"
         echo "scorep: pinning Clang GCC toolchain to ${GCC_INSTALL_DIR} (avoids libstdc++ header/runtime skew)"
      fi

      # ----------------------------------------------------------------
      # LLVM-plugin Triple.h shim (audit_2026_05_01.md / 7973 scorep
      # rc=2). ScoreP 9.4's LLVM plugin source unconditionally includes
      # <llvm/ADT/Triple.h> (the LLVM <17 location). Modern LLVM (ROCm
      # 7.x ships LLVM 19+) moved Triple to <llvm/TargetParser/Triple.h>
      # and removed the legacy header. The compute-node Warewulf image
      # was patched to install the system `llvm-dev` package (Ubuntu
      # 22.04 ships LLVM 14) so tau's headers resolve; that side-effect
      # also placed /usr/include/llvm/ADT/Triple.h on the default
      # system include path, which now wins the `<llvm/ADT/Triple.h>`
      # lookup. ROCm's modern <llvm/Analysis/TargetLibraryInfo.h>
      # (LLVM 19) ALSO references members like `isLoongArch` and
      # `isRISCV64` that don't exist on /usr/include's LLVM-14
      # `class Triple`, so any TU that pulls TargetLibraryInfo.h gets
      # both a redefinition error AND missing-member errors.
      #
      # Two prior shim attempts (CPPFLAGS-only in commit 8ff591b's
      # parent, then CPPFLAGS+CXXFLAGS in 8ff591b) both failed -- the
      # CPPFLAGS variant never reached the per-target compile (ScoreP
      # 9.4's build-llvm-plugin/Makefile uses its own AM_CPPFLAGS), and
      # the CXXFLAGS variant did reach the compile (verified in job
      # 7975 log:3871, 3895) but a transitive `<llvm/ADT/Triple.h>`
      # pulled from ROCm's `<llvm/Analysis/TargetLibraryInfo.h>` still
      # bypasses our shim and resolves to /usr/include directly,
      # producing the same redefinition + isLoongArch/isRISCV64 errors
      # at log:5063-5094.
      #
      # Final fix: stop fighting the include-search race -- pass
      # `--without-llvm` to configure so the LLVM plugin is explicitly
      # disabled. ScoreP autodetects llvm-config in $PATH; the system
      # llvm-config (LLVM 14) gets picked up unless we either (a) hide
      # it OR (b) explicitly disable. Per
      # build-config/m4/scorep_llvm_config.m4 in upstream:
      #   --without-llvm -> sets scorep_llvm_config_reason="explicitly
      #     disabled via --without-llvm" and scorep_have_llvm_config=no
      # The plugin's build-llvm-plugin/configure then short-circuits.
      # We lose the LLVM-pass-based instrumentation backend; the GCC
      # plugin, OPARI2, MPI wrap, and manual instrumentation backends
      # all remain functional and cover the typical Score-P workflow.
      # ── System libbfd instead of the vendored binutils download (2026-08-12) ──
      # `--with-libbfd=download` builds a private binutils from source with the
      # configure CC/CXX (amdclang). On ROCm 10.1 that binutils (2.46.1) fails to
      # build -- Score-P's external-package step dies with
      #   make[4]: *** [Makefile.libbfd:86: all] Error 8
      #   make[3]: *** [.../scorep-v11.0-dev/lib/scorep/include/bfd.h] Error 2
      # (slurm 17611, rocm-10.1.0a20260811, 2026-08-12), which SKIPs Score-P and
      # every Score-P_* nightly test. Ubuntu's binutils-dev already ships a shared
      # libbfd.so AND a PIC static libbfd_pic.a (either satisfies Score-P's
      # "shared or PIC libbfd required") plus /usr/include/bfd.h with no
      # config.h/PACKAGE include-guard, so point Score-P at the system copy and
      # skip the fragile from-source binutils build entirely.
      #
      # We only switch when a SHARED or PIC libbfd is actually present (checking
      # libbfd.so / libbfd_pic.a, NOT a bare non-PIC libbfd.a which Score-P's
      # --enable-shared link would reject); otherwise we keep the original
      # download path so non-Debian hosts (Cray/RHEL) are unaffected. Explicit
      # --with-libbfd-include / --with-libbfd-lib (not --with-libbfd=<prefix>)
      # because Debian multiarch puts the lib in /usr/lib/<triplet>, which the
      # <prefix>/lib shorthand would miss.
      SCOREP_LIBBFD_OPT="--with-libbfd=download"
      # binutils-dev (+ libiberty-dev companion) is normally part of the build
      # image; apt-install best-effort if bfd.h or libiberty is missing.
      if [ ! -f /usr/include/bfd.h ] || ! ls /usr/lib/*/libiberty.a /usr/lib/libiberty.a >/dev/null 2>&1; then
         PKG_SUDO=$([ "${EUID:-$(id -u)}" -eq 0 ] && echo "" || echo "sudo")
         ${PKG_SUDO} apt-get update || true
         ${PKG_SUDO} DEBIAN_FRONTEND=noninteractive apt-get install -q -y binutils-dev libiberty-dev || true
      fi
      _bfd_inc=""
      [ -f /usr/include/bfd.h ] && _bfd_inc=/usr/include
      _bfd_lib=""
      if [ -n "${_bfd_inc}" ]; then
         _ma="$(gcc -print-multiarch 2>/dev/null || dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || true)"
         for _d in ${_ma:+/usr/lib/${_ma}} /usr/lib64 /usr/lib; do
            # Require a shared (.so) or PIC static (_pic.a) libbfd -- a bare
            # non-PIC libbfd.a would fail Score-P's --enable-shared link.
            if [ -f "${_d}/libbfd.so" ] || [ -f "${_d}/libbfd_pic.a" ]; then
               _bfd_lib="${_d}"; break
            fi
         done
      fi
      if [ -n "${_bfd_inc}" ] && [ -n "${_bfd_lib}" ]; then
         SCOREP_LIBBFD_OPT="--with-libbfd-include=${_bfd_inc} --with-libbfd-lib=${_bfd_lib}"
         echo "scorep: using system libbfd (include=${_bfd_inc} lib=${_bfd_lib}); skipping vendored binutils download"
      else
         echo "scorep: no shared/PIC system libbfd found; falling back to --with-libbfd=download"
      fi
      unset _bfd_inc _bfd_lib _ma _d

      # ${SCOREP_LIBBFD_OPT} is intentionally UNQUOTED so it word-splits into the
      # two --with-libbfd-include/--with-libbfd-lib tokens (or the single
      # --with-libbfd=download); the paths never contain spaces.
      ../configure --with-rocm=$ROCM_PATH  --with-mpi=$MPI_CONFIG  --prefix=$SCOREP_PATH  --with-librocm_smi64-include=$ROCM_PATH/include/rocm_smi \
                   --with-librocm_smi64-lib=$ROCM_PATH/lib --with-libunwind=download --enable-shared ${SCOREP_LIBBFD_OPT} --without-shmem  \
		   --with-libgotcha=download --without-llvm CC=$CC CXX=$CXX FC=$FC \
		   CFLAGS="-fPIE ${GCC_TOOLCHAIN_PIN}" CXXFLAGS="${GCC_TOOLCHAIN_PIN}"

      # Parallel build over all allocated cores; install left serial since
      # `make install` is mostly file copies and rarely benefits from -j.
      # Audited as S6.A in slurm-7934-rocmplus-7.0.2.out: `make` alone
      # was the dominant 42-minute phase of a 56-minute scorep run.
      make -j $(nproc)
      ${SUDO} make install

      cd ${CUR_DIR}
      # SCOREP_BUILD_DIR (under /tmp, contains the spack clone AND
      # the scorep build tree) is removed by the EXIT trap. No need
      # to rm -rf spack or scorep-* in CUR_DIR — they were never
      # created there (post-/tmp-build refactor).

      # Lock the install down to root only when we actually have sudo
      # authority (SUDO non-empty == install tree is root-owned). On a
      # user-owned tree (this Cray's /shareddata) the writability probe
      # above cleared SUDO, so `chown root:root` would run as the regular
      # user and abort with "Operation not permitted" -- failing the whole
      # build *after* a successful make install (job 7986). In that case
      # the files are already owned by (and writable to) the installing
      # user, which is the intended end state, so skip the hardening.
      if [[ "${USER}" != "root" ]] && [ -n "${SUDO}" ]; then
         ${SUDO} find $PDT_PATH_ORIGINAL -type f -execdir chown root:root "{}" +
         ${SUDO} find $SCOREP_PATH -type f -execdir chown root:root "{}" +
         ${SUDO} chmod go-w $PDT_PATH_ORIGINAL
         ${SUDO} chmod go-w $SCOREP_PATH
      fi

      module unload ${ROCM_MODULE_NAME}
      module unload amdclang
      module unload amdflang-new
      module unload ${MPI_MODULE}

   fi

   # ── CubeGUI AppImage provisioning (see the INSTALL_CUBEGUI comment at the
   # top) ───────────────────────────────────────────────────────────────
   # Runs in the common tail (after either the cache-restore or the source
   # build) so CubeGUI is provisioned regardless of how Score-P itself landed
   # -- the scorep cache tar carries only scorep-v${VER}, not this viewer. The
   # whole block is best-effort: a network/extract failure prints a warning and
   # leaves ${CUBEGUI_BIN}/cubegui absent, which the modulefile section below
   # detects and simply omits from PATH (no PATH entry, no failure).
   CUBEGUI_DIR="${SCOREP_PATH}/cubegui"
   CUBEGUI_BIN="${CUBEGUI_DIR}/bin"
   if [ "${INSTALL_CUBEGUI}" = "1" ] && [ ! -x "${CUBEGUI_BIN}/cubegui" ]; then
      _install_cubegui() {
         local ver="${CUBEGUI_VERSION}"
         local majmin="${ver%.*}"            # 4.9.1 -> 4.9 (release dir on the server)
         local url="https://apps.fz-juelich.de/scalasca/releases/cube/${majmin}/dist/CubeGui-${ver}.AppImage"
         local tmp; tmp="$(mktemp -d -t cubegui.XXXXXX)" || return 1
         echo "scorep: fetching CubeGUI ${ver} AppImage from ${url}"
         if ! wget -q "${url}" -O "${tmp}/CubeGui.AppImage"; then
            echo "scorep: CubeGUI download failed"; rm -rf "${tmp}"; return 1
         fi
         chmod +x "${tmp}/CubeGui.AppImage"
         # --appimage-extract unpacks without FUSE (works on a headless build
         # node); only *running* the raw AppImage would need FUSE + a display.
         if ! ( cd "${tmp}" && ./CubeGui.AppImage --appimage-extract >/dev/null 2>&1 ); then
            echo "scorep: CubeGUI --appimage-extract failed"; rm -rf "${tmp}"; return 1
         fi
         if [ ! -x "${tmp}/squashfs-root/usr/bin/cube" ]; then
            echo "scorep: CubeGUI extract produced no usr/bin/cube"; rm -rf "${tmp}"; return 1
         fi
         ${SUDO} mkdir -p "${CUBEGUI_BIN}"
         ${SUDO} rm -rf "${CUBEGUI_DIR}/squashfs-root"
         ${SUDO} mv "${tmp}/squashfs-root" "${CUBEGUI_DIR}/squashfs-root"
         # Launcher on PATH: point LD_LIBRARY_PATH at the AppImage's bundled
         # Qt/xcb libs and exec the extracted `cube`. Needs a real X display
         # (VNC/noVNC/ssh -X) + libxcb-cursor0 -- both covered by the base OS
         # layer graphics deps (see baseospackages_setup.sh).
         ${SUDO} tee "${CUBEGUI_BIN}/cubegui" >/dev/null <<'CUBEGUI_WRAP'
#!/bin/bash
_here="$(cd "$(dirname "$(readlink -fm "$0")")/.." && pwd)"
export LD_LIBRARY_PATH="${_here}/squashfs-root/usr/lib:${LD_LIBRARY_PATH:-}"
exec "${_here}/squashfs-root/usr/bin/cube" "$@"
CUBEGUI_WRAP
         ${SUDO} chmod +x "${CUBEGUI_BIN}/cubegui"
         rm -rf "${tmp}"
         echo "scorep: CubeGUI ${ver} installed at ${CUBEGUI_DIR} (launch 'cubegui profile.cubex' in a VNC/X11 desktop)"
      }
      _install_cubegui || echo "scorep: CubeGUI provisioning skipped (non-fatal; fall back to the AppImage steps in scorep.md §6)"
   fi

   # Modulefile PATH line for the CubeGUI launcher, emitted only when the
   # launcher actually exists (provisioning above may have been disabled or
   # failed non-fatally).
   CUBEGUI_MOD_LUA=""
   CUBEGUI_MOD_TCL=""
   if [ -x "${CUBEGUI_BIN}/cubegui" ]; then
      CUBEGUI_MOD_LUA="prepend_path(\"PATH\",\"${CUBEGUI_BIN}\")"
      CUBEGUI_MOD_TCL="prepend-path PATH \"${CUBEGUI_BIN}\""
   fi

   # Create a module file for SCORE-P
   #
   # Modulefile-write sudo: probe the module tree for user-writability and
   # only use sudo when we do NOT own it (mirrors kokkos / magma MOD_SUDO).
   # An unconditional EUID-based `sudo` (the prior pattern) breaks on a
   # user-owned module tree with no passwordless sudo -- this Cray's
   # /shareddata/modules -- where `sudo mkdir`/`sudo tee` hit a password
   # prompt. Unlike the job-8063 install-tree chown case, a modulefile is
   # a plain write: if mktemp in the dir succeeds, the tee will too, so the
   # probe cannot "lie" here. EUID 0 (root) yields "" (no sudo).
   PKG_SUDO_MOD="$(_probe_writable "${MODULE_PATH}")"
   ${PKG_SUDO_MOD} mkdir -p ${MODULE_PATH}

   # Modulefile flavor: Lmod consumes <ver>.lua; classic Tcl Environment
   # Modules consumes an extensionless Tcl file. Emitting Lua unconditionally
   # (the prior behavior) produced a 9.4.lua that this Cray's Tcl Environment
   # Modules cannot see ("Unable to locate a modulefile for scorep/9.4").
   # Detect Lmod via its env markers; default to Tcl so the module is
   # actually loadable here. Mirrors kokkos/hdf5/netcdf/fftw/magma.
   if [ -n "${LMOD_VERSION:-}${LMOD_CMD:-}${LMOD_DIR:-}" ]; then
      MODFLAVOR="lua"; MODEXT=".lua"
   else
      MODFLAVOR="tcl"; MODEXT=""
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

   # ROCm prereq: accept rocm-new/<ver> OR rocm/<ver>. Under PrgEnv-amd-new
   # the loaded ROCm module is rocm-new/<ver>, not rocm/<ver>, so a plain
   # `prereq rocm/<ver>` fails there. Widen only when a rocm-new modulefile
   # is discoverable on MODULEPATH (AAC7 / TheRock site); stock sites (AAC6)
   # keep the plain rocm/<ver> prereq. Mirrors hipifly/hdf5/petsc.
   rocm_new_available() {
      local _d _OIFS="${IFS}"; IFS=":"
      for _d in ${MODULEPATH:-}; do
         if [ -d "${_d}/rocm-new" ]; then IFS="${_OIFS}"; return 0; fi
      done
      IFS="${_OIFS}"; return 1
   }
   _RPV="${ROCM_MODULE_NAME##*/}"
   case "${ROCM_MODULE_NAME}" in
      rocm/*|rocm-new/*)
         ROCM_PREREQ_TCL="rocm-new/${_RPV} rocm/${_RPV}"
         ROCM_PREREQ_LUA="prereq_any(\"rocm-new/${_RPV}\", \"rocm/${_RPV}\")"
         ;;
      *)
         ROCM_PREREQ_TCL="${ROCM_MODULE_NAME}"
         ROCM_PREREQ_LUA="prereq(\"${ROCM_MODULE_NAME}\")"
         ;;
   esac
   unset _RPV

   # The - option suppresses tabs
   if [ "${MODFLAVOR}" = "lua" ]; then
      cat <<-EOF | ${PKG_SUDO_MOD} tee ${MODULE_PATH}/${SCOREP_VERSION}${MODEXT}
	whatis(" Score-P Performance Analysis Tool ")
	whatis("Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})")

	${ROCM_PREREQ_LUA}
	prepend_path("PATH","${SCOREP_PATH}/bin")
	prepend_path("PATH","${PDT_PATH}/bin")
	${CUBEGUI_MOD_LUA}
	EOF
   else
      cat <<-EOF | ${PKG_SUDO_MOD} tee ${MODULE_PATH}/${SCOREP_VERSION}${MODEXT}
	#%Module1.0
	module-whatis " Score-P Performance Analysis Tool "
	module-whatis "Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})"

	prereq ${ROCM_PREREQ_TCL}
	prepend-path PATH "${SCOREP_PATH}/bin"
	prepend-path PATH "${PDT_PATH}/bin"
	${CUBEGUI_MOD_TCL}
	EOF
   fi

fi

