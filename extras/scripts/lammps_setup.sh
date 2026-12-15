#!/bin/bash

# Capture this script's absolute path BEFORE any cd, so the inline
# git-provenance block lower down can resolve the script in the repo
# even after the build has cd'd into a temp dir. (BASH_SOURCE[0] is
# whatever path was used to invoke the script -- often relative when
# called from main_setup.sh -- so we absolutize it once, here.)
LEAF_SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P)/$(basename "${BASH_SOURCE[0]}")"

# Fail fast on errors and surface failures inside pipes. Not using -u
# (nounset) because some conditional code paths rely on unset variables.
set -eo pipefail

# ── Preflight: declare and load required modules ──────────────────────
# Inlined (formerly bare_system/lib/preflight.sh) so this script is
# self-contained and can be copied/run standalone. preflight_modules
# loads each module in order; on the first failure it prints the module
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
      echo "ERROR: 'module' command not available; needed:$(printf ' %s' "$@")" >&2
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
MODULE_PATH=/etc/lmod/modules/ROCmPlus/lammps
BUILD_LAMMPS=0
ROCM_VERSION=6.2.0
LAMMPS_VERSION="stable_30Sep2026_update1"
LAMMPS_GIT_REPO="https://github.com/lammps/lammps.git"
INSTALL_PATH=/opt/rocmplus-${ROCM_VERSION}/lammps-v${LAMMPS_VERSION}
INSTALL_PATH_INPUT=""
ROCMPLUS_PATH_INPUT=""
MPI_MODULE="openmpi"

# Kokkos device architecture. The _APU suffix is what distinguishes an
# MI300A build from MI300X: it switches Kokkos to unified host/device
# allocations, which in turn wants HSA_XNACK=1 at run time (the
# modulefile sets it). Other devices: MI300X=AMD_GFX942,
# MI350X/MI355X=AMD_GFX950, MI250/MI210=VEGA90A.
KOKKOS_ARCH=""

# Which LAMMPS packages to build, via cmake/presets/<name>.cmake.
# "basic" = GRAPHICS KSPACE MANYBODY MOLECULE RIGID, enough for most
# inputs. "most" is a fuller build at a much longer compile time.
PACKAGES=basic

# --source-path / --build-path keep the checkout and the CMake binary
# dir OUT of /tmp so a build can RESUME after being cut short. That is
# required wherever the batch system caps walltime below the build time
# (an 0.5 h cap, say): the next run re-enters an existing CMake binary
# dir and `cmake --build` picks up where it stopped. Left empty, both
# default to a per-job mktemp dir, which is the right behaviour for a
# container image build and is what the rest of the repo does.
SOURCE_PATH_INPUT=""
BUILD_PATH_INPUT=""

# hipcc's clang needs a GCC installation for its C++ headers, and
# LAMMPS forces C++20 whenever PKG_KOKKOS is on (cmake/CMakeLists.txt
# "if(PKG_KOKKOS AND (CMAKE_CXX_STANDARD LESS 20))"), so that GCC has
# to be new enough to supply the C++20 library. Empty means "whatever
# the ROCm module already selected"; see the GCC_TOOLCHAIN block below
# for why this cannot be passed as an ordinary compile flag.
GCC_TOOLCHAIN=""

# --replace 1: rm -rf prior install dir + ${LAMMPS_VERSION}.lua before build.
# --keep-failed-installs 1: skip EXIT-trap fail-cleanup. See hypre_setup.sh.
REPLACE=0
KEEP_FAILED_INSTALLS=0
SUDO="sudo"

if [  -f /.singularity.d/Singularity ]; then
   SUDO=""
fi

usage()
{
   echo "Usage:"
   echo "  WARNING: when specifying --install-path-no-version and --module-path, the directories have to already exist because the script checks for write permissions"
   echo "  WARNING: when selecting the module to supply to --mpi-module, make sure it puts mpicxx on PATH"
   echo "  --module-path [ MODULE_PATH ] default $MODULE_PATH"
   echo "  --rocm-version [ ROCM_VERSION ] default $ROCM_VERSION"
   echo "  --install-path-no-version [ INSTALL_PATH_INPUT ] default $INSTALL_PATH"
   echo "  --install-path [ ROCMPLUS_PATH_INPUT ] parent dir; if set (and --install-path-no-version is not), INSTALL_PATH = ROCMPLUS_PATH/lammps-v\${LAMMPS_VERSION}"
   echo "  --lammps-version [ LAMMPS_VERSION ] upstream git tag, default $LAMMPS_VERSION"
   echo "  --mpi-module [ MPI_MODULE ] default $MPI_MODULE"
   echo "  --kokkos-arch [ KOKKOS_ARCH ] Kokkos_ARCH_<name>, default derived from --amdgpu-gfxmodel"
   echo "  --packages [ PACKAGES ] cmake/presets/<name>.cmake, default $PACKAGES"
   echo "  --source-path [ SOURCE_PATH_INPUT ] existing LAMMPS checkout to build from; default is a fresh clone into a temp dir"
   echo "  --build-path [ BUILD_PATH_INPUT ] persistent CMake binary dir, so a build cut short by a walltime cap resumes; default is a temp dir"
   echo "  --gcc-toolchain [ GCC_TOOLCHAIN ] GCC install prefix for hipcc's C++20 headers; default is whatever the ROCm module selected"
   echo "  --amdgpu-gfxmodel [ AMDGPU_GFXMODEL ] default autodetected"
   echo "  --build-lammps [ BUILD_LAMMPS ] default is $BUILD_LAMMPS"
   echo "  --replace [ 0|1 ] remove prior install + modulefile before building, default $REPLACE"
   echo "  --keep-failed-installs [ 0|1 ] skip EXIT-trap cleanup of partial install on failure, default $KEEP_FAILED_INSTALLS"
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
      "--amdgpu-gfxmodel")
          shift
          AMDGPU_GFXMODEL=${1}
          reset-last
          ;;
      "--build-lammps")
          shift
          BUILD_LAMMPS=${1}
          reset-last
          ;;
      "--build-path")
          shift
          BUILD_PATH_INPUT=${1}
          reset-last
          ;;
      "--gcc-toolchain")
          shift
          GCC_TOOLCHAIN=${1}
          reset-last
          ;;
      "--help")
          usage
          ;;
      "--install-path")
          shift
          ROCMPLUS_PATH_INPUT=${1}
          reset-last
          ;;
      "--install-path-no-version")
          shift
          INSTALL_PATH_INPUT=${1}
          reset-last
          ;;
      "--keep-failed-installs")
          shift
          KEEP_FAILED_INSTALLS=${1}
          reset-last
          ;;
      "--kokkos-arch")
          shift
          KOKKOS_ARCH=${1}
          reset-last
          ;;
      "--lammps-version")
          shift
          LAMMPS_VERSION=${1}
          reset-last
          ;;
      "--module-path")
          shift
          MODULE_PATH=${1}
          reset-last
          ;;
      "--mpi-module")
          shift
          MPI_MODULE=${1}
          reset-last
          ;;
      "--packages")
          shift
          PACKAGES=${1}
          reset-last
          ;;
      "--replace")
          shift
          REPLACE=${1}
          reset-last
          ;;
      "--rocm-version")
          shift
          ROCM_VERSION=${1}
          reset-last
          ;;
      "--source-path")
          shift
          SOURCE_PATH_INPUT=${1}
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

if [ "${INSTALL_PATH_INPUT}" != "" ]; then
   INSTALL_PATH=${INSTALL_PATH_INPUT}
elif [ "${ROCMPLUS_PATH_INPUT}" != "" ]; then
   # Orchestrator-friendly: caller passes the rocmplus parent dir; this
   # script appends lammps-v${LAMMPS_VERSION} from its own default, so
   # main_setup.sh stays version-agnostic for lammps.
   INSTALL_PATH=${ROCMPLUS_PATH_INPUT}/lammps-v${LAMMPS_VERSION}
else
   INSTALL_PATH=/opt/rocmplus-${ROCM_VERSION}/lammps-v${LAMMPS_VERSION}
fi

# ── BUILD_LAMMPS=0 short-circuit: operator opt-out (see hypre_setup.sh) ─
NOOP_RC=43
if [ "${BUILD_LAMMPS}" = "0" ]; then
   echo "[lammps BUILD_LAMMPS=0] operator opt-out; skipping (no source build, no cache restore)."
   exit ${NOOP_RC}
fi

# ── Install-path sudo (computed EARLY, before --replace and the trap) ─
# --replace and the EXIT-trap cleanup both rm -rf the install dir with
# ${SUDO}. The leaf default is SUDO=sudo, which on a cluster with no
# passwordless sudo and a user-owned install tree makes them die on a
# password prompt -- or, under a batch scheduler, hang there until the
# walltime kills the job -- before the build has even started. Probe
# the nearest existing ancestor of the install dir for user-writability
# and drop sudo when we own it. Mirrors magma_setup.sh.
if [ "${EUID:-$(id -u)}" -eq 0 ]; then
   SUDO=""
elif [ -z "${SUDO}" ]; then
   :  # already cleared (e.g. Singularity)
else
   _iprobe="${INSTALL_PATH}"
   while [ ! -e "${_iprobe}" ]; do _iprobe="$(dirname "${_iprobe}")"; done
   _itest=$(mktemp --tmpdir="${_iprobe}" .lammps-inst-probe.XXXXXX 2>/dev/null || true)
   if [ -n "${_itest}" ] && [ -f "${_itest}" ]; then
      rm -f "${_itest}"
      SUDO=""
      echo "lammps: install ancestor ${_iprobe} is user-writable (probe succeeded); not using sudo for install"
   else
      SUDO="sudo"
      echo "lammps: install ancestor ${_iprobe} not user-writable (probe failed); using sudo for install"
   fi
   unset _iprobe _itest
fi

# ── Kokkos architecture from the gfx model ───────────────────────────
# Only set when the caller did not name one explicitly. gfx942 maps to
# the APU variant because every gfx942 part HPCTrainingDock targets in
# this script's deployments is an MI300A; override with --kokkos-arch
# AMD_GFX942 for MI300X.
if [ -z "${KOKKOS_ARCH}" ]; then
   case "${AMDGPU_GFXMODEL%%;*}" in
      gfx942)  KOKKOS_ARCH=AMD_GFX942_APU ;;
      gfx950)  KOKKOS_ARCH=AMD_GFX950 ;;
      gfx90a)  KOKKOS_ARCH=VEGA90A ;;
      gfx908)  KOKKOS_ARCH=VEGA908 ;;
      *)
         echo "ERROR: cannot derive a Kokkos architecture from AMDGPU_GFXMODEL='${AMDGPU_GFXMODEL}'." >&2
         echo "       Pass --kokkos-arch explicitly (e.g. AMD_GFX942_APU)." >&2
         exit 1
         ;;
   esac
fi

# ── --replace: remove prior install + modulefile BEFORE building ─────
if [ "${REPLACE}" = "1" ]; then
   echo "[lammps --replace 1] removing prior install + modulefile if present"
   echo "  install dir: ${INSTALL_PATH}"
   echo "  modulefile:  ${MODULE_PATH}/${LAMMPS_VERSION}{.lua,} (both flavors)"
   ${SUDO} rm -rf "${INSTALL_PATH}"
   ${SUDO} rm -f  "${MODULE_PATH}/${LAMMPS_VERSION}.lua" \
                  "${MODULE_PATH}/${LAMMPS_VERSION}"
   # A stale CMake binary dir would otherwise be reused by the resume
   # path below and silently keep the old cache.
   [ -n "${BUILD_PATH_INPUT}" ] && rm -rf "${BUILD_PATH_INPUT}"
fi

# ── Existence guard: skip if already installed ───────────────────────
if [ -d "${INSTALL_PATH}" ]; then
   echo ""
   echo "[lammps existence-check] ${INSTALL_PATH} already installed; skipping."
   echo "                         pass --replace 1 to force a clean rebuild of this version."
   echo ""
   exit ${NOOP_RC}
fi

# ── EXIT trap: fail marker + rollback of the partial install ─────────
# Mirrors hypre_setup.sh. The marker is a sibling of the install dir so
# it survives the rm -rf and inventory_packages.py can tell "attempted
# but failed" (F) from "never attempted" (-).
#
# LAMMPS_BUILD_DIR is removed only when THIS script created it under
# mktemp (_BUILD_DIR_IS_TEMP=1). A caller-supplied --build-path is the
# resume state for the next slice of a walltime-capped job, so wiping
# it would defeat the whole point.
_BUILD_DIR_IS_TEMP=0
_lammps_on_exit() {
   local rc=$?
   local _fail_marker="$(dirname "${INSTALL_PATH}")/lammps.FAILED"
   if [ ${rc} -ne 0 ]; then
      ${SUDO} mkdir -p "$(dirname "${INSTALL_PATH}")" 2>/dev/null || true
      ${SUDO} tee "${_fail_marker}" >/dev/null 2>/dev/null <<MARKER_EOF || true
FAILED package: lammps
ROCm SDK:        ${ROCM_PATH:-unknown}
ROCm token:      ${ROCM_VERSION:-unknown}
Date:            $(date -u +%Y-%m-%dT%H:%M:%SZ)
Setup script:    lammps_setup.sh (EXIT-trap fail marker)
Reason:          build exited rc=${rc}; partial install wiped (see log_lammps_*.txt).
MARKER_EOF
   else
      ${SUDO} rm -f "${_fail_marker}"
   fi
   if [ ${rc} -ne 0 ] && [ "${KEEP_FAILED_INSTALLS}" != "1" ]; then
      echo "[lammps fail-cleanup] rc=${rc}: removing partial install + modulefile"
      ${SUDO} rm -rf "${INSTALL_PATH}"
      ${SUDO} rm -f  "${MODULE_PATH}/${LAMMPS_VERSION}.lua" "${MODULE_PATH}/${LAMMPS_VERSION}"
   elif [ ${rc} -ne 0 ]; then
      echo "[lammps fail-cleanup] rc=${rc} but KEEP_FAILED_INSTALLS=1: leaving artifacts on disk"
   fi
   if [ "${_BUILD_DIR_IS_TEMP}" = "1" ] && [ -n "${LAMMPS_BUILD_DIR:-}" ] && [ -d "${LAMMPS_BUILD_DIR}" ]; then
      rm -rf "${LAMMPS_BUILD_DIR}"
   fi
   if [ "${_SOURCE_DIR_IS_TEMP:-0}" = "1" ] && [ -n "${LAMMPS_SOURCE_ROOT:-}" ] && [ -d "${LAMMPS_SOURCE_ROOT}" ]; then
      rm -rf "${LAMMPS_SOURCE_ROOT}"
   fi
   return ${rc}
}
trap _lammps_on_exit EXIT

echo ""
echo "==================================="
echo "Starting LAMMPS Install with"
echo "ROCM_VERSION: $ROCM_VERSION"
echo "BUILD_LAMMPS: $BUILD_LAMMPS"
echo "LAMMPS_VERSION: $LAMMPS_VERSION"
echo "Installing LAMMPS in: $INSTALL_PATH"
echo "MODULE_PATH: $MODULE_PATH"
echo "MPI_MODULE: $MPI_MODULE"
echo "AMDGPU_GFXMODEL: $AMDGPU_GFXMODEL"
echo "KOKKOS_ARCH: $KOKKOS_ARCH"
echo "PACKAGES: $PACKAGES"
echo "REPLACE: $REPLACE"
echo "KEEP_FAILED_INSTALLS: $KEEP_FAILED_INSTALLS"
echo "==================================="
echo ""

# Derive the rocm modulefile token to (re-)load. Three sources, in
# decreasing order of authority:
#   1. LOADEDMODULES: the literal modulefile name currently loaded
#      (e.g. rocm/therock-afar-23.2.1). Only source that handles the
#      therock-afar dual scheme where the install dir is
#      rocm-therock-afar-<NUMERIC> but the module is keyed on the
#      release tag (rocm/therock-afar-<RELEASE>).
#   2. ROCM_PATH basename: install-dir basename minus the `rocm-`
#      prefix. Correct for regular releases + afar but wrong for
#      therock-afar.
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

echo ""
echo "============================"
echo " Building LAMMPS"
echo "============================"
echo ""

REQUIRED_MODULES=( "${ROCM_MODULE_NAME}" "${MPI_MODULE}" )
preflight_modules "${REQUIRED_MODULES[@]}" || exit $?

# amdclang compiler module (hierarchical; only visible after rocm).
# Some ROCm packagings ship LLVM/clang as a SEPARATE module instead of
# bundling it under ${ROCM_PATH}/lib/llvm, in which case hipcc cannot
# find clang++ until amdclang is loaded. Probe + load only when present
# rather than hard-requiring it. Mirrors magma_setup.sh.
if [ "$(module --redirect -t avail amdclang 2>/dev/null | grep -ci '^amdclang' || true)" -gt 0 ]; then
   echo "preflight: amdclang module present -> loading it for the hipcc toolchain"
   module load amdclang
fi

if [[ -z "${ROCM_PATH:-}" ]]; then
   echo "ROCm module ${ROCM_MODULE_NAME} is not setting the ROCM_PATH env variable, aborting..."
   exit 1
fi
if ! command -v mpicxx >/dev/null 2>&1; then
   echo "MPI module ${MPI_MODULE} did not put mpicxx on PATH, aborting..."
   exit 1
fi
# LAMMPS falls back to a hardcoded /opt/rocm when ROCM_PATH is unset in
# the environment, and on most hosts that symlink points at a DIFFERENT
# ROCm than the loaded module -- which compiles the wrong HIP headers
# and dies on missing __ocml_* symbols. Kokkos reads it too.
export ROCM_PATH

# ── hipcc's GCC toolchain ────────────────────────────────────────────
# Passing --gcc-toolchain / --gcc-install-dir in CMAKE_CXX_FLAGS is NOT
# enough: a ROCm modulefile may export HIPCC_COMPILE_FLAGS_APPEND with
# its own --gcc-install-dir, and because hipcc appends that AFTER the
# command line, the module's choice silently wins (verified: the
# include search path still resolved to the module's GCC). So when a
# toolchain is requested we override the APPEND variables themselves,
# which is the only lever that takes effect, and ALSO pass
# --gcc-toolchain so non-hipcc compile steps see it.
CXX_TOOLCHAIN_FLAG=""
if [ -n "${GCC_TOOLCHAIN}" ]; then
   _gcc_install_dir=$(ls -d "${GCC_TOOLCHAIN}"/lib/gcc/*/[0-9]* 2>/dev/null | sort -V | tail -1 || true)
   if [ -z "${_gcc_install_dir}" ]; then
      echo "ERROR: --gcc-toolchain ${GCC_TOOLCHAIN} has no lib/gcc/<triple>/<version> directory" >&2
      exit 1
   fi
   export HIPCC_COMPILE_FLAGS_APPEND="--gcc-install-dir=${_gcc_install_dir}"
   export HIPCC_LINK_FLAGS_APPEND="--gcc-install-dir=${_gcc_install_dir}"
   CXX_TOOLCHAIN_FLAG="--gcc-toolchain=${GCC_TOOLCHAIN}"
   echo "lammps: hipcc GCC toolchain pinned to ${_gcc_install_dir}"
   unset _gcc_install_dir
else
   GCC_TOOLCHAIN=$(dirname "$(dirname "$(readlink -f "$(command -v g++)")")")
   echo "lammps: leaving hipcc's GCC selection to the ROCm module (g++ prefix is ${GCC_TOOLCHAIN})"
fi

# Pin libstdc++ only when the toolchain ships a shared one: a
# module-provided gcc does and needs it, while a gcc-toolset links the
# C++20 symbols in statically instead.
RPATH_FLAGS=""
[ -e "${GCC_TOOLCHAIN}/lib64/libstdc++.so.6" ] &&
   RPATH_FLAGS="-Wl,-rpath,${GCC_TOOLCHAIN}/lib64"

# CMake's FindOpenMP misses a libomp that lives under lib/llvm/lib, and
# the final link then fails on undefined omp_* / __kmpc_* symbols.
CMAKE_EXTRA=()
LIBOMP=$(ls "${ROCM_PATH}"/lib/llvm/lib/libomp.so "${ROCM_PATH}"/llvm/lib/libomp.so \
         2>/dev/null | head -1 || true)
if [ -n "${LIBOMP}" ]; then
   CMAKE_EXTRA+=(-D OpenMP_CXX_LIB_NAMES=omp -D "OpenMP_omp_LIBRARY=${LIBOMP}")
   RPATH_FLAGS="${RPATH_FLAGS} -Wl,-rpath,$(dirname "${LIBOMP}")"
fi

echo "rocm:    ${ROCM_PATH} (${ROCM_MODULE_NAME})"
echo "         $(hipcc --version 2>/dev/null | sed -n 's/^HIP version: *//p')"
echo "gcc:     $(g++ --version | head -1)"
echo "libomp:  ${LIBOMP:-not found (CMake will try on its own)}"
echo "rpath:   ${RPATH_FLAGS:-none}"
echo "mpi:     $(dirname "$(dirname "$(command -v mpicxx)")")"
echo "cmake:   $(cmake --version | head -1)"

# ── Source tree ──────────────────────────────────────────────────────
# A caller-supplied --source-path is used as-is and never modified, so
# several ROCm variants can build from one staged checkout. Without it
# we clone into a per-job temp dir.
_SOURCE_DIR_IS_TEMP=0
if [ -n "${SOURCE_PATH_INPUT}" ]; then
   SRC="${SOURCE_PATH_INPUT}"
   [ -d "${SRC}/cmake" ] || { echo "ERROR: ${SRC} is not a LAMMPS checkout (no cmake/ dir)" >&2; exit 1; }
   echo "lammps: building from the staged checkout ${SRC}"
else
   LAMMPS_SOURCE_ROOT=$(mktemp -d -t lammps-src.XXXXXX)
   _SOURCE_DIR_IS_TEMP=1
   SRC="${LAMMPS_SOURCE_ROOT}/lammps"
   git -c advice.detachedHead=false clone --quiet --depth 1 \
       --branch "${LAMMPS_VERSION}" "${LAMMPS_GIT_REPO}" "${SRC}"
fi
echo "lammps: source at $(git -C "${SRC}" describe --tags 2>/dev/null || echo "${LAMMPS_VERSION}")"

# ── Build dir ────────────────────────────────────────────────────────
if [ -n "${BUILD_PATH_INPUT}" ]; then
   LAMMPS_BUILD_DIR="${BUILD_PATH_INPUT}"
   mkdir -p "${LAMMPS_BUILD_DIR}"
else
   LAMMPS_BUILD_DIR=$(mktemp -d -t lammps-build.XXXXXX)
   _BUILD_DIR_IS_TEMP=1
fi

# ── GPU targets for ROCm's own CMake package ─────────────────────────
# hip-config-amd.cmake runs amdgpu-arch whenever GPU_TARGETS is unset
# and caches the FULL target ID of every GPU on the BUILD machine --
# "gfx942:sramecc+:xnack-", repeated once per visible device. hip::device
# then puts that on the compile line as a second --offload-arch next to
# the bare "gfx942" Kokkos emits, and clang refuses the pair:
#   invalid offload arch combinations: 'gfx942' and 'gfx942:sramecc+:xnack-'
#   (for a specific processor, a feature should either exist in all
#    offload archs, or not exist in any offload archs)
# The detection is skipped entirely once GPU_TARGETS is set, so pin it to
# the bare processor names and the two agree. GPU_TARGETS is the current
# spelling and AMDGPU_TARGETS the deprecated one older ROCm still reads;
# setting both is silent, because the deprecation warning only fires when
# AMDGPU_TARGETS is set and GPU_TARGETS is not.
GPU_TARGETS_LIST=$(echo "${AMDGPU_GFXMODEL}" | tr ';' '\n' | sed -e 's/:.*//' -e '/^$/d' \
                   | awk '!seen[$0]++' | paste -sd';' -)
echo "lammps: GPU_TARGETS=${GPU_TARGETS_LIST} (pinned; suppresses hip-config amdgpu-arch detection)"

# ── Configure ────────────────────────────────────────────────────────
# cmake/presets/kokkos-hip.cmake is deliberately NOT used: it pins
# Kokkos_ARCH_VEGA90A with CACHE FORCE, which would silently override
# KOKKOS_ARCH. Its contents are reproduced here instead, with
# Kokkos_ENABLE_OPENMP off because Kokkos OpenMP conflicts with the
# second hipcc compilation pass.
#
# An existing CMakeCache.txt means a previous slice of this build was cut
# short, so we skip straight to the build step and let it resume -- but
# only if its cached targets match what we would set now. A cache written
# before this pin, or on a node with different devices, has to go rather
# than be corrected in place: hip-config-amd.cmake:148 drives the offload
# flags from GPU_BUILD_TARGETS, which :107 derives from GPU_TARGETS with a
# plain `set(... CACHE ...)`. Without FORCE that is a no-op against an
# existing entry, so passing -D GPU_TARGETS over a stale cache would leave
# GPU_BUILD_TARGETS -- and therefore every --offload-arch -- unchanged.
if [ -f "${LAMMPS_BUILD_DIR}/CMakeCache.txt" ]; then
   _cached_targets=$(sed -n 's/^GPU_BUILD_TARGETS:STRING=//p' "${LAMMPS_BUILD_DIR}/CMakeCache.txt")
   if [ "${_cached_targets}" != "${GPU_TARGETS_LIST}" ]; then
      echo "lammps: cached GPU_BUILD_TARGETS='${_cached_targets}' != '${GPU_TARGETS_LIST}';"
      echo "        discarding ${LAMMPS_BUILD_DIR} and configuring fresh"
      rm -rf "${LAMMPS_BUILD_DIR}"
      mkdir -p "${LAMMPS_BUILD_DIR}"
   fi
fi
if [ -f "${LAMMPS_BUILD_DIR}/CMakeCache.txt" ]; then
   echo "lammps: reusing the CMake cache in ${LAMMPS_BUILD_DIR} (resuming an interrupted build)"
else
   cmake -S "${SRC}/cmake" -B "${LAMMPS_BUILD_DIR}" \
      -C "${SRC}/cmake/presets/${PACKAGES}.cmake" \
      -D CMAKE_BUILD_TYPE=Release \
      -D "CMAKE_INSTALL_PREFIX=${INSTALL_PATH}" \
      -D CMAKE_CXX_COMPILER=hipcc \
      -D CMAKE_CXX_STANDARD=20 \
      -D "CMAKE_CXX_FLAGS=${CXX_TOOLCHAIN_FLAG} -munsafe-fp-atomics" \
      -D "CMAKE_EXE_LINKER_FLAGS=${RPATH_FLAGS}" \
      -D BUILD_MPI=ON -D BUILD_OMP=ON \
      -D PKG_KOKKOS=ON \
      -D Kokkos_ENABLE_HIP=ON -D Kokkos_ENABLE_SERIAL=ON \
      -D Kokkos_ENABLE_OPENMP=OFF \
      -D "Kokkos_ARCH_${KOKKOS_ARCH}=ON" \
      -D "GPU_TARGETS=${GPU_TARGETS_LIST}" \
      -D "AMDGPU_TARGETS=${GPU_TARGETS_LIST}" \
      -D FFT_KOKKOS=HIPFFT \
      "${CMAKE_EXTRA[@]}"
fi
unset _cached_targets

# ── Build + install ──────────────────────────────────────────────────
cmake --build "${LAMMPS_BUILD_DIR}" -j "$(nproc)"

if ldd "${LAMMPS_BUILD_DIR}/lmp" | grep 'not found'; then
   echo "ERROR: incomplete link -- see the unresolved libraries above" >&2
   exit 1
fi
echo "lmp built for: $("${ROCM_PATH}/llvm/bin/llvm-objdump" --offloading \
   "${LAMMPS_BUILD_DIR}/lmp" 2>/dev/null | grep -o 'gfx[0-9a-z]*' | sort -u | tr '\n' ' ')"

${SUDO} mkdir -p "${INSTALL_PATH}"
${SUDO} cmake --install "${LAMMPS_BUILD_DIR}"

if [[ "${USER}" != "root" ]] && [ -n "${SUDO}" ]; then
   ${SUDO} find "${INSTALL_PATH}" -type f -execdir chown root:root "{}" +
fi
if [[ "${USER}" != "root" ]]; then
   ${SUDO} chmod -R go-w "${INSTALL_PATH}"
fi

# Tolerate unloads under `set -e`: some module managers leave a no-op
# dependency state where these return non-zero, and that must not demote
# a successful build to FAILED at the very last step.
module unload "${MPI_MODULE}"      2>/dev/null || true
module unload "${ROCM_MODULE_NAME}" 2>/dev/null || true

# Create a module file for lammps
#
# Modulefile-write sudo: canonical PKG_SUDO pattern (job 8063 audit;
# see netcdf_setup.sh for the lying-probe failure mode this replaces).
# A bare `-w` test lies on some filesystems, so create-and-remove is the
# probe (netcdf_setup.sh records the failure mode this replaces).
if [ "${EUID:-$(id -u)}" -eq 0 ]; then
   PKG_SUDO_MOD=""
else
   PKG_SUDO_MOD="sudo"
   _mprobe="${MODULE_PATH}"
   while [ ! -e "${_mprobe}" ]; do _mprobe="$(dirname "${_mprobe}")"; done
   _mtest=$(mktemp --tmpdir="${_mprobe}" .mod-probe.XXXXXX 2>/dev/null || true)
   if [ -n "${_mtest}" ] && [ -f "${_mtest}" ]; then
      rm -f "${_mtest}"
      PKG_SUDO_MOD=""
   fi
   unset _mprobe _mtest
fi
${PKG_SUDO_MOD} mkdir -p "${MODULE_PATH}"

# Provenance: capture this leaf script's git state for the modulefile
# whatis() line below. Uses LEAF_SCRIPT_PATH (absolute path captured at
# the top of this script before any cd) so this works even after the
# script has cd'd into a temp build dir. Falls back to "unknown" when
# run from a stripped-of-.git context (Docker layer, release tarball).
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
# the loaded ROCm module is rocm-new/<ver>, so a plain `prereq rocm/<ver>`
# fails there. Widen only when a rocm-new modulefile is discoverable on
# MODULEPATH. Mirrors elpa/hipifly/hdf5/petsc.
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
      ROCM_PREREQ_LUA="prereq_any(\"rocm-new/${_RPV}\", \"rocm/${_RPV}\")"
      ROCM_PREREQ_TCL="rocm-new/${_RPV} rocm/${_RPV}"
      ;;
   *)
      ROCM_PREREQ_LUA="prereq(\"${ROCM_MODULE_NAME}\")"
      ROCM_PREREQ_TCL="${ROCM_MODULE_NAME}"
      ;;
esac
unset _RPV

# ── Modulefile flavor: Lua (Lmod) vs Tcl (classic Environment Modules) ─
# Lmod consumes <name>.lua; classic Tcl environment-modules consumes an
# extensionless Tcl file and CANNOT read .lua. Detect Lmod via its env
# markers; default to Tcl when Lmod is absent. Mirrors elpa/fftw/magma.
if [ -n "${LMOD_VERSION:-}${LMOD_CMD:-}${LMOD_DIR:-}" ]; then
   _LMP_MODFILE="${MODULE_PATH}/${LAMMPS_VERSION}.lua"; _LMP_MODFLAVOR="lua"
else
   _LMP_MODFILE="${MODULE_PATH}/${LAMMPS_VERSION}"; _LMP_MODFLAVOR="tcl"
fi
echo "lammps: modulefile flavor = ${_LMP_MODFLAVOR} (${_LMP_MODFILE})"

# HSA_XNACK=1 is not optional on an _APU Kokkos arch: that build uses
# unified host/device allocations, which page-fault without it.
if [ "${_LMP_MODFLAVOR}" = "lua" ]; then
cat <<-EOF | ${PKG_SUDO_MOD} tee ${_LMP_MODFILE}
	whatis("LAMMPS ${LAMMPS_VERSION} - molecular dynamics, Kokkos/HIP build for ${KOKKOS_ARCH}")
	whatis("Source: ${LAMMPS_GIT_REPO} (tag ${LAMMPS_VERSION}), packages preset '${PACKAGES}'")
	whatis("Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})")

	local base = "${INSTALL_PATH}"

	${ROCM_PREREQ_LUA}
	load("${MPI_MODULE}")
	setenv("LAMMPS_PATH", base)
	setenv("LAMMPS_DIR",  base)
	setenv("LAMMPS_ROOT", base)
	setenv("LAMMPS_HOME", base)
	setenv("LAMMPS_POTENTIALS", pathJoin(base, "share", "lammps", "potentials"))
	setenv("HSA_XNACK", "1")
	prepend_path("PATH",            pathJoin(base, "bin"))
	prepend_path("LD_LIBRARY_PATH", pathJoin(base, "lib64"))
	prepend_path("LD_LIBRARY_PATH", pathJoin(base, "lib"))
	prepend_path("CPATH",           pathJoin(base, "include"))
EOF
else
cat <<EOF | ${PKG_SUDO_MOD} tee ${_LMP_MODFILE}
#%Module1.0
module-whatis "LAMMPS ${LAMMPS_VERSION} - molecular dynamics, Kokkos/HIP build for ${KOKKOS_ARCH}"
module-whatis "Source: ${LAMMPS_GIT_REPO} (tag ${LAMMPS_VERSION}), packages preset '${PACKAGES}'"
module-whatis "Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})"

set base "${INSTALL_PATH}"

prereq ${ROCM_PREREQ_TCL}
if { ![ is-loaded ${MPI_MODULE} ] } { module load ${MPI_MODULE} }
setenv LAMMPS_PATH \$base
setenv LAMMPS_DIR  \$base
setenv LAMMPS_ROOT \$base
setenv LAMMPS_HOME \$base
setenv LAMMPS_POTENTIALS \$base/share/lammps/potentials
setenv HSA_XNACK 1
prepend-path PATH            \$base/bin
prepend-path LD_LIBRARY_PATH \$base/lib64
prepend-path LD_LIBRARY_PATH \$base/lib
prepend-path CPATH           \$base/include
EOF
fi
unset _LMP_MODFILE _LMP_MODFLAVOR
