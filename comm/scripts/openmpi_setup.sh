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

# Fail fast on errors and surface failures inside pipes. Without this,
# audited xpmem/ucx Permission-denied failures returned rc=0 to the
# caller and main_setup.sh reported success. Not using -u (nounset)
# because some conditional code paths rely on unset variables.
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

# This script installs OpenMPI along with the XPEM, UCX and UCC libraries. The simplest use case is:
#   ./openmpi_setup.sh --rocm-version <ROCM_VERSION>
# Most of the needed information for the install is autodetected. Others are set to the latest
# available versions. Cross-compiling for a different GPU model can be done by specifying
# the --amdgpu-gfxmodel <AMDGPU-GFXMODEL> option
#

# Variables controlling setup process
ROCM_VERSION=
# ROCM_PATH: deliberately NOT reset here. The previous `ROCM_PATH=`
# default clobbered any value inherited from a parent that had
# already done `module load rocm/...` (the common case under
# main_setup.sh / sbatch), which fed an empty ROCM_PATH into the
# basename-derived ROCM_MODULE_NAME helper below and made it fall
# back to `rocm/${ROCM_VERSION}` (the SDK numeric, e.g. rocm/7.13.0)
# even though the loaded modulefile was rocm/therock-23.2.0 (slurm-
# 8125 audit). Either inherit ROCM_PATH from the parent shell or set
# it via --rocm-path; the script needs a real value anyway for the
# downstream `--with-rocm=${ROCM_PATH}` configure flags.
# --replace / --replace-{xpmem,ucx,ucc,openmpi}: now value-style (0|1)
# rather than the prior flag-style (presence == 1). Value-style lets
# main_setup.sh thread `--replace ${REPLACE_EXISTING}` uniformly the
# way it does for every other migrated package script (hypre, mpi4py,
# kokkos, …). For an operator calling openmpi_setup.sh by hand this is
# slightly more typing (`--replace 1` vs `--replace`) but matches the
# rest of the codebase.
# --keep-failed-installs 1: skip EXIT-trap fail-cleanup. See hypre_setup.sh.
REPLACE=0
REPLACE_XPMEM=0
REPLACE_UCX=0
REPLACE_UCC=0
REPLACE_OPENMPI=0
KEEP_FAILED_INSTALLS=0
DRY_RUN=0
MODULE_PATH=/etc/lmod/modules/ROCmPlus-MPI/openmpi
# TCL_MODULE: modulefile flavor. 1 = classic Tcl (extensionless), 0 = Lmod
# .lua. Sites running Environment Modules cannot read .lua at all.
TCL_MODULE=0
INSTALL_PATH_INPUT=""
XPMEM_PATH_INPUT=""
# BUILD_OPENMPI is the master "do this script's work at all" gate. Set
# to 0 to short-circuit early (after arg parsing, before --replace and
# the existence check) with NOOP_RC=43, matching the prior wrapper
# `if [[ "${BUILD_OPENMPI}" == "1" ]]; then run_and_log ...; fi` that
# used to live in bare_system/main_setup.sh. The four per-component
# REPLACE flags above (REPLACE_XPMEM/UCX/UCC/OPENMPI) and BUILD_XPMEM
# below remain intact and are still consulted within the build path.
BUILD_OPENMPI="1"
# BUILD_XPMEM: 1 = build it, 0 = skip it, auto = build it only where it CAN be
# built. XPMEM is a kernel-mode component: it needs a kernel-headers tree to
# configure and root to load the module, so on a site with neither, `auto`
# drops it rather than failing the whole openmpi build. Default stays 1 so the
# existing kernel-headers FATAL (an early-exit for Warewulf overlay drift)
# still fires for anyone who asked for XPMEM explicitly -- and because
# XPMEM_STRING feeds the modulefile name, so silently dropping it by default
# would rename deployed modulefiles.
BUILD_XPMEM="1"
UCX_PATH_INPUT=""
UCC_PATH_INPUT=""
OPENMPI_PATH_INPUT=""
USE_CACHE_BUILD=1
# ── MI300A UCX CMA-EFAULT mitigations (see the decision block below) ──
# --ucx-rocm-patch: apply the PR openucx/ucx#11887 source fix (bistro ROCm
#   memory hooks) to the UCX build. This is the real fix, meant for testing
#   toward upstream / next-ROCm inclusion. auto (default) = apply on the
#   affected ROCm range (>=10.1 / AFAR>=24) when UCX is one of the releases the
#   patch is validated against (1.19.1, 1.21.1, 1.22.0 -- 1.23.0 is excluded
#   because it ships its own bistro ROCm hooks);
#   1 = force apply; 0 = never.
# --ucx-cma-workaround: the OLD UCX_TLS=^cma env workaround (removes the CMA
#   transport -> xpmem). Superseded by the patch, so OFF by default; kept as a
#   fallback / A-vs-B knob. 0 = off (default); 1 = force on; auto = version +
#   MI300A-hardware gate.
# --ucx-proto-workaround: bake UCX_PROTO_ENABLE=n (UCX "protocols v1") for the
#   separate MI300A rendezvous stall, which is NOT the CMA/memtype bug and is not
#   fixed by the patch. auto (default) = MI300A hardware with UCX < 1.23.0 (any
#   ROCm version); 1 = force on; 0 = never.
# --ucx-rc-verbs-workaround: add rc_verbs to the UCX_TLS exclusion list for the
#   "endpoint reconfiguration not supported yet" abort on the Broadcom-RoCE
#   MI300A nodes. auto (default) = MI300A with bnxt_re present; 1 = force on;
#   0 = never. It costs ~4.6x on large host inter-node messages but buys back
#   GPU-aware MPI, which aborts outright without it -- see the decision block.
UCX_ROCM_PATCH=auto
UCX_CMA_WORKAROUND=0
UCX_PROTO_WORKAROUND=auto
UCX_RC_VERBS_WORKAROUND=auto
# Whether a UCX configured without IB/RoCE transports is fatal. Default 0 warns,
# because this script also builds on sites with no RDMA hardware at all. Set to 1
# on a cluster whose MPI fabric is RoCE/IB, where a TCP-only UCX is a silent
# regression rather than an acceptable configuration.
UCX_REQUIRE_VERBS=0
UCX_VERSION=1.22.0
UCX_MD5CHECKSUM=e75a50842b5bbc55048762882b490db7
UCC_VERSION=1.9.0
UCC_MD5CHECKSUM=5371e2684eed07c6ad70a8a8dad2d896
XPMEM_VERSION=2.7.4
XPMEM_MD5CHECKSUM=fba34a0af58ab0c722d3b28fc08c2800
OPENMPI_VERSION=5.0.11
OPENMPI_MD5CHECKSUM=284035e88115c3da0f9812ce1141232f
C_COMPILER=gcc
CXX_COMPILER=g++
FC_COMPILER=amdflang

# Autodetect defaults
AMDGPU_GFXMODEL=
DISTRO=`cat /etc/os-release | grep '^NAME' | sed -e 's/NAME="//' -e 's/"$//' | tr '[:upper:]' '[:lower:]' `
DISTRO_VERSION=`cat /etc/os-release | grep '^VERSION_ID' | sed -e 's/VERSION_ID="//' -e 's/"$//' | tr '[:upper:]' '[:lower:]' `
RHEL_COMPATIBLE=0
if [[ "${DISTRO}" = "red hat enterprise linux" || "${DISTRO}" = "rocky linux" || "${DISTRO}" == "almalinux" ]]; then
   RHEL_COMPATIBLE=1
fi
SUDO="sudo"

if [  -f /.singularity.d/Singularity ]; then
   SUDO=""
fi

# CAN_SUDO: can this account actually elevate without a password prompt? The
# per-path pick_sudo_for() below answers "does this tree need sudo"; this
# answers the separate question "is sudo available at all". Sites where it is
# not (a user-writable install tree on a cluster with no sudo for ordinary
# accounts) must not have the OS-package step, the module-dir mkdir, or the
# modulefile tee wrapped in a sudo that can only fail.
CAN_SUDO=0
if [ "${EUID:-$(id -u)}" -eq 0 ] || sudo -n true 2>/dev/null; then
   CAN_SUDO=1
fi

# pick_sudo_for <path>: prints "sudo" if writing to <path> requires elevation
# for the current user, "" otherwise. If <path> does not exist yet, walks up
# to the nearest existing ancestor and tests that. Used per component so a
# writable parent does not falsely waive sudo for a root-owned subdir, and a
# root-owned parent does not force sudo on a subdir the user already owns.
#
# IMPORTANT: must NOT use `[ -w ]` -- the bash test is implemented on top of
# the NFS client's cached mode/uid view, which can disagree with the
# server's actual permission decision (e.g. the client reports writable but
# the server returns EACCES on the very next mkdir). Instead,
# do a real probe -- atomically create+remove a tempfile -- which exercises
# the same NFS code path as the subsequent install operations.
pick_sudo_for()
{
   local target="$1"
   local probe_dir
   if [ -d "${target}" ]; then
      probe_dir="${target}"
   else
      probe_dir="${target%/*}"
      while [ -n "${probe_dir}" ] && [ ! -d "${probe_dir}" ]; do
         probe_dir="${probe_dir%/*}"
      done
      [ -z "${probe_dir}" ] && probe_dir="/"
   fi
   local probe="${probe_dir}/.openmpi_setup_writeprobe.$$.${RANDOM}"
   # Use ( : > "${probe}" ) so the truncate/create happens in a subshell
   # whose stderr is silenced; avoids set -e ambiguity at the call site.
   if ( umask 077 && : > "${probe}" ) 2>/dev/null; then
      rm -f "${probe}" 2>/dev/null
      echo ""; return
   fi
   echo "sudo"
}

usage()
{
    echo "Usage:"
    echo "  WARNING: when specifying --install-path and --module-path, the directories have to already exist because the script checks for write permissions"
    echo "  --build-openmpi [ BUILD_OPENMPI ] master gate; 0 = exit NOOP_RC, default $BUILD_OPENMPI"
    echo "  --build-xpmem [ 0|1|auto ] auto = skip XPMEM when it cannot be built here (no sudo, or no kernel-headers tree), default $BUILD_XPMEM"
    echo "  --c-compiler [ CC ] default $C_COMPILER"
    echo "  --cxx-compiler [ CXX ] default $CXX_COMPILER"
    echo "  --dry-run default off"
    echo "  --fc-compiler [ FC ] default $FC_COMPILER"
    echo "  --install-path [ INSTALL_PATH ] default /opt/rocmplus-$ROCM_VERSION/openmpi (ucx, and ucc)"
    echo "  --module-path [ MODULE_PATH ] default $MODULE_PATH"
    echo "  --tcl-module [ 0|1 ] emit a classic Tcl modulefile (extensionless) instead of an Lmod .lua, default $TCL_MODULE"
    echo "  --openmpi-path [OPENMPI_PATH] default $INSTALL_PATH/openmpi-$OPENMPI_VERSION-ucc-$UCC_VERSION-ucx-$UCX_VERSION-xpmem-$XPMEM_VERSION"
    echo "  --openmpi-version [VERSION] default $OPENMPI_VERSION"
    echo "  --openmpi-md5checksum [ CHECKSUM ] default for default version, blank or \"skip\" for no check"
    echo "  --replace [ 0|1 ] convenience: same as --replace-xpmem 1 --replace-ucx 1 --replace-ucc 1 --replace-openmpi 1, default $REPLACE"
    echo "  --replace-xpmem [ 0|1 ] remove prior xpmem install before building, default $REPLACE_XPMEM"
    echo "  --replace-ucx [ 0|1 ] remove prior ucx install before building, default $REPLACE_UCX"
    echo "  --replace-ucc [ 0|1 ] remove prior ucc install before building, default $REPLACE_UCC"
    echo "  --replace-openmpi [ 0|1 ] remove prior openmpi install + modulefile before building, default $REPLACE_OPENMPI"
    echo "  --keep-failed-installs [ 0|1 ] skip EXIT-trap cleanup of partial installs on failure, default $KEEP_FAILED_INSTALLS"
    echo "  --rocm-version [ ROCM_VERSION ] default none"
    echo "  --rocm-path [ ROCM_PATH ] default none"
    echo "  --ucc-path default $INSTALL_PATH/ucc-$UCC_VERSION-ucx-$UCX_VERSION-xpmem-$XPMEM_VERSION"
    echo "  --ucc-version [VERSION] default $UCC_VERSION"
    echo "  --ucc-md5checksum [ CHECKSUM ] default for default version, blank or \"skip\" for no check"
    echo "  --ucx-path default $INSTALL_PATH/ucx-$UCX_VERSION-xpmem-$XPMEM_VERSION"
    echo "  --ucx-version [VERSION] default $UCX_VERSION"
    echo "  --ucx-md5checksum [ CHECKSUM ] default for default version, blank or \"skip\" for no check"
    echo "  --ucx-rocm-patch [ auto|0|1 ] apply PR openucx/ucx#11887 (ROCm bistro memory-hook fix) to the UCX build; auto=apply on ROCm>=10.1/AFAR>=24 with UCX 1.19.1, default $UCX_ROCM_PATCH"
    echo "  --ucx-cma-workaround [ 0|1|auto ] old UCX_TLS=^cma env workaround (superseded by --ucx-rocm-patch); auto=ROCm>=10.1/AFAR>=24 on MI300A, default $UCX_CMA_WORKAROUND"
    echo "  --ucx-proto-workaround [ 0|1|auto ] bake UCX_PROTO_ENABLE=n for the MI300A rendezvous stall; auto=MI300A hardware with UCX<1.23.0, default $UCX_PROTO_WORKAROUND"
    echo "  --ucx-rc-verbs-workaround [ 0|1|auto ] add rc_verbs to UCX_TLS exclusions for the bnxt_re endpoint-reconfiguration abort (COSTS RoCE); auto=MI300A with bnxt_re, default $UCX_RC_VERBS_WORKAROUND"
    echo "  --ucx-require-verbs [ 0|1 ] treat a UCX configured without IB/RoCE transports as fatal instead of a warning, default $UCX_REQUIRE_VERBS"
    echo "  --xpmem-path default ${INSTALL_PATH}/xpmem-${XPMEM_VERSION}"
    echo "  --xpmem-version [VERSION] default $XPMEM_VERSION"
    echo "  --amdgpu-gfxmodel [ AMDGPU-GFXMODEL ] default autodetected"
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
      "--build-openmpi")
          shift
          BUILD_OPENMPI=${1}
          reset-last
          ;;
      "--build-xpmem")
          shift
          BUILD_XPMEM=${1}
          reset-last
          ;;
      "--c-compiler")
          shift
          C_COMPILER=${1}
          reset-last
          ;;
      "--cxx-compiler")
          shift
          CXX_COMPILER=${1}
          reset-last
          ;;
      "--dry-run")
          DRY_RUN=1
          reset-last
          ;;
      "--fc-compiler")
          shift
          FC_COMPILER=${1}
          reset-last
          ;;
      "--help")
          usage
          ;;
      "--install-path")
          shift
          INSTALL_PATH_INPUT=${1}
          reset-last
          ;;
      "--module-path")
          shift
          MODULE_PATH=${1}
          reset-last
          ;;
      "--tcl-module")
          shift
          TCL_MODULE=${1}
          reset-last
          ;;
      "--openmpi-path")
          shift
          OPENMPI_PATH_INPUT=${1}
          reset-last
          ;;
      "--openmpi-version")
          shift
          OPENMPI_VERSION=${1}
          reset-last
          ;;
      "--openmpi-md5checksum")
          shift
          OPENMPI_MD5CHECKSUM=${1}
          if [[ "${1}" = "" ]]; then
             OPENMPI_MD5CHECKSUM="skip"
          fi
          reset-last
          ;;
      "--replace")
          shift
          REPLACE=${1}
          reset-last
          ;;
      "--replace-xpmem")
          shift
          REPLACE_XPMEM=${1}
          reset-last
          ;;
      "--replace-ucc")
          shift
          REPLACE_UCC=${1}
          reset-last
          ;;
      "--replace-ucx")
          shift
          REPLACE_UCX=${1}
          reset-last
          ;;
      "--replace-openmpi")
          shift
          REPLACE_OPENMPI=${1}
          reset-last
          ;;
      "--keep-failed-installs")
          shift
          KEEP_FAILED_INSTALLS=${1}
          reset-last
          ;;
      "--rocm-path")
          shift
          ROCM_PATH=${1}
	  ROCM_VERSION=`cat ${ROCM_PATH}/.info/version | cut -f1 -d'-' `
          reset-last
          ;;
      "--rocm-version")
          shift
          ROCM_VERSION=${1}
          reset-last
          ;;
      "--ucc-path")
          shift
          UCC_PATH_INPUT=${1}
          reset-last
          ;;
      "--ucc-version")
          shift
          UCC_VERSION=${1}
          reset-last
          ;;
      "--ucc-md5checksum")
          shift
          UCC_MD5CHECKSUM=${1}
          if [[ "${1}" = "" ]]; then
             UCC_MD5CHECKSUM="skip"
          fi
          reset-last
          ;;
      "--ucx-path")
          shift
          UCX_PATH_INPUT=${1}
          reset-last
          ;;
      "--ucx-version")
          shift
          UCX_VERSION=${1}
          reset-last
          ;;
      "--ucx-rocm-patch")
          shift
          UCX_ROCM_PATCH=${1}
          reset-last
          ;;
      "--ucx-cma-workaround")
          shift
          UCX_CMA_WORKAROUND=${1}
          reset-last
          ;;
      "--ucx-proto-workaround")
          shift
          UCX_PROTO_WORKAROUND=${1}
          reset-last
          ;;
      "--ucx-rc-verbs-workaround")
          shift
          UCX_RC_VERBS_WORKAROUND=${1}
          reset-last
          ;;
      "--ucx-require-verbs")
          shift
          UCX_REQUIRE_VERBS=${1}
          reset-last
          ;;
      "--ucx-md5checksum")
          shift
          UCX_MD5CHECKSUM=${1}
          if [[ "${1}" = "" ]]; then
             UCX_MD5CHECKSUM="skip"
          fi
          reset-last
          ;;
      "--xpmem-path")
          shift
          XPMEM_PATH_INPUT=${1}
          reset-last
          ;;
      "--xpmem-version")
          shift
          XPMEM_VERSION=${1}
          reset-last
          ;;
      "--xpmem-md5checksum")
          shift
          XPMEM_MD5CHECKSUM=${1}
          if [[ "${1}" = "" ]]; then
             XPMEM_MD5CHECKSUM="skip"
          fi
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

# ROCM_MODULE_NAME: the actual rocm modulefile token to load / refer to.
# For regular releases (rocm-7.2.1) this resolves to rocm/7.2.1, byte-
# identical to the prior literal `rocm/${ROCM_VERSION}` it replaces.
# For RC trees the loaded modulefile is rocm/therock-23.2.0 (or
# rocm/afar-...) while ROCM_VERSION is the SDK numeric (e.g. 7.13.0)
# -- using `rocm/${ROCM_VERSION}` would not resolve.
#
# Derivation strategy (most-to-least authoritative):
#   1. LMOD's LOADEDMODULES env var: lists the literal modulefile names
#      currently loaded (e.g. `rocm/therock-afar-23.2.1`). This is the
#      most authoritative source and is the only one that handles the
#      install-dir-vs-module-name divergence in the therock-afar dual
#      scheme (install dir is rocm-therock-afar-<NUMERIC> but the
#      modulefile basename is the release-tag-keyed therock-afar-
#      <RELEASE>.lua).
#   2. ROCM_PATH basename: works for regular + afar (install dir basename
#      ==  module name minus 'rocm-' prefix) but produces the wrong
#      token for therock-afar.
#   3. rocm/${ROCM_VERSION}: standalone-invocation fallback when neither
#      LOADEDMODULES nor ROCM_PATH are populated yet.
#
# Mirrors the same block in mpi4py_setup.sh. The single derivation is
# used at four sites below: the preflight, the post-build module unload,
# and both the Cache-branch and Build-branch heredoc-templated openmpi
# modulefile prereq() lines (which would otherwise bake
# `prereq("rocm/7.13.0")` into a persistent on-disk artifact).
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

# Preflight + load required modules. preflight_modules exits the script
# with rc=42 (MISSING_PREREQ) on the first module that doesn't resolve;
# main_setup.sh's run_and_log treats that as SKIPPED rather than FAILED.
# This is the SINGLE place where openmpi's module prerequisites are
# declared -- no central PKG_DEPS table to keep in sync.
REQUIRED_MODULES=( "${ROCM_MODULE_NAME}" )
preflight_modules "${REQUIRED_MODULES[@]}" || exit $?

echo ""
echo "============================"
echo " Installing OpenMPI with:"
echo "   ROCM_VERSION: $ROCM_VERSION"
echo "   ROCM_PATH: ${ROCM_PATH}"
echo "============================"
echo ""

IS_DOCKER=0
if [ -f "/.dockerenv" ]; then
  IS_DOCKER=1
fi
if [ "${IS_DOCKER}" == "1" ]; then
   BUILD_XPMEM=0
fi

# --build-xpmem auto: resolve to 1 only where XPMEM can actually be built and
# used. It needs a kernel-headers tree to configure, and the module it
# produces needs root to load, so on a site with neither we drop it instead of
# failing the openmpi build outright. Resolved HERE, before XPMEM_STRING, so
# the install paths and modulefile name reflect the decision.
if [ "${BUILD_XPMEM}" == "auto" ]; then
   _xpmem_kbuild="/lib/modules/$(uname -r)/build"
   if [ "${CAN_SUDO}" != "1" ]; then
      echo "[openmpi] --build-xpmem auto: no passwordless sudo on $(hostname); skipping XPMEM"
      echo "          (its kernel module could not be loaded here anyway)."
      BUILD_XPMEM=0
   elif [ ! -f "${_xpmem_kbuild}/include/generated/uapi/linux/version.h" ]; then
      echo "[openmpi] --build-xpmem auto: no usable kernel-headers tree at ${_xpmem_kbuild}; skipping XPMEM."
      BUILD_XPMEM=0
   else
      echo "[openmpi] --build-xpmem auto: sudo + kernel headers present; building XPMEM."
      BUILD_XPMEM=1
   fi
   unset _xpmem_kbuild
fi

if [ "${BUILD_XPMEM}" == "1" ]; then
   XPMEM_STRING=-xpmem-${XPMEM_VERSION}
fi

if [ "${INSTALL_PATH_INPUT}" != "" ]; then
   INSTALL_PATH="${INSTALL_PATH_INPUT}"
else
   INSTALL_PATH=/opt/rocmplus-${ROCM_VERSION}
fi
# Strip any trailing slash so downstream concatenations like
# "${INSTALL_PATH}"/openmpi-... don't produce "//" embedded paths.
# The generated openmpi modulefile bakes MPI_PATH="${OPENMPI_PATH}"
# verbatim (see heredocs near line ~1309/1342/1366), and downstream
# tests that compare against `which mpifort` (canonical, single-slash)
# get a string mismatch when MPI_PATH carries a literal "//".
# Same trailing-slash strip applied to the per-component *_PATH_INPUT
# values to keep the cache filenames and the modulefile's MPI_PATH
# canonical regardless of how main_setup.sh passes paths in.
INSTALL_PATH="${INSTALL_PATH%/}"

if [ "${XPMEM_PATH_INPUT}" != "" ]; then
   XPMEM_PATH="${XPMEM_PATH_INPUT}"
else
   XPMEM_PATH="${INSTALL_PATH}"/xpmem-${XPMEM_VERSION}
fi
XPMEM_PATH="${XPMEM_PATH%/}"

if [ "${UCX_PATH_INPUT}" != "" ]; then
   UCX_PATH="${UCX_PATH_INPUT}"
else
   UCX_PATH="${INSTALL_PATH}"/ucx-${UCX_VERSION}${XPMEM_STRING}
fi
UCX_PATH="${UCX_PATH%/}"

if [ "${UCC_PATH_INPUT}" != "" ]; then
   UCC_PATH="${UCC_PATH_INPUT}"
else
   UCC_PATH="${INSTALL_PATH}"/ucc-${UCC_VERSION}-ucx-${UCX_VERSION}${XPMEM_STRING}
fi
UCC_PATH="${UCC_PATH%/}"

if [ "${OPENMPI_PATH_INPUT}" != "" ]; then
   OPENMPI_PATH="${OPENMPI_PATH_INPUT}"
else
   OPENMPI_PATH="${INSTALL_PATH}"/openmpi-${OPENMPI_VERSION}-ucc-${UCC_VERSION}-ucx-${UCX_VERSION}${XPMEM_STRING}
fi
OPENMPI_PATH="${OPENMPI_PATH%/}"

# The single modulefile THIS run writes (keyed by all four component
# versions). The fail-cleanup trap removes only this file on failure,
# never the whole MODULE_PATH dir, so other openmpi versions' modulefiles
# and the default-pinning .modulerc under the same dir are preserved.
[ "${TCL_MODULE}" == "1" ] && MODULE_EXT="" || MODULE_EXT=".lua"
OPENMPI_MODULEFILE="${MODULE_PATH}/${OPENMPI_VERSION}-ucc${UCC_VERSION}-ucx${UCX_VERSION}${XPMEM_STRING}${MODULE_EXT}"

# Per-component "(re)built or cache-restored THIS run" flags. Set to 1 only
# when a component takes its build/cache branch below; a component skipped
# because a prior install existed and --replace was not given stays 0. The
# fail-cleanup trap keys off these so it removes only what this run created
# and never a pre-existing SHARED xpmem/ucx/ucc that another openmpi version
# under the same --install-path is using (slurm-61661 regression).
XPMEM_BUILT_THIS_RUN=0
UCX_BUILT_THIS_RUN=0
UCC_BUILT_THIS_RUN=0
OPENMPI_BUILT_THIS_RUN=0

# ── BUILD_OPENMPI=0 short-circuit: operator opt-out (see hypre_setup.sh) ─
NOOP_RC=43
if [ "${BUILD_OPENMPI}" = "0" ]; then
   echo "[openmpi BUILD_OPENMPI=0] operator opt-out; skipping (no xpmem/ucx/ucc/openmpi build, no cache restore)."
   exit ${NOOP_RC}
fi

# ── Cray MPICH short-circuit ─────────────────────────────────────────
# On a Cray PE system the supported, GPU-aware MPI is cray-mpich (exported
# via $CRAY_MPICH_VERSION / $MPICH_DIR by the cray-mpich module, and present
# under /opt/cray/pe/mpich). The from-source GPU-aware OpenMPI this script
# builds is redundant there, and the rest of the stack is deliberately wired
# to cray-mpich on Cray systems (mpi4py_setup.sh builds against $MPICH_DIR;
# main_setup.sh builds the amdflang mpich-wrappers instead). Building OpenMPI
# anyway just burns ~30+ min and produces a second, unused MPI that can
# shadow cray-mpich in downstream module loads. So skip with NOOP_RC=43
# (no-op, reported SKIPPED by main_setup.sh -- NOT a failure). Set
# OPENMPI_IGNORE_CRAY_MPICH=1 to force the source build anyway.
if [ "${OPENMPI_IGNORE_CRAY_MPICH:-0}" != "1" ] && \
   { [ -n "${CRAY_MPICH_VERSION:-}" ] \
     || { [ -n "${MPICH_DIR:-}" ] && [ -d "${MPICH_DIR}" ]; } \
     || [ -d /opt/cray/pe/mpich ]; }; then
   _cray_mpich_marker="${CRAY_MPICH_VERSION:+CRAY_MPICH_VERSION=${CRAY_MPICH_VERSION}}"
   [ -z "${_cray_mpich_marker}" ] && _cray_mpich_marker="${MPICH_DIR:+MPICH_DIR=${MPICH_DIR}}"
   [ -z "${_cray_mpich_marker}" ] && _cray_mpich_marker="/opt/cray/pe/mpich present"
   echo "[openmpi] Cray MPICH detected (${_cray_mpich_marker}); skipping the"
   echo "          from-source GPU-aware OpenMPI build. cray-mpich is the"
   echo "          supported MPI on Cray PE systems; downstream packages are"
   echo "          wired to it. Set OPENMPI_IGNORE_CRAY_MPICH=1 to override."
   exit ${NOOP_RC}
fi

if [ "${REPLACE}" == "1" ]; then
   REPLACE_XPMEM=1
   REPLACE_UCX=1
   REPLACE_UCC=1
   REPLACE_OPENMPI=1
fi

# ── Per-component sudo detection ──────────────────────────────────────
# Each component (xpmem, ucx, ucc, openmpi) lives in its OWN subdir of
# ${INSTALL_PATH}, e.g. ${INSTALL_PATH}/xpmem-2.7.4. A previous version
# of this script computed a single SUDO based on whether ${INSTALL_PATH}
# itself was writable; that produced silent failures when
# ${INSTALL_PATH} was admin-writable but the component subdirs were
# root-owned (or vice versa). Decide per-component instead.
#
# Inside Singularity (or any other context where the script-level SUDO
# was forced empty above), keep all per-component SUDOs empty too —
# pick_sudo_for would also return "" for root, but be explicit.
if [ -z "${SUDO}" ]; then
   SUDO_XPMEM=""
   SUDO_UCX=""
   SUDO_UCC=""
   SUDO_OPENMPI=""
else
   SUDO_XPMEM=$(pick_sudo_for "${XPMEM_PATH}")
   SUDO_UCX=$(pick_sudo_for "${UCX_PATH}")
   SUDO_UCC=$(pick_sudo_for "${UCC_PATH}")
   SUDO_OPENMPI=$(pick_sudo_for "${OPENMPI_PATH}")
   # Top-level SUDO drives the apt/dnf step and `mkdir -p ${INSTALL_PATH}`
   # below; base it on the parent install path the same way.
   SUDO=$(pick_sudo_for "${INSTALL_PATH}")
   [ -z "${SUDO}" ] && \
      echo "NOTE: ${INSTALL_PATH} is writable by ${USER}; not using sudo for top-level steps"
fi

echo "Resolved sudo modes:"
printf "  %-14s install_path=%-60s SUDO='%s'\n" "top-level"  "${INSTALL_PATH}"   "${SUDO}"
printf "  %-14s install_path=%-60s SUDO='%s'\n" "xpmem"      "${XPMEM_PATH}"     "${SUDO_XPMEM}"
printf "  %-14s install_path=%-60s SUDO='%s'\n" "ucx"        "${UCX_PATH}"       "${SUDO_UCX}"
printf "  %-14s install_path=%-60s SUDO='%s'\n" "ucc"        "${UCC_PATH}"       "${SUDO_UCC}"
printf "  %-14s install_path=%-60s SUDO='%s'\n" "openmpi"    "${OPENMPI_PATH}"   "${SUDO_OPENMPI}"

# PKG_SUDO is independent of the install-path-writability-derived SUDO
# above. apt-get / yum operate on /var/lib/{apt,dpkg,rpm}, which are
# always root-owned; the only condition under which they should run
# without sudo is when the script itself is already root (EUID==0).
# Previously these used the top-level ${SUDO}, which gets set to ''
# whenever ${INSTALL_PATH} happens to be writable by the script user.
# That broke jobs 7960/7961 in the 2026-04-30 chain (Issue 2 in
# audit_2026_05_01.md): /shared/apps/ubuntu/opt/rocmplus-7.{2.0,1.1}/
# was admin-writable, SUDO='', apt-get ran as admin, lock file
# Permission denied, openmpi rc=100, 12 dependent packages cascaded
# to missing-prereq SKIPPED.
# A site with no passwordless sudo is the third case: there `sudo apt-get`
# can only fail, so leave PKG_SUDO empty and let the per-branch guard below
# skip the OS-package step entirely.
if [ "${EUID:-$(id -u)}" -eq 0 ] || [ "${CAN_SUDO}" != "1" ]; then
   PKG_SUDO=""
else
   PKG_SUDO="sudo"
fi

# OS packages need root. Where we cannot elevate, say what an admin would have
# to run and continue rather than aborting: OpenMPI configures with
# --with-pmix=internal --with-prrte=internal, so the distro pmix/hwloc are a
# convenience here, not a build dependency.
if [ "${CAN_SUDO}" != "1" ]; then
   echo ""
   echo "[openmpi] no passwordless sudo on $(hostname); SKIPPING the OS-package step."
   if [ "${DISTRO}" = "ubuntu" ]; then
      echo "          If the build fails for a missing dependency, ask an administrator for:"
      echo "            sudo apt-get install -y libpmix-dev libhwloc-dev libevent-dev \\"
      echo "                 libfuse3-dev libibverbs-dev librdmacm-dev libtcmalloc-minimal4 doxygen"
   else
      echo "          If the build fails for a missing dependency, ask an administrator for:"
      echo "            sudo yum install -y pmix hwloc"
   fi
   echo ""
elif [ "${DISTRO}" = "ubuntu" ]; then
   echo "Install of libpmix-dev libhwloc-dev libevent-dev libfuse3-dev libibverbs-dev librdmacm-dev libtcmalloc-minimal4 doxygen packages"
   if [[ "${DRY_RUN}" == "0" ]]; then
      # these are for openmpi :  libpmix-dev  libhwloc-dev  libevent-dev
      # libibverbs-dev is what UCX's --with-verbs needs. librdmacm-dev already
      # depends on it, so this is named for visibility, not to fix a gap.
      ensure_os_packages libpmix-dev libhwloc-dev libevent-dev \
         libfuse3-dev libibverbs-dev librdmacm-dev libtcmalloc-minimal4 doxygen
      # Kernel headers are an XPMEM prerequisite only; skip the lookup when
      # XPMEM was already dropped (--build-xpmem 0, or auto resolving to 0).
      if [ "${IS_DOCKER}" != "1" ] && [ "${BUILD_XPMEM}" == "1" ]; then
         ensure_os_packages linux-headers-$(uname -r)
      fi
   fi
elif [[ "${RHEL_COMPATIBLE}" == 1 ]]; then
   echo "Install of pmix and hwloc packages"
   if [[ "${DRY_RUN}" == "0" ]]; then
      # ensure_os_packages gates on `rpm -q`, so a host that already has these
      # runs no yum at all -- not even the index refresh the bare
      # `yum update -y` used to force on every single run.
      ensure_os_packages pmix hwloc
   fi
else
   echo "DISTRO version ${DISTRO} not recognized or supported"
   exit
fi

if [[ "${DRY_RUN}" == "0" ]] && [[ ! -d ${INSTALL_PATH} ]] ; then
   ${SUDO} mkdir -p "${INSTALL_PATH}"
fi
cd "${INSTALL_PATH}"

AMDGPU_GFXMODEL_STRING=`echo ${AMDGPU_GFXMODEL} | sed -e 's/;/_/g'`
CACHE_FILES=/CacheFiles/${DISTRO}-${DISTRO_VERSION}-rocm-${ROCM_VERSION}-${AMDGPU_GFXMODEL_STRING}

# Per-job throwaway build dir shared by XPMEM, UCX, and UCC source
# builds. Replaces three independent `cd /tmp` calls (and their
# `rm -rf <pkg>-<version>` cleanups) that would race with -- and
# clobber -- any other concurrent openmpi-deps build on the same
# node (different ROCm versions, sweeps, etc.). Also fixes a latent
# bug where, if UCX was cached but UCC was built, UCC's wget would
# inherit cwd=${INSTALL_PATH} from the cached-UCX branch.
# ── Existence guard (see hypre_setup.sh) ─────────────────────────────
# Multi-component: skip ONLY if the top-level OPENMPI_PATH exists. Its
# directory name already encodes the ucc/ucx/xpmem versions it was
# linked against, e.g.:
#   openmpi-${OPENMPI_VERSION}-ucc-${UCC_VERSION}-ucx-${UCX_VERSION}${XPMEM_STRING}
# so a name match implies the satellite installs (XPMEM_PATH, UCX_PATH,
# UCC_PATH) were paired with this exact OpenMPI build at install time.
# We do NOT separately re-check those satellite dirs because their
# versions may have legitimately moved on under a different ROCm sweep
# while this OpenMPI's runtime linkage is still intact (rpath was
# baked in at link time). Matches the prior main_setup.sh
# `compgen -G "${ROCMPLUS}/openmpi*"` glob behavior, but version-aware
# (a new OPENMPI_VERSION/UCX_VERSION/etc. yields a distinct dir name
# and falls through to a real build instead of being skipped). Placed
# before the build-dir mktemp so a no-op exit does not leak /tmp.
#
# Honor REPLACE_OPENMPI so REPLACE_EXISTING=1 (which sets all four
# REPLACE_XPMEM/UCX/UCC/OPENMPI=1 at line 470-475) actually triggers
# a rebuild instead of being short-circuited here. Without this gate,
# the proper per-component check at line ~964 was unreachable and
# `--replace 1` was a silent no-op when OPENMPI_PATH already existed
# (slurm 8384, 2026-05-05: 19s exit with no rebuild despite
# REPLACE_EXISTING=1).
NOOP_RC=43
if [ -d "${OPENMPI_PATH}" ] && [ "${REPLACE_OPENMPI}" == "0" ]; then
   echo ""
   echo "[openmpi existence-check] ${OPENMPI_PATH} already installed; skipping."
   echo "                          pass --replace 1 (or --replace-openmpi 1) to force rebuild."
   echo ""
   exit ${NOOP_RC}
fi

# ── kernel-headers preflight ─────────────────────────────────────────
# XPMEM is a kernel-mode component; its configure step probes
#   /lib/modules/$(uname -r)/build/include/generated/uapi/linux/version.h
# (autodetected through the build/ symlink) and bails with
#   `configure: error: could not find kernel includes to use for configuration`
# if the file is missing. On Ubuntu 22.04 + HWE 6.5, that file is owned
# by linux-hwe-6.5-headers-${KERNEL_SERIES} (the *all-arch* parent), NOT
# the more obvious linux-headers-${KERNEL_RELEASE} arch-specific package.
#
# Some Warewulf-imaged nodes in the cluster (e.g. sh5-pl1-s12-09 / -36)
# have dpkg believe both packages are installed (status `ii`) while the
# .deb payloads were never delivered to disk. XPMEM then takes the slow
# path: ./autogen.sh + ./configure runs for ~5min then exits 1, openmpi
# rolls back, and 13+ downstream packages cascade with `MISSING-PREREQ`.
# slurm 8389/8390 (2026-05-05) wasted ~2h20m each this way on -36, and
# 8448 (2026-05-06) re-confirmed the same failure mode.
#
# This preflight catches a missing/broken kernel-headers tree in <1s and
# exits NOOP_RC=42 (MISSING-PREREQ, not failure) so main_setup.sh marks
# openmpi as "missing prereq, skipped" and downstream packages get the
# same clean SKIPPED label instead of a 1-hour build failure followed by
# a fail cascade. The fix on the affected node is the one-shot
# bare_system/fix_s12_36_kernel_headers.sbatch sbatch wrapper.
if [ "${BUILD_OPENMPI:-1}" == "1" ] && [ "${BUILD_XPMEM}" == "1" ]; then
   _XPMEM_KBUILD="/lib/modules/$(uname -r)/build"
   _XPMEM_VERSION_H="${_XPMEM_KBUILD}/include/generated/uapi/linux/version.h"
   if [ ! -d "${_XPMEM_KBUILD}" ] || [ ! -f "${_XPMEM_VERSION_H}" ]; then
      echo ""
      echo "=================================================================="
      echo "[openmpi preflight] FATAL: kernel headers tree is incomplete on"
      echo "                    $(hostname) (${_XPMEM_KBUILD})"
      echo "                    XPMEM cannot configure without it."
      echo ""
      echo "  expected: ${_XPMEM_VERSION_H}"
      [ -d "${_XPMEM_KBUILD}" ] || echo "  missing : ${_XPMEM_KBUILD}/ (whole dir)"
      [ -f "${_XPMEM_VERSION_H}" ] || echo "  missing : ${_XPMEM_VERSION_H}"
      echo ""
      echo "  Most likely cause: dpkg reports linux-headers + linux-hwe-*-headers"
      echo "  as installed, but the .deb payloads were never delivered to disk"
      echo "  (Warewulf overlay drift). Repair on the affected node with:"
      echo "    sbatch --nodelist=\$(hostname) bare_system/fix_s12_36_kernel_headers.sbatch"
      echo ""
      echo "  Skipping openmpi (rc=42, MISSING-PREREQ) -- downstream packages"
      echo "  will cascade as MISSING-PREREQ rather than build-failure."
      echo "=================================================================="
      echo ""
      exit 42
   fi
fi

OPENMPI_DEPS_BUILD_DIR=$(mktemp -d -t openmpi-deps-build.XXXXXX)
# Consolidated EXIT trap: build-dir cleanup (OPENMPI_DEPS_BUILD_DIR
# and OPENMPI_BUILD_DIR — the latter set later under the openmpi
# build branch) PLUS fail-cleanup of partial xpmem/ucx/ucc/openmpi
# installs + openmpi modulefile. Replaces the previous two separate
# inline `trap '... rm <dir>' EXIT` registrations (lines 508 and
# pre-refactor ~914), only the LAST of which actually survived bash's
# single-handler-per-signal model — so OPENMPI_DEPS_BUILD_DIR was
# silently leaked once the build branch's trap overwrote it. The
# consolidated handler also replaces the failed-install entries that
# used to live in main_setup.sh's PKG_CLEAN_DIRS / PKG_CLEAN_MODS
# tables for openmpi (drift-prone duplicate of the install layout
# encoded here).
# Run privileged when we can, unprivileged when we cannot. `${SUDO-sudo}` does
# NOT do this: the default applies only when SUDO is UNSET, and the sudo-mode
# resolution above sets it to the EMPTY STRING whenever the install path is
# group-writable. Every cleanup below then ran as the invoking user and could
# delete only what that user owned, leaving a half-removed install tree whose
# modulefile still resolved -- users got a module with no bin/mpirun
# (rocmplus-10.1.0 and -10.2.0, 2026-12-30). The sudo -n probe keeps this safe
# for genuinely unprivileged installs, which fall back to a plain call.
_ompi_priv() {
   if sudo -n true 2>/dev/null; then sudo "$@"; else "$@"; fi
}

_openmpi_on_exit() {
   local rc=$?
   [ -n "${OPENMPI_DEPS_BUILD_DIR:-}" ] && _ompi_priv rm -rf "${OPENMPI_DEPS_BUILD_DIR}"
   [ -n "${OPENMPI_BUILD_DIR:-}" ]      && _ompi_priv rm -rf "${OPENMPI_BUILD_DIR}"
   # attempted-but-failed markers (inventory 'F' glyph): persistent siblings
   # of the install dirs that survive the rm -rf below; cleared on success.
   # Inventory tracks openmpi/ucx/ucc/xpmem as separate rows. A marker is
   # written only for a component actually (re)built this run (…_BUILT_THIS_RUN),
   # so a skipped pre-existing component is not falsely flagged as failed.
   _ompi_marker_dir="$(dirname "${OPENMPI_PATH}")"
   # Components actually (re)built / cache-restored this run -- the ONLY
   # ones this run's failure is allowed to touch. A skipped pre-existing
   # component (…_BUILT_THIS_RUN=0) is left strictly alone.
   local _built_pkgs=""
   [ "${XPMEM_BUILT_THIS_RUN:-0}" = "1" ]   && _built_pkgs="${_built_pkgs} xpmem"
   [ "${UCX_BUILT_THIS_RUN:-0}" = "1" ]     && _built_pkgs="${_built_pkgs} ucx"
   [ "${UCC_BUILT_THIS_RUN:-0}" = "1" ]     && _built_pkgs="${_built_pkgs} ucc"
   [ "${OPENMPI_BUILT_THIS_RUN:-0}" = "1" ] && _built_pkgs="${_built_pkgs} openmpi"
   if [ ${rc} -ne 0 ]; then
      _ompi_priv mkdir -p "${_ompi_marker_dir}" 2>/dev/null || true
      for _ompi_pkg in ${_built_pkgs}; do
         _ompi_priv tee "${_ompi_marker_dir}/${_ompi_pkg}.FAILED" >/dev/null 2>/dev/null <<MARKER_EOF || true
FAILED package: ${_ompi_pkg}
ROCm SDK:        ${ROCM_PATH:-unknown}
ROCm token:      ${ROCM_VERSION:-unknown}
Date:            $(date -u +%Y-%m-%dT%H:%M:%SZ)
Setup script:    openmpi_setup.sh (EXIT-trap fail marker)
Reason:          build exited rc=${rc}; partial install wiped (see log_openmpi_*.txt).
MARKER_EOF
      done
   else
      _ompi_priv rm -f "${_ompi_marker_dir}/openmpi.FAILED" \
                          "${_ompi_marker_dir}/ucx.FAILED" \
                          "${_ompi_marker_dir}/ucc.FAILED" \
                          "${_ompi_marker_dir}/xpmem.FAILED"
   fi
   if [ ${rc} -ne 0 ] && [ "${KEEP_FAILED_INSTALLS}" != "1" ]; then
      # Remove ONLY components built this run, and only THIS run's
      # modulefile -- never the shared MODULE_PATH dir (holds every
      # version's modulefile + the default .modulerc) or a pre-existing
      # xpmem/ucx/ucc another openmpi version depends on. slurm-61661: a
      # second openmpi version's failed build used to wipe the in-use
      # 5.0.10 UCX/UCC/XPMEM because the old cleanup rm'd all four paths
      # unconditionally plus the whole MODULE_PATH.
      local _removed=""
      [ "${XPMEM_BUILT_THIS_RUN:-0}" = "1" ]   && { _ompi_priv rm -rf "${XPMEM_PATH}"; _removed="${_removed} xpmem"; }
      [ "${UCX_BUILT_THIS_RUN:-0}" = "1" ]     && { _ompi_priv rm -rf "${UCX_PATH}";   _removed="${_removed} ucx"; }
      [ "${UCC_BUILT_THIS_RUN:-0}" = "1" ]     && { _ompi_priv rm -rf "${UCC_PATH}";   _removed="${_removed} ucc"; }
      if [ "${OPENMPI_BUILT_THIS_RUN:-0}" = "1" ]; then
         _ompi_priv rm -rf "${OPENMPI_PATH}"
         [ -n "${OPENMPI_MODULEFILE:-}" ] && _ompi_priv rm -f "${OPENMPI_MODULEFILE}"
         _removed="${_removed} openmpi(+modulefile)"
      fi
      echo "[openmpi fail-cleanup] rc=${rc}: removed partial installs built this run:${_removed:- none (all components pre-existing/skipped)}"
   elif [ ${rc} -ne 0 ]; then
      echo "[openmpi fail-cleanup] rc=${rc} but KEEP_FAILED_INSTALLS=1: leaving artifacts on disk"
   fi
   return ${rc}
}
trap _openmpi_on_exit EXIT

# ---------------------------------------------------------------------------
# MI300A UCX CMA-EFAULT mitigations -- decided ONCE here, consumed later.
#
# The bug: on ROCm >= 10.1 / AFAR >= 24, MI300A (gfx942 APU), UCX 1.19.1
# misclassifies host-range coherent/unified-memory GPU buffers as HOST memory
# (its default ELF-reloc memory hook misses HSA allocations resolved via
# dlopen/dlsym), routes them through the CMA (cross-memory-attach) transport,
# and cma_ep's process_vm_readv() then EFAULTs cross-process on the APU's
# coherent VMAs -- aborting GPU-aware p2p (MPI_Ghost_Exchange_Ver3/Ver6) and the
# UCX-native collective path (GPUAwareOpenMPI_UCC_OpenMP_AllReduce). Passes on
# ROCm <= 7.2.x. Two independent mitigations, each with its own gate:
#
#   (A) PR openucx/ucx#11887 SOURCE FIX  [--ucx-rocm-patch, default auto]
#       Teaches UCX's ROCm memory hooks to install in bistro (binary-
#       instrumentation) mode, so coherent/USM allocations are correctly
#       classified as device memory and never routed to CMA. This is the real
#       fix we want to validate for upstream / next-ROCm inclusion. It is a
#       build-time, hardware-independent source change, so it is gated on
#       VERSION ONLY: the affected ROCm range AND the UCX release the patch was
#       cut+validated against (1.19.1). Applying it on MI300X or a login node is
#       harmless (just correct memtype classification), and the module is
#       deployed cluster-wide, so we do NOT hardware-gate the patch.
#
#   (B) OLD UCX_TLS=^cma ENV WORKAROUND  [--ucx-cma-workaround, default 0/off]
#       Removes the CMA transport so intra-node single-copy uses xpmem instead.
#       Superseded by (A); kept OFF by default as a fallback / A-vs-B knob.
#       Because it is a runtime behavior change (forces xpmem), its auto mode is
#       gated on VERSION *and* MI300A hardware so it never needlessly fires on a
#       discrete MI300X.
#
#   (C) UCX_PROTO_ENABLE=n ENV WORKAROUND  [--ucx-proto-workaround, default auto]
#       A SEPARATE defect with the same blast radius: on MI300A, an 8 KB device
#       buffer Isend/Irecv exchange in UCX's "protocols v2" rendezvous path stalls
#       ~88 ms, against 0.075 ms once protocols v1 is selected (measured on
#       smc300a SPX, ROCm 10.1 nightly, UCX 1.19.1). It is NOT the memtype/CMA bug:
#       neither (A), UCX_MEMTYPE_CACHE=n nor UCX_TLS=^cma changes it, and it
#       reproduces on ROCm 7.2.4, which is the known-good baseline for (A). So its
#       auto mode carries no ROCm condition, only MI300A hardware AND UCX < 1.23.0:
#       1.23.0 fixes the stall and makes v2 the faster path again (0.027 ms vs
#       0.091 ms per 8 KB device exchange, MI300A/ROCm 10.1), so forcing v1 there
#       would be a ~3x pessimization. The cost on affected versions is real but
#       small off the APU (MI250 small-message traffic is ~15-25% slower under v1),
#       which is why the hardware half of the gate is the APU and not every GPU.
#
# "Affected version" = SDK numeric major.minor >= 10.1 (regular releases +
# datestamped nightlies like 10.1.0a20260811; NOT 10.0.x / 7.2.x) OR the AFAR
# flang-release tag >= 24 (afar-24.x is the first ROCm-10-era AFAR drop; the
# afar-22.x/23.x lines are ROCm 7.x/7.1x). AFAR is gated on the release tag, not
# its .info/version numeric, which can read 10.0.x while still needing the fix.
# MI300A is disambiguated from the gfx942-sharing MI300X via the APU's PCI id
# 0x74a0 (== the bug report's 1002:74a0, and the same signal
# bare_system/rocm10-guard-layer2/rocprof_guard.c uses). All probes are guarded
# for set -eo pipefail. Ref: https://github.com/openucx/ucx/pull/11887 .
# ---------------------------------------------------------------------------
# (1) Is the ROCm version in the affected range? (used by BOTH mitigations)
_ucx_cma_version_hit=0
# (1a) regular release / nightly: SDK numeric major.minor >= 10.1. The regex
# ignores any trailing "aYYYYMMDD" nightly suffix (10.1.0a20260811 -> 10 . 1).
if [[ "${ROCM_VERSION}" =~ ^([0-9]+)\.([0-9]+) ]]; then
   _ucx_cma_major="${BASH_REMATCH[1]}"
   _ucx_cma_minor="${BASH_REMATCH[2]}"
   if [ "${_ucx_cma_major}" -gt 10 ]; then
      _ucx_cma_version_hit=1
   elif [ "${_ucx_cma_major}" -eq 10 ] && [ "${_ucx_cma_minor}" -ge 1 ]; then
      _ucx_cma_version_hit=1
   fi
   unset _ucx_cma_major _ucx_cma_minor
fi
# (1b) AFAR drop: flang-release tag >= 24 (afar-24.x == the ROCm 10.x AFAR line).
# The tag lives in the module name (rocm/afar-24.1.0-10.1.0), the ROCM_PATH
# basename (rocm-afar-24.1.0), and LOADEDMODULES -- check all three.
if [ "${_ucx_cma_version_hit}" -eq 0 ]; then
   _ucx_cma_afar_str="${ROCM_MODULE_NAME:-} ${ROCM_PATH:-} ${LOADEDMODULES:-}"
   if [[ "${_ucx_cma_afar_str}" =~ afar-([0-9]+)\. ]]; then
      _ucx_cma_afar_rel="${BASH_REMATCH[1]}"
      if [ "${_ucx_cma_afar_rel}" -ge 24 ]; then
         _ucx_cma_version_hit=1
      fi
      unset _ucx_cma_afar_rel
   fi
   unset _ucx_cma_afar_str
fi

# (2) PR #11887 source-patch decision (version-gated, hardware-independent).
APPLY_UCX_ROCM_PATCH=0
case "${UCX_ROCM_PATCH}" in
   1) APPLY_UCX_ROCM_PATCH=1 ;;
   0) APPLY_UCX_ROCM_PATCH=0 ;;
   *) # auto: affected ROCm range AND the UCX release the patch was validated on
      if [ "${_ucx_cma_version_hit}" -eq 1 ] && \
         [[ "${UCX_VERSION}" =~ ^(1\.19\.1|1\.21\.1|1\.22\.0)$ ]]; then
         APPLY_UCX_ROCM_PATCH=1
      fi
      ;;
esac

# (3) Is this MI300A (APU) hardware? Both env workarounds below gate on it, so
# probe once. Disambiguate from the gfx942-sharing discrete MI300X via PCI id
# 0x74a0. rocminfo is only a fallback (needs a runnable ROCm and can die on glibc
# skew), so read /sys directly first.
_ucx_is_mi300a=0
for _ucx_pci_dev in /sys/bus/pci/devices/*/device; do
   [ -r "${_ucx_pci_dev}" ] || continue
   if grep -qi '0x74a0' "${_ucx_pci_dev}" 2>/dev/null; then
      _ucx_is_mi300a=1
      break
   fi
done
unset _ucx_pci_dev
if [ "${_ucx_is_mi300a}" -eq 0 ] && rocminfo 2>/dev/null | grep -qi 'MI300A'; then
   _ucx_is_mi300a=1
fi

# (4) Old UCX_TLS=^cma workaround decision: version AND MI300A hardware.
APPLY_UCX_CMA_WORKAROUND=0
case "${UCX_CMA_WORKAROUND}" in
   1) APPLY_UCX_CMA_WORKAROUND=1 ;;
   0) APPLY_UCX_CMA_WORKAROUND=0 ;;
   *) # auto
      if [ "${_ucx_cma_version_hit}" -eq 1 ] && [ "${_ucx_is_mi300a}" -eq 1 ]; then
         APPLY_UCX_CMA_WORKAROUND=1
      fi
      ;;
esac

# (5) UCX_PROTO_ENABLE=n decision. Gated on MI300A hardware AND UCX < 1.23.0.
# The stall is ROCm-version-independent (measured on 7.2.4 through 10.2), so
# there is no ROCm condition -- but it IS fixed in UCX 1.23.0, where protocols v2
# is the faster path again (0.027 ms vs 0.091 ms per 8 KB device exchange on
# MI300A/ROCm 10.1), so forcing v1 there would be a ~3x pessimization.
_ucx_proto_affected=1
if [[ "${UCX_VERSION}" =~ ^([0-9]+)\.([0-9]+) ]]; then
   _ucx_pv_major="${BASH_REMATCH[1]}"
   _ucx_pv_minor="${BASH_REMATCH[2]}"
   if [ "${_ucx_pv_major}" -gt 1 ] ||
      { [ "${_ucx_pv_major}" -eq 1 ] && [ "${_ucx_pv_minor}" -ge 23 ]; }; then
      _ucx_proto_affected=0
   fi
   unset _ucx_pv_major _ucx_pv_minor
fi
APPLY_UCX_PROTO_WORKAROUND=0
case "${UCX_PROTO_WORKAROUND}" in
   1) APPLY_UCX_PROTO_WORKAROUND=1 ;;
   0) APPLY_UCX_PROTO_WORKAROUND=0 ;;
   *) # auto. An `if` rather than `[ … ] && …`: the latter would make the case
      # arm exit non-zero when the test fails, which set -e treats as fatal.
      if [ "${_ucx_is_mi300a}" -eq 1 ] && [ "${_ucx_proto_affected}" -eq 1 ]; then
         APPLY_UCX_PROTO_WORKAROUND=1
      fi
      ;;
esac

# (6) UCX_TLS=^rc_verbs decision. On the SMC MI300A nodes (five Broadcom bnxt_re
# RoCE ports) a 4-rank GPU-aware OpenMP run aborts in UCX wireup with
# "wireup.c:2081 Fatal: endpoint reconfiguration not supported yet": the lane set
# the endpoint was first wired with stops matching what a later operation needs,
# and UCX cannot re-wire. Measured boundaries (2026-12-31):
#   - the lane is rc_verbs specifically: ^rc_verbs PASSes, ^ud_verbs still FAILs;
#   - hardware, with GPU arch held constant: smc300a (gfx942, 5x bnxt_re) FAILs,
#     sh5 (gfx942, no RDMA devices) PASSes; MI250 (gfx90a, mlx5) also PASSes;
#   - scale: 2 ranks PASS, 4 ranks FAIL;
#   - not version-introduced: UCX 1.19.1 and 1.22.0 builds fail alike, and neither
#     PR #11887 nor UCX_PROTO_ENABLE=n changes it.
# It is a general UCX limitation rather than a Broadcom bug -- the same abort is
# reachable on sh5 and MI250 by removing rocm_ipc -- so the real fix is upstream.
#
# DEFAULT AUTO-ON, decided on measurement rather than on "RoCE is precious":
#   - rc_verbs carries no GPU traffic on these NICs as shipped. An inter-node Isend
#     from a hipMalloc buffer dies in ib_md.c:308 with "ibv_reg_mr(...) failed:
#     Bad address" / "failed to register address (rocm) on md[4]=bnxt_re0"; host
#     buffers register fine. UCX_ROCM_COPY_DMABUF=y (off by default) fixes THAT
#     and gives ~17 GB/s device-to-device between nodes, but does not touch the
#     wireup abort -- the two are independent, and dmabuf is worth enabling on its
#     own merits once the abort is fixed upstream.
#   - that bandwidth is the whole cost: 8 MB host exchange between two SMC nodes
#     is 0.385 ms with rc_verbs and 1.65-1.89 ms without (~4.6x). Below ~8 KB
#     excluding it is actually faster (0.019 vs 0.054 ms).
#   - the abort is intermittent, ~7/8 runs, so judge candidates over repeats, not
#     one run. Over 8 repeats of the 4-rank case: baseline 7/8 fail, ^rc_verbs
#     0/8, UCX_MAX_RNDV_LANES=1 7/8 (it is NOT a fix; a single lucky pass made it
#     look like one), UCX_ROCM_COPY_DMABUF=y 8/8.
#   - the asymmetry decides it: with the exclusion baked in, a host-memory code
#     that wants RoCE back just sets UCX_TLS (the modulefile note says so); without
#     it, a GPU-aware job aborts inside UCX wireup with no indication of a remedy.
# Pass --ucx-rc-verbs-workaround 0 on sites that prefer the bandwidth.
_ucx_has_bnxt_re=0
for _ucx_ib_dev in /sys/class/infiniband/*; do
   case "$(basename "${_ucx_ib_dev}")" in bnxt_re*) _ucx_has_bnxt_re=1 ;; esac
done
unset _ucx_ib_dev
APPLY_UCX_RC_VERBS_WORKAROUND=0
case "${UCX_RC_VERBS_WORKAROUND}" in
   1) APPLY_UCX_RC_VERBS_WORKAROUND=1 ;;
   0) APPLY_UCX_RC_VERBS_WORKAROUND=0 ;;
   *) # auto
      if [ "${_ucx_is_mi300a}" -eq 1 ] && [ "${_ucx_has_bnxt_re}" -eq 1 ]; then
         APPLY_UCX_RC_VERBS_WORKAROUND=1
      fi
      ;;
esac

unset _ucx_cma_version_hit _ucx_is_mi300a _ucx_proto_affected _ucx_has_bnxt_re
echo "openmpi: UCX MI300A mitigations -> patch(openucx#11887)=${APPLY_UCX_ROCM_PATCH}" \
     "cma-workaround=${APPLY_UCX_CMA_WORKAROUND}" \
     "proto-workaround=${APPLY_UCX_PROTO_WORKAROUND}" \
     "rc-verbs-workaround=${APPLY_UCX_RC_VERBS_WORKAROUND}" \
     "(ROCM_VERSION=${ROCM_VERSION}, UCX=${UCX_VERSION}, module=${ROCM_MODULE_NAME:-?}," \
     "flags: --ucx-rocm-patch=${UCX_ROCM_PATCH} --ucx-cma-workaround=${UCX_CMA_WORKAROUND}" \
     "--ucx-proto-workaround=${UCX_PROTO_WORKAROUND}" \
     "--ucx-rc-verbs-workaround=${UCX_RC_VERBS_WORKAROUND})"

#
# Install XPMEM
#

if [ "${BUILD_XPMEM}" == "1" ]; then
   if [[ -d "${XPMEM_PATH}" ]] && [[ "${REPLACE_XPMEM}" == "0" ]] ; then
      echo "There is a previous installation and the replace flag is false"
      echo "  use --replace to request replacing the current installation"
   else
      XPMEM_BUILT_THIS_RUN=1
      if [[ -d "${XPMEM_PATH}" ]] && [[ "${REPLACE_XPMEM}" != "0" ]] ; then
         ${SUDO_XPMEM} rm -rf "${XPMEM_PATH}"
      fi
      if [[ "$USE_CACHE_BUILD" == "1" ]] && [[ -f ${CACHE_FILES}/xpmem-${XPMEM_VERSION}.tgz ]]; then
         echo ""
         echo "============================"
         echo " Installing Cached XPMEM"
         echo "============================"
         echo ""

         #install the cached version
         echo "cached file is ${CACHE_FILES}/xpmem-${XPMEM_VERSION}.tgz"
         ${SUDO_XPMEM} mkdir -p ${XPMEM_PATH}
         cd ${INSTALL_PATH}
         ${SUDO_XPMEM} tar -xzpf ${CACHE_FILES}/xpmem-${XPMEM_VERSION}.tgz
         if [ "${USER}" != "root" ]; then
            ${SUDO_XPMEM} find ${XPMEM_PATH} -type f -execdir chown root:root "{}" +
            ${SUDO_XPMEM} find ${XPMEM_PATH} -type d -execdir chown root:root "{}" +
         fi
         if [ "${USER}" != "sysadmin" ]; then
            ${SUDO} rm "${CACHE_FILES}"/xpmem-${XPMEM_VERSION}.tgz
         fi
      else

         echo ""
         echo "============================"
         echo " Building XPMEM"
         echo "============================"
         echo ""

         cd "${OPENMPI_DEPS_BUILD_DIR}"

         XPMEM_DOWNLOAD_URL=https://github.com/openucx/xpmem/archive/refs/tags/v${XPMEM_VERSION}.tar.gz
         count=0
         while [ "$count" -lt 3 ]; do
            wget -q --continue --tries=10 ${XPMEM_DOWNLOAD_URL} && break
            count=$((count+1))
         done
         if [ ! -f v${XPMEM_VERSION}.tar.gz ]; then
            echo "Failed to download v${XPMEM_VERSION}.tar.gz package from: "
            echo "    ${XPMEM_DOWNLOAD_URL} ... exiting"
            exit 1
         else
            MD5SUM_XPMEM=`md5sum v${XPMEM_VERSION}.tar.gz | cut -f1 -d' ' `
            if [[ "${XPMEM_MD5CHECKSUM}" =~ "skip" ]]; then
               echo "MD5SUM is ${MD5SUM_XPMEM}, no check requested"
            elif [[ "${MD5SUM_XPMEM}" == "${XPMEM_MD5CHECKSUM}" ]]; then
               echo "MD5SUM is verified: actual ${MD5SUM_XPMEM}, expecting ${XPMEM_MD5CHECKSUM}"
            else
               echo "Error: Wrong MD5Sum for v${XPMEM_VERSION}.tar.gz:"
               echo "MD5SUM is ${MD5SUM_XPMEM}, expecting ${XPMEM_MD5CHECKSUM}"
               exit 1
            fi
         fi
         tar xzf v${XPMEM_VERSION}.tar.gz
         cd xpmem-${XPMEM_VERSION}

         ./autogen.sh
         ./configure --prefix=${XPMEM_PATH}

         # S7.A: scale parallel build to all allocated cores instead of a
         # hardcoded 16 on a 48-core compute node. Audited as S7.A in
         # slurm-7935-rocmplus-7.0.1.out. `make install` kept serial --
         # mostly file copies, no measurable benefit from -j.
         make -j $(nproc)
         if [[ "${DRY_RUN}" == "0" ]]; then
            if [ -n "${SUDO_XPMEM}" ]; then
               ${SUDO_XPMEM} -E env "PATH=$PATH" make install
            else
               make install
            fi
         fi

      cd "${OPENMPI_DEPS_BUILD_DIR}"
      # trap handles cleanup of xpmem-${XPMEM_VERSION} and the tarball
   fi

   if [[ ! -d ${XPMEM_PATH}/lib ]] ; then
         echo "XPMEM (OpenMPI) installation failed -- missing installation directories"
         echo " XPMEM Installation path is ${XPMEM_PATH}"
         ls -l "${XPMEM_PATH}"
         exit 1
      fi
   fi
fi

# ── Inlined PR openucx/ucx#11887 (ROCm bistro memory-hook fix) ──────
# write_ucx_rocm_patch: emit the vendored unified diff to stdout. Inlined via a
# single-quoted heredoc (verbatim, no shell expansion) so this script is fully
# self-contained -- a user who copies only openmpi_setup.sh still gets the fix.
# The UCX build materializes this to a temp file and git-applies it. To refresh:
# replace the body between the UCX_PR11887_PATCH_EOF markers with a new `git diff`, or drop a
# sidecar comm/scripts/ucx_rocm_hook_mode.patch (which takes precedence).
write_ucx_rocm_patch() {
   cat <<'UCX_PR11887_PATCH_EOF'
diff --git a/buildlib/pr/rocm/test_malloc_hook.sh b/buildlib/pr/rocm/test_malloc_hook.sh
new file mode 100644
index 00000000000..30863af4dd4
--- /dev/null
+++ b/buildlib/pr/rocm/test_malloc_hook.sh
@@ -0,0 +1,68 @@
+#!/bin/bash -eExl
+realdir=$(realpath $(dirname $0))
+source ${realdir}/../../az-helpers.sh
+
+#
+# Prepare build environment
+#
+WORKSPACE=${WORKSPACE:=$PWD}
+ucx_inst=${WORKSPACE}/install
+
+prepare() {
+	echo " ==== Prepare ===="
+	env
+	cd ${WORKSPACE}
+	mkdir -p build-test
+	cd build-test
+}
+
+#
+# Check ROCm (amdgpu/kfd) driver is present
+#
+check_rocm_driver() {
+	if [ ! -e "/dev/kfd" ]; then
+		azure_log_error "ROCm KFD device /dev/kfd not found"
+		exit 1
+	fi
+}
+
+build() {
+	../contrib/configure-devel --enable-gtest --without-valgrind --enable-examples --with-rocm --prefix=$ucx_inst
+
+	make -j$(nproc)
+}
+
+test_malloc_hook_mode() {
+	mode=$1
+
+	export UCX_MEM_ROCM_HOOK_MODE=${mode}
+
+	# Test hooks in gtest for the selected hook mode. Check the exit status
+	# explicitly: a login shell (-l) may reset errexit, so a failing gtest
+	# would otherwise not fail the script.
+	if ! UCX_MEM_LOG_LEVEL=diag ./test/gtest/gtest --gtest_filter='rocm_hooks.*'
+	then
+		azure_log_error "rocm memory hooks test failed in ${mode} mode"
+		exit 1
+	fi
+
+	unset UCX_MEM_ROCM_HOOK_MODE
+}
+
+test_malloc_hook() {
+	echo "==== Running rocm malloc hooks test, using ELF relocation table ===="
+	test_malloc_hook_mode 'reloc'
+
+	echo "==== Running rocm malloc hooks test, using binary instrumentation ===="
+	test_malloc_hook_mode 'bistro'
+
+	echo "==== Running rocm malloc hooks test with far jump, using binary instrumentation ===="
+	export UCX_MEM_BISTRO_FORCE_FAR_JUMP=y
+	test_malloc_hook_mode 'bistro'
+	unset UCX_MEM_BISTRO_FORCE_FAR_JUMP
+}
+
+prepare
+build
+check_rocm_driver
+test_malloc_hook
diff --git a/src/ucm/api/ucm.h b/src/ucm/api/ucm.h
index 8d04e4860a6..d2d3812783e 100644
--- a/src/ucm/api/ucm.h
+++ b/src/ucm/api/ucm.h
@@ -219,6 +219,7 @@ typedef struct ucm_global_config {
     int                  enable_malloc_hooks;         /* Enable installing malloc hooks */
     int                  enable_malloc_reloc;         /* Enable installing malloc relocations */
     uint64_t             cuda_hook_modes;             /* Bitmap of allowed cuda hooks modes */
+    uint64_t             rocm_hook_modes;             /* Bitmap of allowed rocm hooks modes */
     int                  enable_dynamic_mmap_thresh;  /* Enable adaptive mmap threshold */
     size_t               alloc_alignment;             /* Alignment for memory allocations */
     int                  dlopen_process_rpath;        /* Process RPATH section in dlopen hook */
diff --git a/src/ucm/bistro/bistro_x86_64.c b/src/ucm/bistro/bistro_x86_64.c
index 9ea9d61be3a..65f49653534 100644
--- a/src/ucm/bistro/bistro_x86_64.c
+++ b/src/ucm/bistro/bistro_x86_64.c
@@ -65,6 +65,18 @@ typedef struct {
     uint64_t                  addr;
 } UCS_S_PACKED ucm_bistro_jcc_xlt_t;
 
+/* Translation of RIP-relative "mov %reg, disp32(%rip)" (load form) into a
+ * position-independent sequence, since the relocated code is not guaranteed to
+ * be within 32-bit range of the referenced address:
+ *   movabs $addr64, %reg  ; $addr64 = $disp32 + %rip
+ *   mov    (%reg), %reg
+ */
+typedef struct {
+    uint8_t  movabs_reg[2]; /* REX.W ; 0xB8+reg */
+    uint64_t addr;
+    uint8_t  mov_load[3];   /* REX.W ; 0x8B ; ModR/M */
+} UCS_S_PACKED ucm_bistro_mov_rip_xlt_t;
+
 
 /* REX prefix */
 #define UCM_BISTRO_X86_REX_MASK  0xF0 /* Mask */
@@ -88,6 +100,15 @@ typedef struct {
 /* MOV Ev,Gv */
 #define UCM_BISTRO_X86_MOV_EV_GV 0x89
 
+/* MOV Gv,Ev - load form "mov r64, r/m64" */
+#define UCM_BISTRO_X86_MOV_GV_EV 0x8B
+
+/* ENDBR64 (CET landing pad): F3 0F 1E FA */
+#define UCM_BISTRO_X86_ENDBR64_B0 0xF3
+#define UCM_BISTRO_X86_ENDBR64_B1 0x0F
+#define UCM_BISTRO_X86_ENDBR64_B2 0x1E
+#define UCM_BISTRO_X86_ENDBR64_B3 0xFA
+
 /* MOV immediate word or double into word, double, or quad register
  * "mov $imm32, %reg"
  */
@@ -107,6 +128,7 @@ typedef struct {
 #define UCM_BISTRO_X86_MODRM_MOD_DISP32 2 /* 0b10 */
 #define UCM_BISTRO_X86_MODRM_MOD_REG    3 /* 0b11 */
 #define UCM_BISTRO_X86_MODRM_RM_SIB     4 /* 0b100 */
+#define UCM_BISTRO_X86_MODRM_RM_DISP32  5 /* 0b101 (%rbp / RIP-relative disp32) */
 
 /* ModR/M encoding for SUB RSP
  * mod=0b11, reg=0b101 (SUB as opcode extension), r/m=0b100
@@ -123,6 +145,10 @@ typedef struct {
 #define UCM_BISTRO_X86_JCC_FIRST 0x70
 #define UCM_BISTRO_X86_JCC_LAST  0x7F
 
+/* Grp 5 (0xFF); only the indirect near jump extension (reg=/4) is handled */
+#define UCM_BISTRO_X86_GRP5     0xFF
+#define UCM_BISTRO_X86_GRP5_JMP 4 /* reg field /4: JMP r/m64 */
+
 
 ucs_status_t ucm_bistro_relocate_one(ucm_bistro_relocate_context_t *ctx)
 {
@@ -138,7 +164,8 @@ ucs_status_t ucm_bistro_relocate_one(ucm_bistro_relocate_context_t *ctx)
         .jmp_out = {0xeb, 0x0e},
         .jmp_rip = {0xff, 0x25, 0}
     };
-    uint8_t rex, opcode, modrm, mod;
+    ucm_bistro_mov_rip_xlt_t mov_rip;
+    uint8_t rex, opcode, modrm, mod, reg;
     size_t dst_length;
     uint64_t jmpdest;
     int32_t disp32;
@@ -154,7 +181,16 @@ ucs_status_t ucm_bistro_relocate_one(ucm_bistro_relocate_context_t *ctx)
         rex = 0;
     }
 
-    if (((rex == 0) || rex == UCM_BISTRO_X86_REX_B) &&
+    if ((rex == 0) && (opcode == UCM_BISTRO_X86_ENDBR64_B0) &&
+        (*(const uint8_t*)ctx->src_p                 == UCM_BISTRO_X86_ENDBR64_B1) &&
+        (((const uint8_t*)ctx->src_p)[1]             == UCM_BISTRO_X86_ENDBR64_B2) &&
+        (((const uint8_t*)ctx->src_p)[2]             == UCM_BISTRO_X86_ENDBR64_B3)) {
+        /* endbr64 (CET landing pad) - position independent, copy verbatim */
+        ucs_serialize_next(&ctx->src_p, const uint8_t); /* 0x0F */
+        ucs_serialize_next(&ctx->src_p, const uint8_t); /* 0x1E */
+        ucs_serialize_next(&ctx->src_p, const uint8_t); /* 0xFA */
+        goto out_copy_src;
+    } else if (((rex == 0) || rex == UCM_BISTRO_X86_REX_B) &&
         ((opcode & UCM_BISTRO_X86_PUSH_R_MASK) == UCM_BISTRO_X86_PUSH_R)) {
         /* push reg */
         goto out_copy_src;
@@ -195,6 +231,37 @@ ucs_status_t ucm_bistro_relocate_one(ucm_bistro_relocate_context_t *ctx)
                 goto out_copy_src;
             }
         }
+    } else if ((rex == UCM_BISTRO_X86_REX_W) &&
+               (opcode == UCM_BISTRO_X86_MOV_GV_EV)) {
+        modrm = *ucs_serialize_next(&ctx->src_p, const uint8_t);
+        /* Handle RIP-relative load "mov disp32(%rip), %reg" (mod=00, r/m=101).
+         * Emitted e.g. by CET-built dispatch thunks that load an API table
+         * pointer. Translate to an absolute-address load, because the relocated
+         * code is not guaranteed to be within 32-bit range of the target. */
+        if ((modrm & 0xC7) == UCM_BISTRO_X86_MODRM_RM_DISP32) {
+            reg = (modrm >> UCM_BISTRO_X86_MODRM_REG_SHIFT) &
+                  UCS_MASK(UCM_BISTRO_X86_MODRM_RM_BITS);
+            /* rm=100 (SIB) and rm=101 (disp8/RIP) can't encode "mov (%reg),
+             * %reg" directly; %rsp/%rbp are never used to hold a loaded
+             * pointer, so leave those unsupported. */
+            if ((reg != UCM_BISTRO_X86_MODRM_RM_SIB) &&
+                (reg != UCM_BISTRO_X86_MODRM_RM_DISP32)) {
+                disp32              = *ucs_serialize_next(&ctx->src_p,
+                                                          const int32_t);
+                mov_rip.movabs_reg[0] = UCM_BISTRO_X86_REX_W;
+                mov_rip.movabs_reg[1] = UCM_BISTRO_X86_MOV_IR | reg;
+                mov_rip.addr          = (uintptr_t)UCS_PTR_BYTE_OFFSET(
+                                                ctx->src_p, disp32);
+                mov_rip.mov_load[0]   = UCM_BISTRO_X86_REX_W;
+                mov_rip.mov_load[1]   = UCM_BISTRO_X86_MOV_GV_EV;
+                /* ModR/M: mod=00, reg=reg, r/m=reg -> "mov (%reg), %reg" */
+                mov_rip.mov_load[2]   = (reg << UCM_BISTRO_X86_MODRM_REG_SHIFT) |
+                                        reg;
+                copy_src              = &mov_rip;
+                dst_length            = sizeof(mov_rip);
+                goto out_copy;
+            }
+        }
     } else if ((rex == 0) && ((opcode & UCM_BISTRO_X86_MOV_IR_MASK) ==
                               UCM_BISTRO_X86_MOV_IR)) {
         /* mov $imm32, %reg */
@@ -244,6 +311,40 @@ ucs_status_t ucm_bistro_relocate_one(ucm_bistro_relocate_context_t *ctx)
         /* Prevent patching past jump target */
         ctx->src_end   = ucs_min(ctx->src_end, (void*)jmpdest);
         goto out_copy;
+    } else if (((rex == 0) || (rex == UCM_BISTRO_X86_REX_B)) &&
+               (opcode == UCM_BISTRO_X86_GRP5)) {
+        /* Grp 5: handle only "jmp r/m64" (reg=/4), which heads ROCr HSA
+         * dispatch thunks (endbr64; mov tbl(%rip),%rax; jmp *off(%rax)). The
+         * register/memory addressing form is position independent, so it can
+         * be copied verbatim; only the RIP-relative form needs translation and
+         * is left unsupported. */
+        modrm = *ucs_serialize_next(&ctx->src_p, const uint8_t);
+        mod   = modrm >> UCM_BISTRO_X86_MODRM_MOD_SHIFT;
+        reg   = (modrm >> UCM_BISTRO_X86_MODRM_REG_SHIFT) &
+                UCS_MASK(UCM_BISTRO_X86_MODRM_RM_BITS);
+        if (reg == UCM_BISTRO_X86_GRP5_JMP) {
+            if (mod != UCM_BISTRO_X86_MODRM_MOD_REG) {
+                switch (modrm & UCS_MASK(UCM_BISTRO_X86_MODRM_RM_BITS)) {
+                case UCM_BISTRO_X86_MODRM_RM_DISP32:
+                    if (mod == 0) {
+                        /* "jmp *disp32(%rip)": position dependent */
+                        return UCS_ERR_UNSUPPORTED;
+                    }
+                    break;
+                case UCM_BISTRO_X86_MODRM_RM_SIB:
+                    ucs_serialize_next(&ctx->src_p, const uint8_t); /* SIB */
+                    break;
+                }
+                if (mod == UCM_BISTRO_X86_MODRM_MOD_DISP8) {
+                    ucs_serialize_next(&ctx->src_p, const uint8_t);  /* disp8 */
+                } else if (mod == UCM_BISTRO_X86_MODRM_MOD_DISP32) {
+                    ucs_serialize_next(&ctx->src_p, const uint32_t); /* disp32 */
+                }
+            }
+            /* Unconditional transfer - do not relocate past it */
+            ctx->src_end = ucs_min(ctx->src_end, ctx->src_p);
+            goto out_copy_src;
+        }
     }
 
     /* Could not recognize the instruction */
diff --git a/src/ucm/rocm/rocmmem.c b/src/ucm/rocm/rocmmem.c
index 0470e42958c..601239af8b1 100644
--- a/src/ucm/rocm/rocmmem.c
+++ b/src/ucm/rocm/rocmmem.c
@@ -10,9 +10,11 @@
 #include <ucm/rocm/rocmmem.h>
 
 #include <ucm/event/event.h>
+#include <ucm/mmap/mmap.h>
 #include <ucm/util/log.h>
 #include <ucm/util/reloc.h>
 #include <ucm/util/replace.h>
+#include <ucm/bistro/bistro.h>
 #include <ucs/debug/assert.h>
 #include <ucm/util/sys.h>
 #include <ucs/sys/compiler.h>
@@ -25,11 +27,15 @@
 #include <stdlib.h>
 #include <string.h>
 
-UCM_DEFINE_REPLACE_DLSYM_FUNC(hsa_amd_memory_pool_allocate, hsa_status_t,
-                              HSA_STATUS_ERROR, hsa_amd_memory_pool_t,
-                              size_t, uint32_t, void**)
-UCM_DEFINE_REPLACE_DLSYM_FUNC(hsa_amd_memory_pool_free, hsa_status_t,
-                              HSA_STATUS_ERROR, void*)
+/* Use the PTR variant so that ucm_orig_<fn> is a function pointer that bistro
+ * can redirect to the relocated (trampoline) original, allowing us to intercept
+ * callers that resolve the HSA symbol via dlopen/dlsym, which the reloc/GOT 
+ * hook cannot see. */
+UCM_DEFINE_REPLACE_DLSYM_PTR_FUNC(hsa_amd_memory_pool_allocate, hsa_status_t,
+                                  HSA_STATUS_ERROR, hsa_amd_memory_pool_t,
+                                  size_t, uint32_t, void**)
+UCM_DEFINE_REPLACE_DLSYM_PTR_FUNC(hsa_amd_memory_pool_free, hsa_status_t,
+                                  HSA_STATUS_ERROR, void*)
 
 static UCS_F_ALWAYS_INLINE void
 ucm_dispatch_mem_type_alloc(void *addr, size_t length, ucs_memory_type_t mem_type)
@@ -129,45 +135,124 @@ hsa_status_t ucm_hsa_amd_memory_pool_allocate(
     return status;
 }
 
-static ucm_reloc_patch_t patches[] = {
-    {UCS_PP_MAKE_STRING(hsa_amd_memory_pool_allocate),
-     ucm_override_hsa_amd_memory_pool_allocate},
-    {UCS_PP_MAKE_STRING(hsa_amd_memory_pool_free),
-     ucm_override_hsa_amd_memory_pool_free},
-    {NULL, NULL}
+#define UCM_ROCM_FUNC_ENTRY(_func) \
+    { \
+        {UCS_PP_MAKE_STRING(_func), ucm_override_##_func}, \
+        (void**)&ucm_orig_##_func \
+    }
+
+typedef struct {
+    ucm_reloc_patch_t patch;
+    void              **orig_func_ptr;
+} ucm_rocm_func_t;
+
+static ucm_rocm_func_t ucm_rocm_funcs[] = {
+    UCM_ROCM_FUNC_ENTRY(hsa_amd_memory_pool_allocate),
+    UCM_ROCM_FUNC_ENTRY(hsa_amd_memory_pool_free),
+    {{NULL, NULL}, NULL}
 };
 
+static ucs_status_t
+ucm_rocmmem_install_hooks(ucm_mmap_hook_mode_t mode, int *installed_hooks_p)
+{
+    ucm_rocm_func_t *func;
+    ucs_status_t status;
+    void *func_ptr;
+    int count;
+
+    if (*installed_hooks_p & UCS_BIT(mode)) {
+        return UCS_OK;
+    }
+
+    if (!(ucm_global_opts.rocm_hook_modes & UCS_BIT(mode))) {
+        /* Disabled by configuration */
+        ucm_debug("rocm memory hooks mode %s is disabled",
+                  ucm_mmap_hook_modes[mode]);
+        return UCS_OK;
+    }
+
+    count = 0;
+    for (func = ucm_rocm_funcs; func->patch.symbol != NULL; ++func) {
+        func_ptr = ucm_reloc_get_orig(func->patch.symbol, func->patch.value);
+        if (func_ptr == NULL) {
+            /* Symbol not (yet) loaded - e.g. libhsa-runtime64 not mapped */
+            continue;
+        }
+
+        if (mode == UCM_MMAP_HOOK_BISTRO) {
+            status = ucm_bistro_patch(func_ptr, func->patch.value,
+                                      func->patch.symbol, func->orig_func_ptr,
+                                      NULL);
+        } else if (mode == UCM_MMAP_HOOK_RELOC) {
+            status = ucm_reloc_modify(&func->patch);
+        } else {
+            break;
+        }
+
+        if (status != UCS_OK) {
+            ucm_diag("failed to install %s hook for '%s'",
+                     ucm_mmap_hook_modes[mode], func->patch.symbol);
+            return status;
+        }
+
+        ucm_debug("installed %s hook for '%s'", ucm_mmap_hook_modes[mode],
+                  func->patch.symbol);
+        ++count;
+    }
+
+    *installed_hooks_p |= UCS_BIT(mode);
+    ucm_info("rocm memory hooks mode %s: installed %d hooks",
+             ucm_mmap_hook_modes[mode], count);
+    return UCS_OK;
+}
+
 static ucs_status_t ucm_rocmmem_install(int events)
 {
-    static int ucm_rocmmem_installed = 0;
+    static int installed_hooks           = 0;
     static pthread_mutex_t install_mutex = PTHREAD_MUTEX_INITIALIZER;
-    ucm_reloc_patch_t *patch;
-    ucs_status_t status = UCS_OK;
+    ucs_status_t status                  = UCS_OK;
+    ucs_status_t bistro_status, reloc_status;
 
     if (!(events & (UCM_EVENT_MEM_TYPE_ALLOC | UCM_EVENT_MEM_TYPE_FREE))) {
         goto out;
     }
 
-    /* TODO: check mem reloc */
+    if (ucm_global_opts.rocm_hook_modes == 0) {
+        ucm_info("rocm memory hooks are disabled by configuration");
+        status = UCS_ERR_UNSUPPORTED;
+        goto out;
+    }
 
     pthread_mutex_lock(&install_mutex);
 
-    if (ucm_rocmmem_installed) {
-        goto out_unlock;
+    /* Install bistro first: it patches the HSA function body, so it catches
+     * callers regardless of how they resolved the symbol (GOT or dlsym). If
+     * bistro cannot patch (e.g. an unrelocatable prologue or W^X), fall back to
+     * reloc rather than aborting - reloc still provides GOT-based coverage. */
+    bistro_status = ucm_rocmmem_install_hooks(UCM_MMAP_HOOK_BISTRO,
+                                              &installed_hooks);
+    if (bistro_status != UCS_OK) {
+        ucm_debug("failed to install rocm bistro hooks, falling back to reloc");
     }
 
-    for (patch = patches; patch->symbol != NULL; ++patch) {
-        status = ucm_reloc_modify(patch);
-        if (status != UCS_OK) {
-            ucm_warn("failed to install relocation table entry for '%s'", patch->symbol);
-            goto out_unlock;
-        }
+    /* Then install reloc as well: it is harmless (the wrapper calls the bistro
+     * trampoline via ucm_orig_*, which bypasses the patch, so no double
+     * dispatch) and provides coverage where bistro is not installed. */
+    reloc_status = ucm_rocmmem_install_hooks(UCM_MMAP_HOOK_RELOC,
+                                             &installed_hooks);
+    if (reloc_status != UCS_OK) {
+        ucm_debug("failed to install rocm reloc hooks");
     }
 
-    ucm_info("rocm hooks are ready");
-    ucm_rocmmem_installed = 1;
+    /* Success as long as at least one hooking mode was installed. */
+    if (installed_hooks & (UCS_BIT(UCM_MMAP_HOOK_BISTRO) |
+                           UCS_BIT(UCM_MMAP_HOOK_RELOC))) {
+        status = UCS_OK;
+        ucm_info("rocm hooks are ready");
+    } else {
+        status = (bistro_status != UCS_OK) ? bistro_status : reloc_status;
+    }
 
-out_unlock:
     pthread_mutex_unlock(&install_mutex);
 out:
     return status;
diff --git a/src/ucm/rocm/rocmmem.h b/src/ucm/rocm/rocmmem.h
index 23bb3b54a7a..59bb3988110 100644
--- a/src/ucm/rocm/rocmmem.h
+++ b/src/ucm/rocm/rocmmem.h
@@ -13,7 +13,9 @@
 hsa_status_t ucm_override_hsa_amd_memory_pool_allocate(
     hsa_amd_memory_pool_t memory_pool, size_t size,
     uint32_t flags, void** ptr);
-hsa_status_t ucm_orig_hsa_amd_memory_pool_allocate(
+/* Pointer to the original implementation. Defined via the PTR replace macro so
+ * that bistro can redirect it to the relocated (trampoline) original. */
+extern hsa_status_t (*ucm_orig_hsa_amd_memory_pool_allocate)(
     hsa_amd_memory_pool_t memory_pool, size_t size,
     uint32_t flags, void** ptr);
 hsa_status_t ucm_hsa_amd_memory_pool_allocate(
@@ -22,7 +24,7 @@ hsa_status_t ucm_hsa_amd_memory_pool_allocate(
 
 /* hsa_amd_memory_pool_free */
 hsa_status_t ucm_override_hsa_amd_memory_pool_free(void* ptr);
-hsa_status_t ucm_orig_hsa_amd_memory_pool_free(void* ptr);
+extern hsa_status_t (*ucm_orig_hsa_amd_memory_pool_free)(void* ptr);
 hsa_status_t ucm_hsa_amd_memory_pool_free(void* ptr);
 
 #endif
diff --git a/src/ucm/util/sys.c b/src/ucm/util/sys.c
index ce335eea07c..df47489ae14 100644
--- a/src/ucm/util/sys.c
+++ b/src/ucm/util/sys.c
@@ -43,6 +43,11 @@ ucm_global_config_t ucm_global_opts = {
     .cuda_hook_modes            =
 #if UCM_BISTRO_HOOKS
                                   UCS_BIT(UCM_MMAP_HOOK_BISTRO) |
+#endif
+                                  UCS_BIT(UCM_MMAP_HOOK_RELOC),
+    .rocm_hook_modes            =
+#if UCM_BISTRO_HOOKS
+                                  UCS_BIT(UCM_MMAP_HOOK_BISTRO) |
 #endif
                                   UCS_BIT(UCM_MMAP_HOOK_RELOC),
     .enable_dynamic_mmap_thresh = 1,
diff --git a/src/ucs/config/ucm_opts.c b/src/ucs/config/ucm_opts.c
index c4a705c0a8f..8f25545c3f8 100644
--- a/src/ucs/config/ucm_opts.c
+++ b/src/ucs/config/ucm_opts.c
@@ -85,6 +85,25 @@ static ucs_config_field_t ucm_global_config_table[] = {
    "The configuration parameter replaced by UCX_MEM_CUDA_HOOK_MODE",
    UCS_CONFIG_DEPRECATED_FIELD_OFFSET, UCS_CONFIG_TYPE_DEPRECATED},
 
+  {"ROCM_HOOK_MODE",
+#if UCM_BISTRO_HOOKS
+   UCM_MMAP_HOOK_BISTRO_STR,
+#else
+   UCM_MMAP_HOOK_RELOC_STR,
+#endif
+   "ROCm memory hook modes. A combination of:\n"
+   " none   - Don't set ROCm hooks.\n"
+   " reloc  - Use ELF relocation table to set hooks. In this mode, if a caller\n"
+   "          resolves the HSA memory APIs via dlopen/dlsym rather than the GOT,\n"
+   "          its allocations may be missed and reported as host memory.\n"
+#if UCM_BISTRO_HOOKS
+   "\n bistro - Use binary instrumentation to set hooks. In this mode, calls\n"
+   "          into the HSA runtime are intercepted regardless of how the symbol\n"
+   "          was resolved, so device allocations are reported properly."
+#endif
+   ,ucs_offsetof(ucm_global_config_t, rocm_hook_modes),
+                 UCS_CONFIG_TYPE_BITMAP(ucm_mmap_hook_modes)},
+
   {"DYNAMIC_MMAP_THRESH", "yes",
    "Enable dynamic mmap threshold: for every released block, the\n"
    "mmap threshold is adjusted upward to the size of the size of\n"
diff --git a/test/gtest/ucm/malloc_hook.cc b/test/gtest/ucm/malloc_hook.cc
index 18519ec0844..788870390f2 100644
--- a/test/gtest/ucm/malloc_hook.cc
+++ b/test/gtest/ucm/malloc_hook.cc
@@ -1548,3 +1548,155 @@ UCS_MT_TEST_F(malloc_hook_dlopen, dlopen_mt_with_memtype, 2) {
 
     event.unset();
 }
+
+#if defined(__x86_64__)
+/*
+ * Unit tests for the x86-64 single-instruction relocator used by bistro to
+ * build the trampoline that jumps back to the original (unpatched) function.
+ * These exercise machine-code emission directly, so they need no GPU/HSA and
+ * run in CI regardless of which specific opcodes appear in a given libc/HSA
+ * function prologue.
+ */
+class bistro_relocate : public ucs::test {
+protected:
+    /* Relocate a single instruction from 'src' into 'dst'. On success, reports
+     * how many bytes were consumed from the source and emitted to the
+     * destination. */
+    static ucs_status_t relocate_one(const void *src, size_t src_len, void *dst,
+                                     size_t dst_len, size_t *src_used,
+                                     size_t *dst_used)
+    {
+        ucm_bistro_relocate_context_t ctx;
+        ucs_status_t status;
+
+        ctx.src_p   = src;
+        ctx.src_end = UCS_PTR_BYTE_OFFSET(src, src_len);
+        ctx.dst_p   = dst;
+        ctx.dst_end = UCS_PTR_BYTE_OFFSET(dst, dst_len);
+
+        status = ucm_bistro_relocate_one(&ctx);
+        if (status == UCS_OK) {
+            *src_used = UCS_PTR_BYTE_DIFF(src, ctx.src_p);
+            *dst_used = UCS_PTR_BYTE_DIFF(dst, ctx.dst_p);
+        }
+        return status;
+    }
+};
+
+/* endbr64 (CET landing pad) is position independent and must be copied through
+ * verbatim. */
+UCS_TEST_F(bistro_relocate, endbr64) {
+    const uint8_t src[] = {0xF3, 0x0F, 0x1E, 0xFA};
+    uint8_t dst[64];
+    size_t src_used, dst_used;
+
+    ASSERT_UCS_OK(relocate_one(src, sizeof(src), dst, sizeof(dst), &src_used,
+                               &dst_used));
+    EXPECT_EQ(sizeof(src), src_used);
+    EXPECT_EQ(sizeof(src), dst_used);
+    EXPECT_EQ(0, memcmp(dst, src, sizeof(src)));
+}
+
+/* "mov disp32(%rip), %rax" must be translated to an absolute-address load,
+ * since the relocated code may be out of 32-bit range of the target:
+ *   movabs $addr64, %rax   ; addr64 = next_ip + disp32
+ *   mov    (%rax), %rax
+ */
+UCS_TEST_F(bistro_relocate, mov_rip_relative) {
+    const int32_t disp32 = 0x11223344;
+    uint8_t src[7]       = {0x48, 0x8B, 0x05}; /* REX.W MOV Gv,Ev ; modrm=05 */
+    uint8_t dst[64];
+    size_t src_used, dst_used;
+    uint64_t addr;
+
+    memcpy(&src[3], &disp32, sizeof(disp32));
+
+    ASSERT_UCS_OK(relocate_one(src, sizeof(src), dst, sizeof(dst), &src_used,
+                               &dst_used));
+    EXPECT_EQ(sizeof(src), src_used);
+    EXPECT_EQ(13u, dst_used);
+
+    /* movabs $addr, %rax */
+    EXPECT_EQ(0x48, dst[0]);
+    EXPECT_EQ(0xB8, dst[1]); /* 0xB8 | %rax(0) */
+    memcpy(&addr, &dst[2], sizeof(addr));
+    EXPECT_EQ((uintptr_t)UCS_PTR_BYTE_OFFSET(src, sizeof(src)) + disp32, addr);
+
+    /* mov (%rax), %rax */
+    EXPECT_EQ(0x48, dst[10]);
+    EXPECT_EQ(0x8B, dst[11]);
+    EXPECT_EQ(0x00, dst[12]); /* mod=00, reg=%rax, r/m=%rax */
+}
+
+/* Same translation, but into a non-zero destination register (%rcx), to verify
+ * the register index is propagated into both the movabs and the load. */
+UCS_TEST_F(bistro_relocate, mov_rip_relative_reg) {
+    const int32_t disp32 = 0x100;
+    uint8_t src[7]       = {0x48, 0x8B, 0x0D}; /* modrm=0D -> %rcx */
+    uint8_t dst[64];
+    size_t src_used, dst_used;
+
+    memcpy(&src[3], &disp32, sizeof(disp32));
+
+    ASSERT_UCS_OK(relocate_one(src, sizeof(src), dst, sizeof(dst), &src_used,
+                               &dst_used));
+    EXPECT_EQ(13u, dst_used);
+    EXPECT_EQ(0xB9, dst[1]);  /* 0xB8 | %rcx(1) */
+    EXPECT_EQ(0x09, dst[12]); /* mod=00, reg=%rcx, r/m=%rcx */
+}
+
+/* %rsp (reg=100) and %rbp (reg=101) can't encode "mov (%reg), %reg" directly
+ * and are never used to hold a loaded pointer, so the relocator rejects them. */
+UCS_TEST_F(bistro_relocate, mov_rip_relative_unsupported_reg) {
+    const uint8_t rsp[7] = {0x48, 0x8B, 0x25, 0, 0, 0, 0}; /* dest %rsp */
+    const uint8_t rbp[7] = {0x48, 0x8B, 0x2D, 0, 0, 0, 0}; /* dest %rbp */
+    uint8_t dst[64];
+    size_t src_used, dst_used;
+
+    EXPECT_EQ(UCS_ERR_UNSUPPORTED,
+              relocate_one(rsp, sizeof(rsp), dst, sizeof(dst), &src_used,
+                           &dst_used));
+    EXPECT_EQ(UCS_ERR_UNSUPPORTED,
+              relocate_one(rbp, sizeof(rbp), dst, sizeof(dst), &src_used,
+                           &dst_used));
+}
+
+/* Indirect near jump "jmp *disp8(%reg)" heads ROCr HSA dispatch thunks. It is
+ * position independent, so it must be copied through verbatim. */
+UCS_TEST_F(bistro_relocate, jmp_indirect_mem) {
+    const uint8_t src[] = {0xFF, 0x60, 0x78}; /* jmp *0x78(%rax) */
+    uint8_t dst[64];
+    size_t src_used, dst_used;
+
+    ASSERT_UCS_OK(relocate_one(src, sizeof(src), dst, sizeof(dst), &src_used,
+                               &dst_used));
+    EXPECT_EQ(sizeof(src), src_used);
+    EXPECT_EQ(sizeof(src), dst_used);
+    EXPECT_EQ(0, memcmp(dst, src, sizeof(src)));
+}
+
+/* Register-direct "jmp *%reg" is likewise position independent. */
+UCS_TEST_F(bistro_relocate, jmp_indirect_reg) {
+    const uint8_t src[] = {0xFF, 0xE0}; /* jmp *%rax */
+    uint8_t dst[64];
+    size_t src_used, dst_used;
+
+    ASSERT_UCS_OK(relocate_one(src, sizeof(src), dst, sizeof(dst), &src_used,
+                               &dst_used));
+    EXPECT_EQ(sizeof(src), src_used);
+    EXPECT_EQ(sizeof(src), dst_used);
+    EXPECT_EQ(0, memcmp(dst, src, sizeof(src)));
+}
+
+/* The RIP-relative form "jmp *disp32(%rip)" is position dependent and must be
+ * rejected rather than copied to a different address. */
+UCS_TEST_F(bistro_relocate, jmp_indirect_rip) {
+    const uint8_t src[6] = {0xFF, 0x25, 0, 0, 0, 0}; /* jmp *0x0(%rip) */
+    uint8_t dst[64];
+    size_t src_used, dst_used;
+
+    EXPECT_EQ(UCS_ERR_UNSUPPORTED,
+              relocate_one(src, sizeof(src), dst, sizeof(dst), &src_used,
+                           &dst_used));
+}
+#endif /* __x86_64__ */
UCX_PR11887_PATCH_EOF
}

#
# Install UCX
#

if [[ -d "${UCX_PATH}" ]] && [[ "${REPLACE_UCX}" == "0" ]] ; then
   echo "There is a previous installation and the replace flag is false"
   echo "  use --replace to request replacing the current installation"
else
   UCX_BUILT_THIS_RUN=1
   if [[ -d "${UCX_PATH}" ]] && [[ "${REPLACE_UCX}" != "0" ]] ; then
      ${SUDO_UCX} rm -rf "${UCX_PATH}"
   fi
   if [[ "$USE_CACHE_BUILD" == "1" ]] && [[ -f ${CACHE_FILES}/ucx-${UCX_VERSION}${XPMEM_STRING}.tgz ]]; then
      echo ""
      echo "============================"
      echo " Installing Cached UCX"
      echo "============================"
      echo ""

      #install the cached version
      echo "cached file is ${CACHE_FILES}/ucx-${UCX_VERSION}${XPMEM_STRING}.tgz"
      ${SUDO_UCX} mkdir -p ${UCX_PATH}
      cd ${INSTALL_PATH}
      ${SUDO_UCX} tar -xzpf ${CACHE_FILES}/ucx-${UCX_VERSION}${XPMEM_STRING}.tgz
      if [ "${USER}" != "root" ]; then
         ${SUDO_UCX} find ${UCX_PATH} -type f -execdir chown root:root "{}" +
         ${SUDO_UCX} find ${UCX_PATH} -type d -execdir chown root:root "{}" +
      fi
      if [ "${USER}" != "sysadmin" ]; then
         ${SUDO} rm "${CACHE_FILES}"/ucx-${UCX_VERSION}${XPMEM_STRING}.tgz
      fi
   else

      echo ""
      echo "============================"
      echo " Building UCX"
      echo "============================"
      echo ""

      cd "${OPENMPI_DEPS_BUILD_DIR}"

      UCX_DOWNLOAD_URL=https://github.com/openucx/ucx/releases/download/v${UCX_VERSION}/ucx-${UCX_VERSION}.tar.gz
      count=0
      while [ "$count" -lt 3 ]; do
         wget -q --continue --tries=10 ${UCX_DOWNLOAD_URL} && break
         count=$((count+1))
      done
      if [ ! -f ucx-${UCX_VERSION}.tar.gz ]; then
         echo "Failed to download ucx-${UCX_VERSION}.tar.gz package from: "
         echo "    ${UCX_DOWNLOAD_URL} ... exiting"
         exit 1
      else
         MD5SUM_UCX=`md5sum ucx-${UCX_VERSION}.tar.gz | cut -f1 -d' ' `
         if [[ "${UCX_MD5CHECKSUM}" =~ "skip" ]]; then
            echo "MD5SUM is ${MD5SUM_UCX}, no check requested"
         elif [[ "${MD5SUM_UCX}" == "${UCX_MD5CHECKSUM}" ]]; then
            echo "MD5SUM is verified: actual ${MD5SUM_UCX}, expecting ${UCX_MD5CHECKSUM}"
         else
            echo "Error: Wrong MD5Sum for ucx-${UCX_VERSION}.tar.gz:"
            echo "MD5SUM is ${MD5SUM_UCX}, expecting ${UCX_MD5CHECKSUM}"
            exit 1
         fi
      fi
      tar xzf ucx-${UCX_VERSION}.tar.gz
      cd ucx-${UCX_VERSION}

      # ── PR openucx/ucx#11887: ROCm bistro memory-hook fix ──────────────
      # Applied to the freshly-extracted UCX source tree BEFORE configure.
      # Decision (APPLY_UCX_ROCM_PATCH) is made once in the mitigation block
      # near the EXIT trap. Idempotent + fail-loud, mirroring the sidecar-patch
      # pattern in tools/scripts/roofline_extractor_setup.sh: apply if it
      # applies; skip if it is already present (reverse-applies); ABORT if it
      # neither applies nor is present (UCX source drifted -> regenerate the
      # patch or pass --ucx-rocm-patch 0). git apply works on the plain tarball
      # tree (no git repo needed).
      #
      # The patch is INLINED in this script (write_ucx_rocm_patch, defined just
      # above the UCX install section) so a single self-contained openmpi_setup.sh
      # carries the fix -- users who copy only this one file still get it. A
      # sidecar comm/scripts/ucx_rocm_hook_mode.patch, if present next to the
      # script, takes precedence (lets you test a newer diff without editing the
      # inlined copy).
      if [[ "${APPLY_UCX_ROCM_PATCH}" == "1" ]]; then
         if ! command -v git >/dev/null 2>&1; then
            echo "ERROR: --ucx-rocm-patch enabled but 'git' is unavailable to apply PR openucx/ucx#11887" >&2
            exit 1
         fi
         _ucx_patch_is_temp=0
         UCX_ROCM_PATCH_FILE="$(dirname "${LEAF_SCRIPT_PATH}")/ucx_rocm_hook_mode.patch"
         if [ -f "${UCX_ROCM_PATCH_FILE}" ]; then
            echo "openmpi/ucx: using sidecar patch ${UCX_ROCM_PATCH_FILE}"
         else
            UCX_ROCM_PATCH_FILE="$(mktemp -t ucx_rocm_hook_mode.XXXXXX.patch)"
            _ucx_patch_is_temp=1
            write_ucx_rocm_patch > "${UCX_ROCM_PATCH_FILE}"
            echo "openmpi/ucx: using inlined PR openucx/ucx#11887 (materialized to ${UCX_ROCM_PATCH_FILE})"
         fi
         echo "openmpi/ucx: applying PR openucx/ucx#11887 to ucx-${UCX_VERSION}"
         if git apply --check -p1 "${UCX_ROCM_PATCH_FILE}" 2>/dev/null; then
            # --whitespace=nowarn: the upstream diff carries one trailing-space
            # line; apply it verbatim without the cosmetic warning in the log.
            git apply --whitespace=nowarn -p1 "${UCX_ROCM_PATCH_FILE}"
            echo "openmpi/ucx:   PR #11887 applied (ROCm hooks default to bistro; no runtime env needed)."
         elif git apply --reverse --check -p1 "${UCX_ROCM_PATCH_FILE}" 2>/dev/null; then
            echo "openmpi/ucx:   PR #11887 already present in ucx-${UCX_VERSION}; skipping."
         else
            echo "ERROR: PR openucx/ucx#11887 does not apply to ucx-${UCX_VERSION}." >&2
            echo "       The UCX source drifted at the patched hunks. Regenerate the inlined patch" >&2
            echo "       (or drop an updated ucx_rocm_hook_mode.patch next to this script), or pass" >&2
            echo "       --ucx-rocm-patch 0 to build without it." >&2
            [ "${_ucx_patch_is_temp}" = "1" ] && rm -f "${UCX_ROCM_PATCH_FILE}"
            exit 1
         fi
         [ "${_ucx_patch_is_temp}" = "1" ] && rm -f "${UCX_ROCM_PATCH_FILE}"
         unset UCX_ROCM_PATCH_FILE _ucx_patch_is_temp
      fi

      mkdir build && cd build

# --without-go: UCX's go.m4 defaults --with-go to "guess", which turns the GO
# bindings ON whenever a go >= 1.16 happens to be on PATH. The release tarball
# does not ship bindings/go/src, so the generated Makefile cds into a directory
# that does not exist and the build dies at "go.mod file not found" AFTER UCX
# itself has compiled. Nothing in an MPI stack needs the GO bindings.
#
# --with-verbs: documents the RoCE dependency at the configure line; it does not
# change the build. src/uct/ib/configure.m4 already defaults with_verbs=/usr and
# resolves bare --with-verbs to that same /usr, and a missing libibverbs-dev is
# only AC_MSG_WARN + with_ib=no, so configure exits 0 either way. The IB
# transports matter on the SMC MI300A nodes (five Broadcom bnxt_re ports,
# 400 GbE RoCE, the cluster's only high-performance MPI fabric) and their loss
# is invisible at build time, because the SH5 build hosts have no RDMA hardware
# to exercise them. Catching that needs a post-configure check on HAVE_IB in
# config.h, not this flag.
#
# Assertions and params-check are deliberately NOT re-enabled. They used to be
# appended after contrib/configure-release had already passed --disable-assertions
# --disable-params-check, and the later flags won, so every deployed module shipped
# a UCX built with ENABLE_ASSERT=1 (confirm on an install with `ucx_info -b`). That
# turns a recoverable protocol mismatch into a ucs_fatal_error abort and puts
# argument validation on the per-call fast path. Build a separate tree with
# --enable-assertions when debugging UCX itself.
if [ "${BUILD_XPMEM}" == "1" ]; then
      UCX_CONFIGURE_COMMAND="../contrib/configure-release \
         --prefix=${UCX_PATH} \
         --with-rocm=${ROCM_PATH} \
         --with-xpmem=${XPMEM_PATH} \
         --with-verbs \
         --without-cuda \
         --enable-mt \
         --enable-optimizations \
         --disable-logging \
         --disable-debug \
         --enable-examples \
         --without-go"
else
      UCX_CONFIGURE_COMMAND="../contrib/configure-release \
         --prefix=${UCX_PATH} \
         --with-rocm=${ROCM_PATH} \
         --with-verbs \
         --without-cuda \
         --enable-mt \
         --enable-optimizations \
         --disable-logging \
         --disable-debug \
         --enable-examples \
         --without-go"
fi

      echo ""
      echo "UCX_CONFIGURE_COMMAND: "
      echo "${UCX_CONFIGURE_COMMAND}" | sed 's/\s\+/ \\\n   /g'
      echo ""

      ${UCX_CONFIGURE_COMMAND}

      # Did the IB/RoCE transports actually survive configure? UCX treats a
      # missing libibverbs-dev as AC_MSG_WARN + with_ib=no and still exits 0
      # (src/uct/ib/configure.m4), so the loss is silent, and it cannot be
      # noticed on a build host that has no RDMA hardware to exercise -- which
      # is exactly the case when building on the SH5 nodes for the SMC MI300A
      # RoCE fabric. HAVE_IB is the AC_DEFINE that gates rc_verbs/ud_verbs.
      if [[ "${DRY_RUN}" == "0" ]] && [ -f config.h ] && \
         ! grep -q "^#define HAVE_IB 1" config.h; then
         echo ""
         echo "=================================================================="
         echo "[openmpi] WARNING: UCX configured WITHOUT IB/RoCE transports on"
         echo "                   $(hostname) (HAVE_IB absent from config.h)."
         echo "                   There will be no rc_verbs/ud_verbs, so MPI"
         echo "                   falls back to TCP between nodes."
         echo "                   Usual cause: libibverbs-dev is not installed."
         echo "=================================================================="
         echo ""
         if [ "${UCX_REQUIRE_VERBS}" == "1" ]; then
            echo "[openmpi] --ucx-require-verbs=1 set; treating this as fatal."
            exit 1
         fi
      fi

      # S7.A: scale parallel build to all allocated cores instead of a
      # hardcoded 16 on a 48-core compute node. Audited as S7.A in
      # slurm-7935-rocmplus-7.0.1.out.
      make -j $(nproc)
      if [[ "${DRY_RUN}" == "0" ]]; then
         if [ -n "${SUDO_UCX}" ]; then
            ${SUDO_UCX} -E env "PATH=$PATH" make install
         else
            make install
         fi
      fi

      cd "${OPENMPI_DEPS_BUILD_DIR}"
      # trap handles cleanup of ucx-${UCX_VERSION} and the tarball
   fi

   if [[ ! -d ${UCX_PATH}/lib ]] ; then
      echo "UCX (OpenMPI) installation failed -- missing installation directories"
      echo " UCX Installation path is ${UCX_PATH}"
      ls -l "${UCX_PATH}"
      exit 1
   fi
fi

#
# Install UCC
#

if [[ -d "${UCC_PATH}" ]] && [[ "${REPLACE_UCC}" == "0" ]] ; then
   echo "There is a previous installation and the replace flag is false"
   echo "  use --replace to request replacing the current installation"
else
   UCC_BUILT_THIS_RUN=1
   if [[ -d "${UCC_PATH}" ]] && [[ "${REPLACE_UCC}" != "0" ]] ; then
      ${SUDO_UCC} rm -rf "${UCC_PATH}"
   fi
   if [[ "$USE_CACHE_BUILD" == "1" ]] && [[ -f "${CACHE_FILES}"/ucc-${UCC_VERSION}-ucx-${UCX_VERSION}${XPMEM_STRING}.tgz ]]; then
      echo ""
      echo "============================"
      echo " Installing Cached UCC"
      echo "============================"
      echo ""

      #install the cached version
      echo "cached file is ${CACHE_FILES}/ucc-${UCC_VERSION}-ucx-${UCX_VERSION}${XPMEM_STRING}.tgz"
      ${SUDO_UCC} mkdir -p ${UCC_PATH}
      cd "${INSTALL_PATH}"
      ${SUDO_UCC} tar -xzpf "${CACHE_FILES}"/ucc-${UCC_VERSION}-ucx-${UCX_VERSION}${XPMEM_STRING}.tgz
      if [ "${USER}" != "root" ]; then
         ${SUDO_UCC} find ${UCC_PATH} -type f -execdir chown root:root "{}" +
         ${SUDO_UCC} find ${UCC_PATH} -type d -execdir chown root:root "{}" +
      fi
      if [ "${USER}" != "sysadmin" ]; then
         ${SUDO} rm "${CACHE_FILES}"/ucc-${UCC_VERSION}-ucx-${UCX_VERSION}${XPMEM_STRING}.tgz
      fi
   else

      echo ""
      echo "============================"
      echo " Building UCC"
      echo "============================"
      echo ""

      # cwd may be ${INSTALL_PATH} if UCX was cached and we did not
      # take the build branch above; reset to the shared build dir.
      cd "${OPENMPI_DEPS_BUILD_DIR}"

      count=0
      while [ "$count" -lt 3 ]; do
         wget -q --continue --tries=10 https://github.com/openucx/ucc/archive/refs/tags/v${UCC_VERSION}.tar.gz && break
         count=$((count+1))
      done
      if [ ! -f v${UCC_VERSION}.tar.gz ]; then
         echo "Failed to download ucc v${UCC_VERSION}.tar.gz package ... exiting"
         exit 1
      else
         MD5SUM_UCC=`md5sum v${UCC_VERSION}.tar.gz | cut -f1 -d' ' `
         if [[ "${UCC_MD5CHECKSUM}" =~ "skip" ]]; then
            echo "MD5SUM is ${MD5SUM_UCC}, no check requested"
         elif [[ "${MD5SUM_UCC}" == "${UCC_MD5CHECKSUM}" ]]; then
            echo "MD5SUM is verified: actual ${MD5SUM_UCC}, expecting ${UCC_MD5CHECKSUM}"
         else
            echo "Error: Wrong MD5Sum for v${UCC_VERSION}.tar.gz:"
            echo "MD5SUM is ${MD5SUM_UCC}, expecting ${UCC_MD5CHECKSUM}"
            exit 1
         fi
      fi
      tar xzf v${UCC_VERSION}.tar.gz
      cd ucc-${UCC_VERSION}

      ./autogen.sh

#      export AMDGPU_GFXMODEL_UCC=`echo ${AMDGPU_GFXMODEL} | sed -e 's/;/ --offload-arch=/g'`
#      AMDGPU_GFXMODEL_UCC="--offload-arch=${AMDGPU_GFXMODEL_UCC}"
#     AMDGPU_GFXMODEL_LIST=`echo ${AMDGPU_GFXMODEL} | sed -e 's/;/ --with-rocm-arch=--offload-arch=/g' -e 's/^/--with-rocm-arch=--offload-arch=/'`
#     echo "AMDGPU_GFXMODEL_LIST ${AMDGPU_GFXMODEL_LIST}"
      #AMDGPU_GFXMODEL_LIST=`echo ${AMDGPU_GFXMODEL} | sed -e 's/;/,/g' `

# giving the --with-rocm-arch option with all-arch-no-native removes the native architecture from the gfx list. Native does not always work.
#   remove --offload-arch=native from list (failing in Docker when compiling as root)
#	--with-rocm-arch=all-arch-no-native \
#   for a single gfx model, the following works
#	--with-rocm-arch=--offload-arch=${AMDGPU_GFXMODEL} \
#   for a multiple gfx models, the following should work
#	--with-rocm-arch="--offload-arch=gfx90a --offload-arch=gfx942" \

      if [[ "${ROCM_VERSION}" == 7* ]]; then
         sed -i -e '7,7a#include <stdbool.h>' src/components/ec/rocm/ec_rocm_executor_interruptible.c
      fi

      # ── UCC --with-rocm-arch selection ─────────────────────────────────
      # UCC's `all-arch-no-native` set (1.6.0 through 1.9.0) is hardcoded in
      # config/m4/rocm.m4 as
      #   gfx908 gfx90a gfx942 gfx950 gfx1030 gfx1100 gfx1101 gfx1102
      #   gfx1200 gfx1201
      # That list assumes a ROCm 7+ amdclang. ROCm 6.x amdclang accepts
      # every entry EXCEPT gfx950 (MI350-class part introduced in ROCm 7),
      # so when --with-rocm-arch=all-arch-no-native is paired with a
      # ROCm 6.x install, the libucc_ec_rocm.la link of
      # ec_rocm_executor_kernel.cu / ec_rocm_reduce.cu fails immediately
      # with
      #   clang: error: invalid target ID 'gfx950'; format is a processor
      #          name followed by an optional colon-delimited list of
      #          features ...
      #   make[4]: *** [Makefile:692: ec_rocm_executor_kernel.lo] Error 1
      # That cascades to make[3]/[2] and openmpi exits rc=2, taking
      # scorep + 10 MPI-dependent leaves down with it.
      # See audit notes for slurm 8436-8440 (2026-05-06): all five 6.3.x
      # builds tripped on this within ~30 min.
      #
      # On ROCm 6.x we substitute an explicit list with gfx950 dropped.
      # gfx1200/gfx1201 are kept because rocm-6.3.x amdclang DOES accept
      # them (verified 2026-05-06 by per-arch probe with
      # `echo 'int main(){}' | amdclang -x hip -c --offload-arch=<arch>`
      # against /shared/apps/ubuntu/opt/rocm-6.3.0 and rocm-6.3.4).
      # On ROCm 7+ and TheRock builds we keep the upstream
      # `all-arch-no-native` because their amdclang knows gfx950.
      #
      # IMPORTANT: when --with-rocm-arch's value is a *space-delimited
      # multi-token string* (the multi-gfx form documented in the
      # comment block above, e.g. "--offload-arch=gfx908 --offload-arch=gfx90a"),
      # the whole value MUST be passed as a single shell argument so
      # ucc's configure sees one --with-rocm-arch= argv entry. We
      # therefore drive ./configure via an array
      # (UCC_CONFIGURE_ARGS=(...); ./configure "${UCC_CONFIGURE_ARGS[@]}")
      # instead of the legacy unquoted-string form, which would
      # word-split on the spaces and pass orphan --offload-arch=...
      # tokens to configure.
      if [[ "${ROCM_VERSION}" == 7* || "${ROCM_VERSION}" == 1[0-9]* || "${ROCM_PATH}" == *therock* ]]; then
         UCC_ROCM_ARCH_ARG="--with-rocm-arch=all-arch-no-native"
      else
         UCC_ROCM_ARCH_ARG="--with-rocm-arch=--offload-arch=gfx908 --offload-arch=gfx90a --offload-arch=gfx942 --offload-arch=gfx1030 --offload-arch=gfx1100 --offload-arch=gfx1101 --offload-arch=gfx1102 --offload-arch=gfx1200 --offload-arch=gfx1201"
      fi
      echo "ucc: ROCM_VERSION=${ROCM_VERSION}  UCC_ROCM_ARCH_ARG=${UCC_ROCM_ARCH_ARG}"

      # ── Pin amdclang's GCC toolchain for UCC's DIRECT amdclang calls ────
      # UCC's ec/rocm HIP kernels (ec_rocm_executor_kernel.cu, ec_rocm_reduce.cu)
      # are compiled by invoking amdclang/amdclang++ DIRECTLY, bypassing hipcc,
      # so the rocm module's HIPCC_{COMPILE,LINK}_FLAGS_APPEND pin never reaches
      # them. On a node whose newest /usr/lib/gcc runtime dir lacks libstdc++
      # headers, clang auto-selects that dir and the kernel compile dies
      # ("cmath/cstdlib not found"). CCC_OVERRIDE_OPTIONS ('+' == append) pins
      # the same gcc-install-dir on every direct clang driver call. This used
      # to be set in the rocm modulefile, but clang UNCONDITIONALLY echoes
      # "### CCC_OVERRIDE_OPTIONS: ..." to stderr on every invocation, which
      # corrupted the compiler-output parsing of unrelated packages' configure
      # (broke PETSc's HIP probe). Scoping it to just the UCC build (unset after
      # `make install` below, before OpenMPI's own configure) keeps the fix
      # where it is needed. Derive the dir from the module's HIPCC pin so the
      # two always agree; fall back to the host g++'s libgcc dir.
      _ucc_gcc_dir="$(printf '%s' "${HIPCC_COMPILE_FLAGS_APPEND:-}" | sed -n 's/.*--gcc-install-dir=\([^[:space:]]*\).*/\1/p')"
      if [ -z "${_ucc_gcc_dir}" ] && command -v g++ >/dev/null 2>&1; then
         _ucc_lg="$(g++ -print-libgcc-file-name 2>/dev/null)"
         [ -n "${_ucc_lg}" ] && _ucc_gcc_dir="$(dirname "${_ucc_lg}")"
         unset _ucc_lg
      fi
      if [ -n "${_ucc_gcc_dir}" ] && [ -d "${_ucc_gcc_dir}" ]; then
         export CCC_OVERRIDE_OPTIONS="+--gcc-install-dir=${_ucc_gcc_dir}"
         echo "ucc: pinning direct amdclang calls to gcc-install-dir=${_ucc_gcc_dir} (CCC_OVERRIDE_OPTIONS)"
      else
         echo "ucc: no gcc-install-dir resolved; leaving CCC_OVERRIDE_OPTIONS unset (direct amdclang uses its default)"
      fi
      unset _ucc_gcc_dir

      # ── Put an in-tree amdclang on PATH for UCC's ec/rocm kernels ──────
      # UCC's configure finds its HIP compiler by a plain PATH search for
      # `amdclang`; finding none it substitutes the literal string "notfound",
      # which survives configure and only dies in the ec/rocm kernel compile as
      # "notfound: command not found" / Error 127, taking ucx+xpmem+openmpi down
      # with it via the EXIT trap. ROCm 7.2.x ships amdclang only under
      # llvm/bin, which the rocm modulefile does not add to PATH; 7.14.x/10.x
      # also provide bin/amdclang, which is why only 7.2.x breaks. The amdclang
      # module supplies that PATH entry -- but it also repoints CC/CXX/FC at
      # amdclang, and UCC's host code is built with gcc/g++, so restore the
      # compiler variables and keep only the PATH change. Prepending also stops
      # a stray node-local /usr/bin/amdclang (a different ROCm's compiler) from
      # winning, as happened silently for 7.2.0.
      _ucc_amdclang_loaded=0
      _ucc_saved_cc=""
      if ! command -v amdclang >/dev/null 2>&1; then
         for _v in CC CXX FC F77 F90 OMPI_CC OMPI_CXX OMPI_FC; do
            if [ -n "${!_v+set}" ]; then
               _ucc_saved_cc+="export ${_v}=$(printf '%q' "${!_v}"); "
            else
               _ucc_saved_cc+="unset ${_v}; "
            fi
         done
         unset _v
         if module load amdclang 2>/dev/null; then
            _ucc_amdclang_loaded=1
            eval "${_ucc_saved_cc}"
            echo "ucc: loaded amdclang module for PATH -> $(command -v amdclang)"
         else
            echo "ucc: WARNING amdclang is not on PATH and 'module load amdclang'"
            echo "ucc:          failed; configure will substitute \"notfound\" and"
            echo "ucc:          the ec/rocm kernel compile will fail with Error 127."
         fi
      else
         echo "ucc: amdclang already on PATH -> $(command -v amdclang)"
      fi

      UCC_CONFIGURE_ARGS=(
         --prefix="${UCC_PATH}"
         --with-rocm="${ROCM_PATH}"
         "${UCC_ROCM_ARCH_ARG}"
         --with-ucx="${UCX_PATH}"
      )

      echo ""
      echo "UCC_CONFIGURE_COMMAND:"
      printf '   %s\n' "./configure" "${UCC_CONFIGURE_ARGS[@]}"
      echo ""

      ./configure "${UCC_CONFIGURE_ARGS[@]}"

      # S7.A: scale parallel build to all allocated cores instead of a
      # hardcoded 16 on a 48-core compute node. Audited as S7.A in
      # slurm-7935-rocmplus-7.0.1.out.
      make -j $(nproc)

      if [[ "${DRY_RUN}" == "0" ]]; then
         if [ -n "${SUDO_UCC}" ]; then
            ${SUDO_UCC} -E env "PATH=$PATH" make install
         else
            make install
         fi
      fi

      # Drop the direct-amdclang pin so clang's "### CCC_OVERRIDE_OPTIONS"
      # stderr echo does not leak into (and confuse the output-parsing of)
      # the OpenMPI configure/build that runs after this UCC block.
      unset CCC_OVERRIDE_OPTIONS

      cd "${OPENMPI_DEPS_BUILD_DIR}"
      # trap handles cleanup of ucc-${UCC_VERSION} and the tarball
   fi

   if [[ ! -d "${UCC_PATH}"/lib ]] ; then
      echo "UCC (OpenMPI) installation failed -- missing installation directories"
      echo " UCC Installation path is ${UCC_PATH}"
      ls -l "${UCC_PATH}"
      exit 1
   fi
fi

#
# Install OpenMPI
#
# NOTE: the UCX_TLS=^cma workaround decision (APPLY_UCX_CMA_WORKAROUND) and the
# PR #11887 patch decision (APPLY_UCX_ROCM_PATCH) are both made once in the
# mitigation block up near the EXIT trap. Here we only CONSUME
# APPLY_UCX_CMA_WORKAROUND: the openmpi-mca-params.conf line below (via
# mca_base_env_list) and the `module show` note further down.

if [[ -d "${OPENMPI_PATH}" ]] && [[ "${REPLACE_OPENMPI}" == "0" ]] ; then
   echo "There is a previous installation and the replace flag is false"
   echo "  use --replace to request replacing the current installation"
else
   OPENMPI_BUILT_THIS_RUN=1
   if [[ -d "${OPENMPI_PATH}" ]] && [[ "${REPLACE_OPENMPI}" != "0" ]] ; then
      # A prior install here is not necessarily owned by whoever is reinstalling:
      # the sudo-mode resolution leaves SUDO_OPENMPI empty whenever the parent is
      # group-writable, so a tree laid down earlier by `admin` (or another
      # sysadmin) makes this rm fail partway. Under set -e that killed the whole
      # run before OpenMPI was even configured, and the EXIT trap then could not
      # finish the delete either, leaving a husk that still shadowed the
      # modulefile (rocmplus-7.14.1 / -10.1.0 / -10.2.0, 2026-12-30). Retry with
      # privilege, and if even that fails say whose files are in the way instead
      # of dying with a bare rc=1 and 2000 lines of "Permission denied".
      if ! ${SUDO_OPENMPI} rm -rf "${OPENMPI_PATH}" 2>/dev/null; then
         if ! _ompi_priv rm -rf "${OPENMPI_PATH}"; then
            echo "ERROR: cannot remove the previous install at ${OPENMPI_PATH}" >&2
            echo "       owner: $(stat -c '%U:%G' "${OPENMPI_PATH}" 2>/dev/null || echo unknown);" \
                 "running as: $(id -un). Remove it with an account that owns it," >&2
            echo "       then re-run. Leaving it in place would shadow the modulefile." >&2
            exit 1
         fi
      fi
   fi
   if [[ "$USE_CACHE_BUILD" == "1" ]] && [[ -f "${CACHE_FILES}"/openmpi-${OPENMPI_VERSION}-ucc-${UCC_VERSION}-ucx-${UCX_VERSION}${XPMEM_STRING}.tgz ]]; then
      echo ""
      echo "============================"
      echo " Installing Cached OpenMPI"
      echo "============================"
      echo ""

      #install the cached version
      echo "cached file is ${CACHE_FILES}/openmpi-${OPENMPI_VERSION}-ucc-${UCC_VERSION}-ucx-${UCX_VERSION}${XPMEM_STRING}.tgz"
      ${SUDO_OPENMPI} mkdir -p ${OPENMPI_PATH}
      cd "${INSTALL_PATH}"
      ${SUDO_OPENMPI} tar -xzpf "${CACHE_FILES}"/openmpi-${OPENMPI_VERSION}-ucc-${UCC_VERSION}-ucx-${UCX_VERSION}${XPMEM_STRING}.tgz
      if [ "${USER}" != "root" ]; then
         ${SUDO_OPENMPI} find ${OPENMPI_PATH} -type f -execdir chown root:root "{}" +
         ${SUDO_OPENMPI} find ${OPENMPI_PATH} -type d -execdir chown root:root "{}" +
      fi
      if [ "${USER}" != "sysadmin" ]; then
         ${SUDO} rm "${CACHE_FILES}"/openmpi-${OPENMPI_VERSION}-ucc-${UCC_VERSION}-ucx-${UCX_VERSION}${XPMEM_STRING}.tgz
      fi
   else

      echo ""
      echo "============================"
      echo " Building OpenMPI"
      echo "============================"
      echo ""

      # no cached version, so build it

      export OMPI_ALLOW_RUN_AS_ROOT=1
      export OMPI_ALLOW_RUN_AS_ROOT_CONFIRM=1



      # dad 3/25/3023 removed --enable-mpi-f90 --enable-mpi-c as they apparently are not options
      # dad 3/30/2023 remove --with-pmix

      # 2026-05-05: pin OpenMPI to its bundled openpmix + prrte (see
      # --with-pmix=internal --with-prrte=internal in OPENMPI_CONFIGURE_COMMAND
      # below). Without these flags, OpenMPI 5.0's 3rd-party/prrte configure
      # runs `pkg-config pmix` and silently picks up whatever PMIx happens
      # to live on the build node:
      #   slurm 8182 (rocm-7.1.0, sh5-pl1-s12-09): a stale post-provision
      #   `make install` of PMIx 4.2.7 to /usr/local/{include/pmix*,
      #   lib/pkgconfig/pmix.pc} (no actual libpmix.so) caused PRRTE to
      #   compile against PMIx 4.2.7 headers but link against Ubuntu's
      #   libpmix.so.2.5.2 fallback, producing dozens of undefined
      #   references (PMIx_Envar_create, PMIx_Pdata_*, PMIx_Info_list_*,
      #   pmix_show_help_norender, ...). Build aborted in 3rd-party/prrte
      #   with "ld returned 1 exit status", taking down the whole rocm-7.1.0
      #   chain (scorep, netcdf-c, ... all need openmpi).
      # The /usr/local stale install was cleaned up on -09 and -33, but the
      # node still has Ubuntu libpmix-dev 4.1.2 in /usr/lib/x86_64-linux-gnu/pmix2/
      # which pkg-config will prefer over openmpi's bundled openpmix unless
      # explicitly told otherwise. Pinning to internal makes the build
      # node-agnostic and PMIx-version-immune.

      # S7.B: build OpenMPI under /tmp (compute-node local disk) instead
      # of $HOME (NFS). Previously a bare `cd` (= cd $HOME) sent the
      # ~30MB tarball, the configure write storm, and the thousands of
      # .o intermediates through NFS. Only `make install` writes hit NFS
      # via the absolute --prefix=${OPENMPI_PATH}. EXIT trap guarantees
      # the temp build dir is cleaned up even on failure (set -e).
      # Audited as S7.B in slurm-7935-rocmplus-7.0.1.out; mirrors the
      # scorep S6.C pattern in tools/scripts/scorep_setup.sh.
      OPENMPI_BUILD_DIR=$(mktemp -d -t openmpi-build.XXXXXX)
      # Chain both cleanups: this `trap ... EXIT` would otherwise
      # replace the OPENMPI_DEPS_BUILD_DIR trap installed earlier in
      # the script, leaking the XPMEM/UCX/UCC scratch tree under /tmp.
      # ${SUDO-sudo} for sudo-tolerance (some build artefacts may be
      # root-owned if a `${SUDO_*} make install` ran into the temp
      # tree -- see the kokkos / hipfort fix in commit 9b27089).
      # NOTE: build-dir cleanup for both OPENMPI_BUILD_DIR and
      # OPENMPI_DEPS_BUILD_DIR is consolidated into _openmpi_on_exit
      # installed earlier (which also fail-cleans the per-component
      # installs + the modulefile).
      cd "${OPENMPI_BUILD_DIR}"

      OPENMPI_SHORT_VERSION=`echo ${OPENMPI_VERSION} | cut -f1-2 -d'.' `
      count=0
      while [ "$count" -lt 3 ]; do
         wget -q --continue --tries=10 https://download.open-mpi.org/release/open-mpi/v${OPENMPI_SHORT_VERSION}/openmpi-${OPENMPI_VERSION}.tar.bz2 && break
         count=$((count+1))
      done
      if [ ! -f openmpi-${OPENMPI_VERSION}.tar.bz2 ]; then
         echo "Failed to download openmpi-${OPENMPI_VERSION}.tar.bz2 package ... exiting"
         exit 1
      else
         MD5SUM_OPENMPI=`md5sum openmpi-${OPENMPI_VERSION}.tar.bz2 | cut -f1 -d' ' `
         if [[ "${OPENMPI_MD5CHECKSUM}" =~ "skip" ]]; then
            echo "MD5SUM is ${MD5SUM_OPENMPI}, no check requested"
         elif [[ "${MD5SUM_OPENMPI}" == "${OPENMPI_MD5CHECKSUM}" ]]; then
            echo "MD5SUM is verified: actual ${MD5SUM_OPENMPI}, expecting ${OPENMPI_MD5CHECKSUM}"
         else
            echo "Error: Wrong MD5Sum for openmpi-${OPENMPI_VERSION}.tar.bz2:"
            echo "MD5SUM is ${MD5SUM_OPENMPI}, expecting ${OPENMPI_MD5CHECKSUM}"
            exit 1
         fi
      fi
      tar -xjf openmpi-${OPENMPI_VERSION}.tar.bz2
      cd openmpi-${OPENMPI_VERSION}
      mkdir build && cd build

      # ── Fortran link probe ────────────────────────────────────────────
      # amdflang links -lquadmath, but on RHEL the ONLY libquadmath.so is the
      # linker script that libquadmath-devel puts under
      # /usr/lib/gcc/<triple>/<ver>/, which ld.lld does not search; /usr/lib64
      # carries just the versioned .so.0. The driver then fails at link and
      # OpenMPI's configure aborts with "Could not run a simple Fortran
      # program" -- after UCX and UCC have already built, so it is an expensive
      # way to find out.
      #
      # Probe instead of assuming: only pin --gcc-install-dir when a bare
      # compile actually fails AND the flag actually fixes it, so hosts that
      # are already fine (and non-clang Fortran drivers) are left alone. The
      # g++ -print-libgcc-file-name + crtbegin.o detection mirrors the one in
      # bare_system/run_rocm_therock_install.sh.
      OPENMPI_FC_EXTRA_FLAGS=""
      # Subset of the above that must ALSO be baked into the mpifort wrapper so
      # end users can compile Fortran. -no-pie is deliberately excluded: it is
      # only needed to mix with configure's non-PIC C objects, and a pure
      # Fortran mpifort link does not need it.
      OPENMPI_FC_WRAPPER_FLAGS=""
      if command -v "${FC_COMPILER}" >/dev/null 2>&1; then
         _fcp="$(mktemp -d -t ompi-fcprobe.XXXXXX)"
         printf 'program t\n  print *, 42\nend program\n' > "${_fcp}/t.f90"
         if ! ( cd "${_fcp}" && "${FC_COMPILER}" t.f90 -o t ) >/dev/null 2>&1; then
            _fcgcc=""
            for _cxx in g++ c++; do
               command -v "${_cxx}" >/dev/null 2>&1 || continue
               _d="$(dirname "$("${_cxx}" -print-libgcc-file-name 2>/dev/null)" 2>/dev/null)"
               { [ -n "${_d}" ] && [ -e "${_d}/crtbegin.o" ]; } || { _d=""; continue; }
               _fcgcc="${_d}"; break
            done
            if [ -n "${_fcgcc}" ] && \
               ( cd "${_fcp}" && "${FC_COMPILER}" "--gcc-install-dir=${_fcgcc}" t.f90 -o t ) >/dev/null 2>&1; then
               OPENMPI_FC_EXTRA_FLAGS="--gcc-install-dir=${_fcgcc}"
               OPENMPI_FC_WRAPPER_FLAGS="--gcc-install-dir=${_fcgcc}"
               echo "openmpi: ${FC_COMPILER} cannot link unaided on this host; pinning ${OPENMPI_FC_EXTRA_FLAGS}"
            else
               echo "WARNING: ${FC_COMPILER} cannot link a trivial Fortran program, and --gcc-install-dir" >&2
               echo "         did not fix it. OpenMPI's Fortran configure check will likely fail." >&2
            fi
            unset _cxx _d _fcgcc
         fi

         # Stage 2: OpenMPI's sizeof probes compile a C file with plain $CC
         # (no libtool, so no automatic PIC) and then LINK it with $FC. amdflang
         # passes -pie to the linker, but a gcc not built with
         # --enable-default-pie emits non-PIC objects, so ld.lld rejects the
         # R_X86_64_32 relocations and configure dies at "Could not determine
         # size of CHARACTER" -- again only after UCX and UCC have built.
         # -no-pie on the Fortran link makes the two agree. We do NOT instead
         # put -fPIC in CFLAGS: setting CFLAGS suppresses OpenMPI's own
         # "-O3 -DNDEBUG -finline-functions" selection for the whole C build.
         _fcp2="$(mktemp -d -t ompi-pieprobe.XXXXXX)"
         # The C side must reference STATIC DATA (a string literal) to be a
         # faithful probe: that is what emits the absolute R_X86_64_32
         # relocation ld.lld rejects in a PIE link. A C file with no static
         # data links clean even when non-PIC, and would silently under-report.
         # Shape mirrors OpenMPI's config/ompi_fortran_get_sizeof.m4.
         printf 'program t\n  external sub\n  CHARACTER :: x(2)\n  call sub(x(1),x(2))\nend program\n' > "${_fcp2}/t.f90"
         printf '#include <stdio.h>\nvoid sub_(char *a, char *b){ FILE *f = fopen("probeval", "w"); if (f) { fprintf(f, "%%d\\n", (int)(b-a)); fclose(f); } }\n' > "${_fcp2}/c.c"
         if ( cd "${_fcp2}" && "${C_COMPILER}" -c c.c -o c.o ) >/dev/null 2>&1; then
            if ! ( cd "${_fcp2}" && "${FC_COMPILER}" ${OPENMPI_FC_EXTRA_FLAGS} t.f90 c.o -o t ) >/dev/null 2>&1 \
               && ( cd "${_fcp2}" && "${FC_COMPILER}" ${OPENMPI_FC_EXTRA_FLAGS} -no-pie t.f90 c.o -o t ) >/dev/null 2>&1; then
               OPENMPI_FC_EXTRA_FLAGS="${OPENMPI_FC_EXTRA_FLAGS}${OPENMPI_FC_EXTRA_FLAGS:+ }-no-pie"
               echo "openmpi: ${C_COMPILER} objects are non-PIC and ${FC_COMPILER} links -pie; adding -no-pie"
            fi
         fi
         rm -rf "${_fcp2}"
         unset _fcp2

         rm -rf "${_fcp}"
         unset _fcp
      fi

      OPENMPI_CONFIGURE_COMMAND="../configure \
         --prefix=${OPENMPI_PATH} \
         --with-rocm=${ROCM_PATH} \
         --with-ucx=${UCX_PATH} \
         --with-ucc=${UCC_PATH} \
         --with-pmix=internal \
         --with-prrte=internal \
         --enable-mca-no-build=btl-uct \
         --enable-mpi \
	 --enable-mpi-fortran \
         --disable-debug \
       	 CC=${C_COMPILER} CXX=${CXX_COMPILER} FC=${FC_COMPILER}"

      if [ "${BUILD_XPMEM}" == "1" ]; then
         OPENMPI_CONFIGURE_COMMAND="${OPENMPI_CONFIGURE_COMMAND} --with-xpmem=${XPMEM_PATH}"
      fi

      # EXPORT rather than append "FCFLAGS=..." to OPENMPI_CONFIGURE_COMMAND:
      # that string is expanded unquoted, so a value containing a space (which
      # it does once -no-pie is added) would word-split and hand configure a
      # stray argument. autoconf reads FCFLAGS from the environment just the
      # same. FFLAGS is deliberately not set -- OpenMPI 5.x warns that it
      # ignores F77/FFLAGS and uses only FC/FCFLAGS.
      if [ -n "${OPENMPI_FC_EXTRA_FLAGS}" ]; then
         export FCFLAGS="${FCFLAGS:+${FCFLAGS} }${OPENMPI_FC_EXTRA_FLAGS}"
         echo "openmpi: FCFLAGS=${FCFLAGS}"
      fi

      # FCFLAGS only gets OpenMPI itself built. The mpifort WRAPPER records its
      # own flags in share/openmpi/mpifort-wrapper-data.txt at configure time,
      # so without this every user `mpifort hello.f90` still dies on
      # "unable to find library -lquadmath" even though the install succeeded.
      # No spaces in the value, but quote it anyway so configure sees one arg.
      if [ -n "${OPENMPI_FC_WRAPPER_FLAGS}" ]; then
         OPENMPI_CONFIGURE_COMMAND="${OPENMPI_CONFIGURE_COMMAND} --with-wrapper-fcflags=${OPENMPI_FC_WRAPPER_FLAGS}"
         echo "openmpi: baking into the mpifort wrapper: ${OPENMPI_FC_WRAPPER_FLAGS}"
      fi

      echo ""
      echo "OPENMPI_CONFIGURE_COMMAND: "
      echo "${OPENMPI_CONFIGURE_COMMAND}" | sed 's/\s\+/ \\\n   /g'
      echo ""

      ${OPENMPI_CONFIGURE_COMMAND}

      # S7.A: scale parallel build to all allocated cores instead of a
      # hardcoded 16 on a 48-core compute node. Audited as S7.A in
      # slurm-7935-rocmplus-7.0.1.out.
      make -j $(nproc)

      if [[ "${DRY_RUN}" == "0" ]]; then
         if [ -n "${SUDO_OPENMPI}" ]; then
            ${SUDO_OPENMPI} -E env "PATH=$PATH" make install
         else
            make install
         fi
         # S7.C: single gzip invocation across all man1 pages instead of
         # one sudo+gzip fork per file. With ~hundreds of man pages and
         # sudo's per-call overhead on NFS, the prior loop dominated the
         # tail of the install phase. Audited as S7.C in
         # slurm-7935-rocmplus-7.0.1.out.
         #
         # 2026-05-07 (Rocky/RHEL): some openmpi-5.0+bundled-hwloc
         # installs leave a circular symlink pair under share/man/man1/
         # (hwloc-ls.1 ↔ lstopo.1). A bare `gzip <glob>` follows both
         # ends of the loop, the kernel returns ELOOP, gzip exits 1, and
         # under set -eo pipefail this aborts the whole script -- the
         # EXIT-trap fail-cleanup then rm -rf's XPMEM/UCX/UCC/OPENMPI
         # plus the modulefile, leaving INSTALL_PATH (e.g.
         # /opt/rocmplus-7.2.3) existing but empty. Restrict to regular
         # files via `find -type f` so symlinks (cyclic or otherwise)
         # are silently skipped, and pass `-f` so a stale .gz from a
         # prior aborted install is overwritten rather than prompting.
         ${SUDO_OPENMPI} find "${OPENMPI_PATH}/share/man/man1" -maxdepth 1 \
            -type f -name '*.1' -exec gzip -f {} +
      fi
      # make ucx the default point-to-point
      echo "pml = ucx" | ${SUDO_OPENMPI} tee -a "${OPENMPI_PATH}"/etc/openmpi-mca-params.conf
      echo "osc = ucx" | ${SUDO_OPENMPI} tee -a "${OPENMPI_PATH}"/etc/openmpi-mca-params.conf
      echo "coll_ucc_enable = 1" | ${SUDO_OPENMPI} tee -a "${OPENMPI_PATH}"/etc/openmpi-mca-params.conf
      echo "coll_ucc_priority = 100" | ${SUDO_OPENMPI} tee -a "${OPENMPI_PATH}"/etc/openmpi-mca-params.conf
      # Both MI300A env workarounds land in mca_base_env_list, and OpenMPI honors
      # ONE value for it, so accumulate and emit a single ";"-delimited line
      # (";" is the default mca_base_env_list_delimiter) rather than two lines
      # where the second would silently discard the first.
      UCX_ENV_LIST=""
      # Two of the three workarounds are UCX_TLS exclusions, and UCX honors ONE
      # UCX_TLS value, so collect them into a single "^a,b" list rather than
      # emitting two entries where the second would win outright.
      UCX_TLS_EXCLUDE=""
      if [[ "${APPLY_UCX_CMA_WORKAROUND}" == "1" ]]; then
         # ROCm >= 10.1 / AFAR >= 24 on MI300A: keep GPU-aware MPI off UCX's CMA
         # transport (process_vm_readv EFAULT on APU coherent buffers); intra-node
         # transfers use xpmem instead.
         UCX_TLS_EXCLUDE="cma"
      fi
      if [[ "${APPLY_UCX_RC_VERBS_WORKAROUND}" == "1" ]]; then
         # bnxt_re MI300A nodes: drop the rc_verbs lanes whose presence makes UCX
         # hit "endpoint reconfiguration not supported yet" in 4-rank GPU-aware
         # runs. This gives up RoCE, so it is opt-in (see the decision block).
         UCX_TLS_EXCLUDE="${UCX_TLS_EXCLUDE:+${UCX_TLS_EXCLUDE},}rc_verbs"
      fi
      if [ -n "${UCX_TLS_EXCLUDE}" ]; then
         UCX_ENV_LIST="UCX_TLS=^${UCX_TLS_EXCLUDE}"
      fi
      if [[ "${APPLY_UCX_PROTO_WORKAROUND}" == "1" ]]; then
         # MI300A: UCX protocols v2 stalls the device-buffer rendezvous path
         # (~88 ms vs 0.075 ms per 8 KB exchange). Select protocols v1 instead.
         UCX_ENV_LIST="${UCX_ENV_LIST:+${UCX_ENV_LIST};}UCX_PROTO_ENABLE=n"
      fi
      if [ -n "${UCX_ENV_LIST}" ]; then
         echo "openmpi: ROCm ${ROCM_VERSION} on MI300A -- baking mca_base_env_list = ${UCX_ENV_LIST} into openmpi-mca-params.conf"
         echo "mca_base_env_list = ${UCX_ENV_LIST}" | ${SUDO_OPENMPI} tee -a "${OPENMPI_PATH}"/etc/openmpi-mca-params.conf
      fi
      cd ../..
      rm -rf openmpi-${OPENMPI_VERSION} openmpi-${OPENMPI_VERSION}.tar.bz2
   fi

   # Scope the amdclang module to the whole MPI stack, not just UCC: OpenMPI
   # configures with a bare FC=amdflang, and ROCm 7.2.x ships amdflang only under
   # llvm/bin (7.14.x/10.x also provide bin/amdflang). Unloading after UCC stripped
   # that PATH entry before OpenMPI configured, which then failed with "Could not
   # run a simple Fortran program". Restore the compiler variables on the way out.
   if [ "${_ucc_amdclang_loaded}" = "1" ]; then
      module unload amdclang 2>/dev/null || true
      eval "${_ucc_saved_cc}"
   fi
   unset _ucc_amdclang_loaded _ucc_saved_cc

   if [[ ! -d ${OPENMPI_PATH}/lib ]] ; then
      echo "OpenMPI installation failed -- missing installation directories"
      echo " OpenMPI Installation path is ${OPENMPI_PATH}"
      ls -l "${OPENMPI_PATH}"
      exit 1
   fi
fi

#sudo update-alternatives \
#   --install /usr/bin/mpirun    mpirun  ${OPENMPI_PATH}/bin/mpirun 80 \
#   --slave   /usr/bin/mpiexec   mpiexec ${OPENMPI_PATH}/bin/mpiexec \
#   --slave   /usr/share/man/man1/mpirun.1.gz   mpirun.1.gz ${OPENMPI_PATH}/share/man/man1/mpirun.1.gz
#
#sudo update-alternatives \
#   --install /usr/bin/mpi       mpi     ${OPENMPI_PATH}/bin/mpicc  80 \
#   --slave   /usr/bin/mpicc     mpicc   ${OPENMPI_PATH}/bin/mpicc     \
#   --slave   /usr/bin/mpic++    mpic++  ${OPENMPI_PATH}/bin/mpic++    \
#   --slave   /usr/bin/mpiCC     mpiCC   ${OPENMPI_PATH}/bin/mpiCC     \
#   --slave   /usr/bin/mpicxx    mpicxx  ${OPENMPI_PATH}/bin/mpicxx    \
#   --slave   /usr/bin/mpif77    mpif77  ${OPENMPI_PATH}/bin/mpif77    \
#   --slave   /usr/bin/mpif90    mpif90  ${OPENMPI_PATH}/bin/mpif90    \
#   --slave   /usr/bin/mpifort   mpifort ${OPENMPI_PATH}/bin/mpifort   \
#   --slave   /usr/share/man/man1/mpic++.1.gz   mpic++.1.gz ${OPENMPI_PATH}/share/man/man1/mpic++.1.gz    \
#   --slave   /usr/share/man/man1/mpicc.1.gz    mpicc.1.gz ${OPENMPI_PATH}/share/man/man1/mpicc.1.gz      \
#   --slave   /usr/share/man/man1/mpicxx.1.gz   mpicxx.1.gz ${OPENMPI_PATH}/share/man/man1/mpicxx.1.gz    \
#   --slave   /usr/share/man/man1/mpif77.1.gz   mpif77.1.gz ${OPENMPI_PATH}/share/man/man1/mpif77.1.gz    \
#   --slave   /usr/share/man/man1/mpif90.1.gz   mpif90.1.gz ${OPENMPI_PATH}/share/man/man1/mpif90.1.gz    \
#   --slave   /usr/share/man/man1/mpifort.1.gz  mpifort.1.gz ${OPENMPI_PATH}/share/man/man1/mpifort.1.gz

# In either case of Cache or Build from source, create a module file for OpenMPI

if [[ "${DRY_RUN}" == "0" ]]; then

   # Modulefile-write sudo: canonical PKG_SUDO pattern (job 8063 audit;
   # see netcdf_setup.sh for the lying-probe failure mode this replaces).
   # ...but where sudo is unavailable, wrapping these in it can only fail; the
   # module tree is user-writable on such a site by construction.
   if [ "${CAN_SUDO}" != "1" ]; then
      PKG_SUDO_MOD=""
   else
      PKG_SUDO_MOD=$([ "${EUID:-$(id -u)}" -eq 0 ] && echo "" || echo "sudo")
   fi
   ${PKG_SUDO_MOD} mkdir -p ${MODULE_PATH}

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

   # ── UCC 1.6.0 tl_rccl compatibility probe ──────────────────────────
   # UCC 1.6.0's rccl transport (tl_rccl) calls ncclCommInitRank during
   # MPI_Init, which eagerly runs ncclInitKernelsForDevice ->
   # hipFuncGetAttributes BEFORE any user device-bind has settled. Two
   # RCCL populations don't satisfy that specific pre-Init call sequence,
   # so UCC's tl_rccl wedges (HANG) or trips (SEGV) inside MPI_Init and
   # takes down every OpenMPI-based leaf. In BOTH cases RCCL itself is
   # complete and works normally when driven directly (PyTorch, rccl-tests,
   # etc.); only UCC's eager pre-Init handshake is affected. So we disable
   # ONLY UCC's rccl transport (UCC_TLS=^rccl) in the generated modulefile;
   # UCC's UCP transport (ROCm/GPU-buffer aware) and the rest of UCC's
   # collectives stay active and correctness is preserved.
   #
   # Detection is property-based (packaging + RCCL version), NOT keyed on
   # the ROCM_VERSION token or a *therock* path substring, because:
   #   * the same ROCm token can ship either layout -- e.g. the packaged
   #     rocm-7.14.0 base uses out-of-line kpack device code while the
   #     rocm-7.14.0a* nightly ships a normal in-line librccl.so (and is
   #     correctly left untouched here); and
   #   * the *therock* substring never matched the rocm-afar-* install
   #     dirs, so 7.12.0/afar were silently unguarded before.
   #
   # Signals, checked in order (first match wins, so the reason is accurate):
   #   (a) OUT-OF-LINE device code (ROCm 7.14+ "kpack" packaging): the
   #       librccl.so is a thin loader whose .hip_fatbin is NOBITS and whose
   #       real kernels live in ${ROCM_PATH}/.kpack/rccl_lib_*.kpack, resolved
   #       lazily via rocm-core.
   #   (b) The RCCL 2.28.x preview series (TheRock 23.1/23.2, AFAR 23.x, and
   #       their SDK-numeric 7.12.0/7.13.0 aliases): a version-specific
   #       tl_rccl MPI_Init regression (SEGV first confirmed on TheRock 23.2.0).
   #   (c) A size backstop (<50 MB) catches a genuine stub .so on hosts where
   #       readelf is missing and neither (a) nor (b) identified it.
   UCC_DISABLE_RCCL_TL=0
   _ucc_rccl_reason=""
   _rccl_so="${ROCM_PATH:-}/lib/librccl.so"
   if [ -n "${ROCM_PATH:-}" ]; then
      # (a) out-of-line / kpack device code (definitive: ROCm 7.14+ layout)
      if [ -e "${_rccl_so}" ] && command -v readelf >/dev/null 2>&1 \
         && readelf -S "${_rccl_so}" 2>/dev/null | grep -E '\.hip_fatbin' | grep -q 'NOBITS'; then
         UCC_DISABLE_RCCL_TL=1
         _ucc_rccl_reason="RCCL device code is loaded at runtime (empty in-.so .hip_fatbin; kpack packaging)"
      fi
      if [ "${UCC_DISABLE_RCCL_TL}" = "0" ] && ls "${ROCM_PATH}"/.kpack/rccl_lib_*.kpack >/dev/null 2>&1; then
         UCC_DISABLE_RCCL_TL=1
         _ucc_rccl_reason="RCCL device code is packaged out-of-line (${ROCM_PATH}/.kpack/rccl_lib_*.kpack)"
      fi
      # (b) RCCL 2.28.x preview series (TheRock 23.1/23.2, AFAR 23.x, 7.12/7.13).
      # Checked before the size backstop so small-but-complete preview builds
      # (e.g. single-arch 7.12.0) are attributed to the version, not mislabelled.
      if [ "${UCC_DISABLE_RCCL_TL}" = "0" ]; then
         _rccl_ver=$(grep -o 'PACKAGE_VERSION "[0-9.]*' \
                     "${ROCM_PATH}/lib/cmake/rccl/rccl-config-version.cmake" 2>/dev/null \
                     | grep -o '[0-9.]*$')
         case "${_rccl_ver}" in
            2.28.*) UCC_DISABLE_RCCL_TL=1
                    _ucc_rccl_reason="RCCL ${_rccl_ver} (preview series) predates the UCC 1.6.0 tl_rccl MPI_Init fix" ;;
         esac
         unset _rccl_ver
      fi
      # (c) size backstop: a genuine stub .so that carries neither a NOBITS
      # marker readable by readelf nor a .kpack glob and isn't 2.28.x.
      if [ "${UCC_DISABLE_RCCL_TL}" = "0" ] && [ -e "${_rccl_so}" ]; then
         _rccl_sz=$(stat -Lc %s "${_rccl_so}" 2>/dev/null || echo 0)
         if [ "${_rccl_sz}" -lt 52428800 ]; then
            UCC_DISABLE_RCCL_TL=1
            _ucc_rccl_reason="librccl.so is only ${_rccl_sz} B (<50 MB) -- too small to embed device code"
         fi
         unset _rccl_sz
      fi
   fi
   unset _rccl_so
   if [ "${UCC_DISABLE_RCCL_TL}" = "1" ]; then
      echo "openmpi: ${_ucc_rccl_reason}; UCC 1.6.0's rccl transport can't complete its" \
           "MPI_Init handshake against it, so baking setenv UCC_TLS=^rccl into the modulefile." \
           "UCC falls back to its ROCm-aware UCP transport; RCCL itself is complete and works" \
           "normally when used directly (PyTorch, rccl-tests, etc.)."
   fi

   # Note surfaced by `module show openmpi` (a whatis line) so users can see --
   # and know how to override -- whatever was baked into mca_base_env_list in
   # openmpi-mca-params.conf above. Empty (blank line) when no workaround applied.
   UCX_WORKAROUND_NOTE=""
   if [[ "${APPLY_UCX_CMA_WORKAROUND}" == "1" ]]; then
      UCX_WORKAROUND_NOTE="Note: this build sets UCX_TLS=^cma via mca_base_env_list in etc/openmpi-mca-params.conf (ROCm>=10.1 or AFAR>=24 on MI300A) to keep intra-node GPU-aware MPI off the UCX CMA transport, which EFAULTs on MI300A coherent buffers. Override by setting UCX_TLS in your environment."
   fi
   if [[ "${APPLY_UCX_PROTO_WORKAROUND}" == "1" ]]; then
      UCX_WORKAROUND_NOTE="${UCX_WORKAROUND_NOTE:+${UCX_WORKAROUND_NOTE} }Note: this build sets UCX_PROTO_ENABLE=n via mca_base_env_list in etc/openmpi-mca-params.conf (MI300A) to select UCX protocols v1, because the protocols v2 rendezvous path stalls device-buffer transfers on this APU (~88 ms vs 0.075 ms per 8 KB exchange). Override by setting UCX_PROTO_ENABLE=y in your environment."
   fi
   if [[ "${APPLY_UCX_RC_VERBS_WORKAROUND}" == "1" ]]; then
      UCX_WORKAROUND_NOTE="${UCX_WORKAROUND_NOTE:+${UCX_WORKAROUND_NOTE} }Note: this build excludes rc_verbs via UCX_TLS in etc/openmpi-mca-params.conf, because the bnxt_re RoCE lanes make 4-rank GPU-aware runs abort in UCX wireup with 'endpoint reconfiguration not supported yet'. RoCE is therefore NOT used, which slows multi-node jobs. Override by setting UCX_TLS in your environment."
   fi
   UCX_CMA_NOTE_LINE=""
   UCX_CMA_NOTE_TCL=""
   if [ -n "${UCX_WORKAROUND_NOTE}" ]; then
      UCX_CMA_NOTE_LINE="whatis(\"${UCX_WORKAROUND_NOTE}\")"
      UCX_CMA_NOTE_TCL="module-whatis \"${UCX_WORKAROUND_NOTE}\""
   fi

   # ── MPI_{C,CXX,F}FLAGS / MPI_{LD,FLD}FLAGS for compiler-agnostic builds ─
   # Training Makefiles that compile MPI sources with a non-MPI compiler
   # (e.g. Libraries/Sort builds multinode_zip_sort.hip with hipcc) need
   # the MPI include/link flags passed explicitly. OpenMPI exposes them via
   # `mpi{cc,cxx,fort} --showme:compile|link`, but MPICH / Cray-MPICH do NOT
   # support `--showme` (they use `-compile-info` / `-link-info` with
   # different output), so a Makefile that hardcodes `--showme` is not
   # portable across MPI implementations. To decouple those Makefiles from
   # any one MPI's wrapper interface, we export the flags from the modulefile;
   # a Makefile then consumes the language-appropriate variable (MPI_CFLAGS
   # for C, MPI_CXXFLAGS for C++, MPI_FFLAGS for Fortran) plus the matching
   # link flags (MPI_LDFLAGS for C/C++, MPI_FLDFLAGS for Fortran -- the latter
   # pulls in the extra Fortran interface libs -lmpi_usempif08 /
   # -lmpi_usempi_ignore_tkr / -lmpi_mpifh), and works against any MPI whose
   # module exports the same variables. Fortran's compile flags also add the
   # module (.mod) dir under lib.
   #
   # The values are emitted directly as base-relative Lua expressions in the
   # modulefile heredocs below (built from `local base = "${OPENMPI_PATH}"`
   # via pathJoin), so there is no shell-side --showme step here: the flags
   # follow OpenMPI's fixed install layout and stay correct regardless of
   # where OPENMPI_PATH lands or whether the wrappers can be run (--dry-run,
   # cross-compile). Admins adding these to an already-deployed modulefile can
   # paste the identical `pathJoin(base, ...)` lines unchanged.

# The - option suppresses tabs (<<-EOF strips LEADING TABS only, so every
# body line below must be tab-indented).

   # The three historical modulefile variants differed by exactly ONE extra
   # setenv, so hoist that line -- same precedent as UCX_CMA_NOTE_LINE above
   # -- and emit one modulefile per flavor instead of three near-identical
   # copies per flavor.
   #   ROCm 7.1.0          : legacy IPC mode, a bcast-bug workaround.
   #   UCC_DISABLE_RCCL_TL : UCC's rccl transport cannot complete its
   #                         MPI_Init handshake against the RCCL populations
   #                         the probe above flags. RCCL itself is fine when
   #                         called directly, and UCC's UCP transport plus
   #                         the rest of its collectives stay active.
   OMPI_EXTRA_SETENV_LUA=""
   OMPI_EXTRA_SETENV_TCL=""
   if [[ "${ROCM_VERSION}" == "7.1.0" ]]; then
      OMPI_EXTRA_SETENV_LUA='setenv("HSA_ENABLE_IPC_MODE_LEGACY","1")'
      OMPI_EXTRA_SETENV_TCL='setenv HSA_ENABLE_IPC_MODE_LEGACY 1'
   elif [[ "${UCC_DISABLE_RCCL_TL}" == "1" ]]; then
      OMPI_EXTRA_SETENV_LUA='setenv("UCC_TLS","^rccl")'
      OMPI_EXTRA_SETENV_TCL='setenv UCC_TLS ^rccl'
   fi

   if [[ "${TCL_MODULE}" == "1" ]]; then

     cat <<-EOF | ${PKG_SUDO_MOD} tee ${OPENMPI_MODULEFILE}
	#%Module
	module-whatis "GPU-aware openmpi ${OPENMPI_VERSION} (ucc ${UCC_VERSION}, ucx ${UCX_VERSION}${XPMEM_STRING})"
	module-whatis "An open source Message Passing Interface implementation, GPU-aware"
	module-whatis "Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})"
	module-whatis "URL: https://github.com/open-mpi/ompi.git"
	
	# Environment Modules has no family(); conflict on the module name gives the
	# same one-MPI-at-a-time rule and also blocks a site-provided openmpi/<ver>.
	conflict openmpi
	prereq ${ROCM_MODULE_NAME}
	
	set base ${OPENMPI_PATH}
	
	prepend-path LD_LIBRARY_PATH    \$base/lib
	prepend-path C_INCLUDE_PATH     \$base/include
	prepend-path CPLUS_INCLUDE_PATH \$base/include
	prepend-path PATH               \$base/bin
	setenv MPI_PATH      \$base
	setenv MPICC         \$base/bin/mpicc
	setenv MPICXX        \$base/bin/mpicxx
	setenv MPIFORT       \$base/bin/mpifort
	setenv MPI_CFLAGS    "-I\$base/include"
	setenv MPI_CXXFLAGS  "-I\$base/include"
	setenv MPI_FFLAGS    "-I\$base/include -I\$base/lib"
	setenv MPI_LDFLAGS   "-L\$base/lib -Wl,-rpath -Wl,\$base/lib -Wl,--enable-new-dtags -lmpi"
	setenv MPI_FLDFLAGS  "-I\$base/include -I\$base/lib -L\$base/lib -Wl,-rpath -Wl,\$base/lib -Wl,--enable-new-dtags -lmpi_usempif08 -lmpi_usempi_ignore_tkr -lmpi_mpifh -lmpi"
	${OMPI_EXTRA_SETENV_TCL}
	${UCX_CMA_NOTE_TCL}
EOF

   else

     cat <<-EOF | ${PKG_SUDO_MOD} tee ${OPENMPI_MODULEFILE}
	whatis("Name: GPU-aware openmpi")
	whatis("Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})")
	whatis("Version: openmpi-${OPENMPI_VERSION}-ucc${UCC_VERSION}-ucx${UCX_VERSION}${XPMEM_STRING}")
	whatis("Description: An open source Message Passing Interface implementation")
	whatis(" This is a GPU-Aware version of OpenMPI")
	whatis("URL: https://github.com/open-mpi/ompi.git")
	
	local base = "${OPENMPI_PATH}"
	
	prepend_path("LD_LIBRARY_PATH", pathJoin(base, "lib"))
	prepend_path("C_INCLUDE_PATH", pathJoin(base, "include"))
	prepend_path("CPLUS_INCLUDE_PATH", pathJoin(base, "include"))
	prepend_path("PATH", pathJoin(base, "bin"))
	setenv("MPI_PATH","${OPENMPI_PATH}")
	setenv("MPICC","${OPENMPI_PATH}/bin/mpicc")
	setenv("MPICXX","${OPENMPI_PATH}/bin/mpicxx")
	setenv("MPIFORT","${OPENMPI_PATH}/bin/mpifort")
	setenv("MPI_CFLAGS", "-I" .. pathJoin(base, "include"))
	setenv("MPI_CXXFLAGS", "-I" .. pathJoin(base, "include"))
	setenv("MPI_FFLAGS", "-I" .. pathJoin(base, "include") .. " -I" .. pathJoin(base, "lib"))
	setenv("MPI_LDFLAGS", "-L" .. pathJoin(base, "lib") .. " -Wl,-rpath -Wl," .. pathJoin(base, "lib") .. " -Wl,--enable-new-dtags -lmpi")
	setenv("MPI_FLDFLAGS", "-I" .. pathJoin(base, "include") .. " -I" .. pathJoin(base, "lib") .. " -L" .. pathJoin(base, "lib") .. " -Wl,-rpath -Wl," .. pathJoin(base, "lib") .. " -Wl,--enable-new-dtags -lmpi_usempif08 -lmpi_usempi_ignore_tkr -lmpi_mpifh -lmpi")
	${OMPI_EXTRA_SETENV_LUA}
	${UCX_CMA_NOTE_LINE}
	prereq("${ROCM_MODULE_NAME}")
	family("MPI")
EOF

   fi

fi

# Drop the rocm module from the running shell so the next leaf script
# starts from the same baseline (preflight will reload it). Moved here
# from BEFORE the modulefile-write block (was at line 1162 prior to
# 2026-05-06): the rocm modulefile setenv()s ROCM_PATH, and the
# UCC_DISABLE_RCCL_TL probe + the if/elif/else above read files UNDER
# ${ROCM_PATH} (lib/librccl.so, .kpack/rccl_lib_*.kpack, and
# lib/cmake/rccl/rccl-config-version.cmake) to decide whether to bake
# `setenv("UCC_TLS","^rccl")` into the generated openmpi modulefile.
# Unloading rocm BEFORE that point makes ROCM_PATH empty, the probe finds
# nothing, the elif falls through to else, and the modulefile is emitted
# WITHOUT the UCC_TLS workaround (regression seen as 8393, 2026-05-05).
module unload "${ROCM_MODULE_NAME}"

#git clone https://github.com/amd/HPCTrainingExamples
#cd HPCTrainingExamples/MPI-examples
#export OMPI_CXX=hipcc
#
#mpicxx -o ./pt2pt ./pt2pt.cpp
#mpirun -n 2 ./pt2pt
