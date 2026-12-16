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
MODULE_PATH=/etc/lmod/modules/ROCmPlus/quantum-espresso
BUILD_QE=0
ROCM_VERSION=7.2.4

# The OpenMP-offload port does not live in the main QE repository yet:
# it is a separate GitLab project whose develop_omp5_76omp branch is
# slated to merge upstream later. QE_VERSION is a label only, since the
# branch moves; it embeds the short commit so the modulefile name is
# unambiguous. Only PW is ported and validated, hence QE_TARGETS below.
QE_VERSION="omp5-ea3089e"
QE_GIT_REPO="https://gitlab.com/QEF/q-e-omp-repository.git"
QE_GIT_BRANCH="develop_omp5_76omp"
QE_GIT_COMMIT="ea3089ef235c1bfba0b3d5bb0001f43239eafa41"
QE_TARGETS="pw"

INSTALL_PATH=/opt/rocmplus-${ROCM_VERSION}/quantum-espresso-v${QE_VERSION}
INSTALL_PATH_INPUT=""
ROCMPLUS_PATH_INPUT=""
MPI_MODULE="openmpi"

# External BLAS/LAPACK. QE can compile its own reference copies, which
# are correct but slow, so an optimized library is worth pointing at.
# --openblas-path <prefix> is the convenience form and resolves to the
# STATIC archive on purpose: an OpenBLAS built USE_OPENMP=1 by
# magma_setup.sh carries libgomp, while amdflang brings libomp, and
# linking both shared into one process is a known hazard. Linking the
# archive sidesteps it. --blas-libs / --lapack-libs override directly.
OPENBLAS_PATH=""
BLAS_LIBS=""
LAPACK_LIBS=""
# Extra libraries appended to the link line. QE puts LD_LIBS last, after
# all its own archives, which is where a BLAS's own runtime belongs.
LD_LIBS=""

# --source-path / --build-path keep the checkout OUT of /tmp so a build
# can RESUME after being cut short. That is required wherever the batch
# system caps walltime below the build time (an 0.5 h cap, say): QE
# builds in-tree, so the build dir is a per-variant COPY of the source
# and a re-run picks up where make stopped. Left empty, both default to
# a per-job mktemp dir, which is right for a container image build.
SOURCE_PATH_INPUT=""
BUILD_PATH_INPUT=""

# Runtime workarounds published with the AMD OpenMP-offload port. Both
# are written into the modulefile rather than applied at build time.
#   OMPX_FORCE_SYNC_REGIONS=1 avoids a GPU stream hang in the
#   libomptarget / ROCr AQL submission path.
#   LIBOMPTARGET_AMDGPU_USE_MULTIPLE_SDMA_ENGINES=false avoids slow
#   host-to-device transfers of large chunks on AFAR drops after
#   23.2.1. "auto" applies it when the SDK looks like such a drop.
SDMA_WORKAROUND=auto

# --replace 1: rm -rf prior install dir + modulefile before building.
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
   echo "  WARNING: when selecting the module to supply to --mpi-module, make sure its mpif90 wraps amdflang"
   echo "  --module-path [ MODULE_PATH ] default $MODULE_PATH"
   echo "  --rocm-version [ ROCM_VERSION ] default $ROCM_VERSION"
   echo "  --install-path-no-version [ INSTALL_PATH_INPUT ] default $INSTALL_PATH"
   echo "  --install-path [ ROCMPLUS_PATH_INPUT ] parent dir; if set (and --install-path-no-version is not), INSTALL_PATH = ROCMPLUS_PATH/quantum-espresso-v\${QE_VERSION}"
   echo "  --qe-version [ QE_VERSION ] label for the install dir + modulefile, default $QE_VERSION"
   echo "  --qe-git-branch [ QE_GIT_BRANCH ] default $QE_GIT_BRANCH"
   echo "  --qe-git-commit [ QE_GIT_COMMIT ] default $QE_GIT_COMMIT"
   echo "  --qe-targets [ QE_TARGETS ] make targets to build, default '$QE_TARGETS' (only PW is validated on AMD GPUs)"
   echo "  --mpi-module [ MPI_MODULE ] default $MPI_MODULE"
   echo "  --openblas-path [ OPENBLAS_PATH ] prefix of an OpenBLAS install; its static archive is used for both BLAS and LAPACK"
   echo "  --blas-libs [ BLAS_LIBS ] explicit BLAS_LIBS value, overrides --openblas-path"
   echo "  --lapack-libs [ LAPACK_LIBS ] explicit LAPACK_LIBS value, overrides --openblas-path"
   echo "  --ld-libs [ LD_LIBS ] extra libraries for the end of the link line; a libgfortran shim is added automatically when the BLAS needs it"
   echo "  --source-path [ SOURCE_PATH_INPUT ] existing checkout to copy the build tree from; default is a fresh clone into a temp dir"
   echo "  --build-path [ BUILD_PATH_INPUT ] persistent in-tree build dir, so a build cut short by a walltime cap resumes; default is a temp dir"
   echo "  --sdma-workaround [ auto|0|1 ] set LIBOMPTARGET_AMDGPU_USE_MULTIPLE_SDMA_ENGINES=false in the modulefile, default $SDMA_WORKAROUND"
   echo "  --amdgpu-gfxmodel [ AMDGPU_GFXMODEL ] default autodetected"
   echo "  --build-qe [ BUILD_QE ] default is $BUILD_QE"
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
      "--blas-libs")
          shift
          BLAS_LIBS=${1}
          reset-last
          ;;
      "--build-path")
          shift
          BUILD_PATH_INPUT=${1}
          reset-last
          ;;
      "--build-qe")
          shift
          BUILD_QE=${1}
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
      "--lapack-libs")
          shift
          LAPACK_LIBS=${1}
          reset-last
          ;;
      "--ld-libs")
          shift
          LD_LIBS=${1}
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
      "--openblas-path")
          shift
          OPENBLAS_PATH=${1}
          reset-last
          ;;
      "--qe-git-branch")
          shift
          QE_GIT_BRANCH=${1}
          reset-last
          ;;
      "--qe-git-commit")
          shift
          QE_GIT_COMMIT=${1}
          reset-last
          ;;
      "--qe-targets")
          shift
          QE_TARGETS=${1}
          reset-last
          ;;
      "--qe-version")
          shift
          QE_VERSION=${1}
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
      "--sdma-workaround")
          shift
          SDMA_WORKAROUND=${1}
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
   # script appends quantum-espresso-v${QE_VERSION} from its own default.
   INSTALL_PATH=${ROCMPLUS_PATH_INPUT}/quantum-espresso-v${QE_VERSION}
else
   INSTALL_PATH=/opt/rocmplus-${ROCM_VERSION}/quantum-espresso-v${QE_VERSION}
fi

# ── BUILD_QE=0 short-circuit: operator opt-out (see hypre_setup.sh) ──
NOOP_RC=43
if [ "${BUILD_QE}" = "0" ]; then
   echo "[quantum-espresso BUILD_QE=0] operator opt-out; skipping (no source build, no cache restore)."
   exit ${NOOP_RC}
fi

if [ -z "${AMDGPU_GFXMODEL}" ]; then
   echo "ERROR: no GPU architecture. Pass --amdgpu-gfxmodel (e.g. gfx942); rocminfo found none here." >&2
   exit 1
fi
# QE takes a single HIP target, not a list.
QE_GPU_ARCH="${AMDGPU_GFXMODEL%%;*}"

# ── BLAS/LAPACK resolution ──────────────────────────────────────────
if [ -n "${OPENBLAS_PATH}" ]; then
   _ob_archive="${OPENBLAS_PATH}/lib/libopenblas.a"
   if [ ! -f "${_ob_archive}" ]; then
      echo "ERROR: --openblas-path ${OPENBLAS_PATH} has no lib/libopenblas.a" >&2
      exit 1
   fi
   [ -z "${BLAS_LIBS}" ]   && BLAS_LIBS="${_ob_archive}"
   [ -z "${LAPACK_LIBS}" ] && LAPACK_LIBS="${_ob_archive}"
   unset _ob_archive
fi

# A BLAS/LAPACK compiled with gfortran leaves libgfortran runtime calls in
# its netlib LAPACK members -- _gfortran_concat_string from the character
# arguments in dhseqr/dormhr/sgesvd and friends, plus _gfortran_etime.
# amdflang links its own Fortran runtime and not libgfortran, so ld.lld
# reports those undefined at the very end of an otherwise complete build.
# Only these few stateless utility routines are involved, so naming
# libgfortran on the link line is enough; it is not a general invitation
# to mix Fortran runtimes. Probing the archive rather than assuming keeps
# this a no-op for a BLAS that was built with flang or has no LAPACK.
_qe_needs_gfortran=0
for _a in "${BLAS_LIBS}" "${LAPACK_LIBS}"; do
   case "${_a}" in *.a) [ -f "${_a}" ] || continue ;; *) continue ;; esac
   # Counting rather than `grep -q` is deliberate under `set -o pipefail`:
   # grep -q exits at the first match and closes the pipe, nm then dies of
   # SIGPIPE (141), and pipefail reports the whole pipeline as failed -- which
   # reads as "no gfortran needed" and silently drops the fix. grep -c consumes
   # all of nm's output, so the producer always exits 0.
   if [ "$(nm -g --undefined-only "${_a}" 2>/dev/null | grep -c '_gfortran_' || true)" -gt 0 ]; then
      _qe_needs_gfortran=1
   fi
done
# GCC's library directory still has to be named even when we avoid
# libgfortran, because the flang driver emits -lquadmath by itself. An
# MPI wrapper built with --gcc-install-dir tells clang where to find it,
# but a wrapper that is plain amdflang does not, and ld.lld then fails
# with "unable to find library -lquadmath" after the whole build has
# compiled. Naming the directory is harmless when the wrapper handles it.
_qm=$(gcc -print-file-name=libquadmath.so 2>/dev/null || true)
case "${_qm}" in
   /*) QE_GCC_LIBDIR=$(dirname "${_qm}") ;;
   *)  QE_GCC_LIBDIR="" ;;
esac
QE_NEEDS_GF_SHIM=${_qe_needs_gfortran}
unset _a _qe_needs_gfortran _qm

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
   _itest=$(mktemp --tmpdir="${_iprobe}" .qe-inst-probe.XXXXXX 2>/dev/null || true)
   if [ -n "${_itest}" ] && [ -f "${_itest}" ]; then
      rm -f "${_itest}"
      SUDO=""
      echo "quantum-espresso: install ancestor ${_iprobe} is user-writable (probe succeeded); not using sudo for install"
   else
      SUDO="sudo"
      echo "quantum-espresso: install ancestor ${_iprobe} not user-writable (probe failed); using sudo for install"
   fi
   unset _iprobe _itest
fi

# ── --replace: remove prior install + modulefile BEFORE building ─────
if [ "${REPLACE}" = "1" ]; then
   echo "[quantum-espresso --replace 1] removing prior install + modulefile if present"
   echo "  install dir: ${INSTALL_PATH}"
   echo "  modulefile:  ${MODULE_PATH}/${QE_VERSION}{.lua,} (both flavors)"
   ${SUDO} rm -rf "${INSTALL_PATH}"
   ${SUDO} rm -f  "${MODULE_PATH}/${QE_VERSION}.lua" \
                  "${MODULE_PATH}/${QE_VERSION}"
   # A stale in-tree build would otherwise be reused by the resume path.
   [ -n "${BUILD_PATH_INPUT}" ] && rm -rf "${BUILD_PATH_INPUT}"
fi

# ── Existence guard: skip if already installed ───────────────────────
if [ -d "${INSTALL_PATH}" ]; then
   echo ""
   echo "[quantum-espresso existence-check] ${INSTALL_PATH} already installed; skipping."
   echo "                                   pass --replace 1 to force a clean rebuild of this version."
   echo ""
   exit ${NOOP_RC}
fi

# ── EXIT trap: fail marker + rollback of the partial install ─────────
# Mirrors hypre_setup.sh. The marker is a sibling of the install dir so
# it survives the rm -rf and inventory_packages.py can tell "attempted
# but failed" (F) from "never attempted" (-).
#
# QE_BUILD_DIR is removed only when THIS script created it under mktemp
# (_BUILD_DIR_IS_TEMP=1). A caller-supplied --build-path is the resume
# state for the next slice of a walltime-capped job.
_BUILD_DIR_IS_TEMP=0
_qe_on_exit() {
   local rc=$?
   local _fail_marker="$(dirname "${INSTALL_PATH}")/quantum-espresso.FAILED"
   if [ ${rc} -ne 0 ]; then
      ${SUDO} mkdir -p "$(dirname "${INSTALL_PATH}")" 2>/dev/null || true
      ${SUDO} tee "${_fail_marker}" >/dev/null 2>/dev/null <<MARKER_EOF || true
FAILED package: quantum-espresso
ROCm SDK:        ${ROCM_PATH:-unknown}
ROCm token:      ${ROCM_VERSION:-unknown}
Date:            $(date -u +%Y-%m-%dT%H:%M:%SZ)
Setup script:    quantum_espresso_setup.sh (EXIT-trap fail marker)
Reason:          build exited rc=${rc}; partial install wiped (see log_quantum-espresso_*.txt).
MARKER_EOF
   else
      ${SUDO} rm -f "${_fail_marker}"
   fi
   if [ ${rc} -ne 0 ] && [ "${KEEP_FAILED_INSTALLS}" != "1" ]; then
      echo "[quantum-espresso fail-cleanup] rc=${rc}: removing partial install + modulefile"
      ${SUDO} rm -rf "${INSTALL_PATH}"
      ${SUDO} rm -f  "${MODULE_PATH}/${QE_VERSION}.lua" "${MODULE_PATH}/${QE_VERSION}"
   elif [ ${rc} -ne 0 ]; then
      echo "[quantum-espresso fail-cleanup] rc=${rc} but KEEP_FAILED_INSTALLS=1: leaving artifacts on disk"
   fi
   if [ "${_BUILD_DIR_IS_TEMP}" = "1" ] && [ -n "${QE_BUILD_DIR:-}" ] && [ -d "${QE_BUILD_DIR}" ]; then
      rm -rf "${QE_BUILD_DIR}"
   fi
   if [ "${_SOURCE_DIR_IS_TEMP:-0}" = "1" ] && [ -n "${QE_SOURCE_ROOT:-}" ] && [ -d "${QE_SOURCE_ROOT}" ]; then
      rm -rf "${QE_SOURCE_ROOT}"
   fi
   return ${rc}
}
trap _qe_on_exit EXIT

echo ""
echo "==================================="
echo "Starting Quantum ESPRESSO Install with"
echo "ROCM_VERSION: $ROCM_VERSION"
echo "BUILD_QE: $BUILD_QE"
echo "QE_VERSION: $QE_VERSION"
echo "QE_GIT_BRANCH: $QE_GIT_BRANCH"
echo "QE_GIT_COMMIT: $QE_GIT_COMMIT"
echo "QE_TARGETS: $QE_TARGETS"
echo "Installing Quantum ESPRESSO in: $INSTALL_PATH"
echo "MODULE_PATH: $MODULE_PATH"
echo "MPI_MODULE: $MPI_MODULE"
echo "AMDGPU_GFXMODEL: $AMDGPU_GFXMODEL (QE gpu_arch $QE_GPU_ARCH)"
echo "BLAS_LIBS: ${BLAS_LIBS:-<QE internal reference BLAS>}"
echo "LAPACK_LIBS: ${LAPACK_LIBS:-<QE internal reference LAPACK>}"
echo "REPLACE: $REPLACE"
echo "KEEP_FAILED_INSTALLS: $KEEP_FAILED_INSTALLS"
echo "==================================="
echo ""

# Derive the rocm modulefile token to (re-)load. Three sources, in
# decreasing order of authority: LOADEDMODULES (the only one that
# handles the therock-afar dual scheme), the ROCM_PATH basename, then
# rocm/${ROCM_VERSION} for a standalone invocation.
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
echo " Building Quantum ESPRESSO"
echo "============================"
echo ""

REQUIRED_MODULES=( "${ROCM_MODULE_NAME}" "${MPI_MODULE}" )
preflight_modules "${REQUIRED_MODULES[@]}" || exit $?

if [[ -z "${ROCM_PATH:-}" ]]; then
   echo "ROCm module ${ROCM_MODULE_NAME} is not setting the ROCM_PATH env variable, aborting..."
   exit 1
fi
export ROCM_PATH

# QE's configure identifies the Fortran compiler by running
# `$mpif90 --version` and matching "flang version" or "AMD AFAR". An
# MPI whose mpif90 wraps gfortran silently produces a CPU-only build
# with no offload, so check rather than discover that after the fact.
if ! command -v mpif90 >/dev/null 2>&1; then
   echo "MPI module ${MPI_MODULE} did not put mpif90 on PATH, aborting..."
   exit 1
fi
if [ "$(mpif90 --version 2>&1 | grep -cE "flang version|AMD AFAR" || true)" -eq 0 ]; then
   echo "ERROR: mpif90 does not wrap amdflang:" >&2
   mpif90 --version 2>&1 | head -2 >&2
   echo "       The OpenMP-offload port needs amdflang; pick an MPI built with it" >&2
   echo "       (on a site tree that is usually the _amdflang variant)." >&2
   exit 1
fi

echo "rocm:    ${ROCM_PATH} (${ROCM_MODULE_NAME})"
echo "flang:   $(mpif90 --version 2>&1 | head -1)"
echo "mpi:     $(dirname "$(dirname "$(command -v mpif90)")")"

# ── Source tree ──────────────────────────────────────────────────────
# QE builds IN-TREE, so the build dir is a copy of the checkout and a
# caller-supplied --source-path stays pristine for other variants.
_SOURCE_DIR_IS_TEMP=0
if [ -n "${SOURCE_PATH_INPUT}" ]; then
   SRC="${SOURCE_PATH_INPUT}"
   [ -f "${SRC}/configure" ] || { echo "ERROR: ${SRC} is not a QE checkout (no configure)" >&2; exit 1; }
   echo "quantum-espresso: seeding the build tree from the staged checkout ${SRC}"
else
   QE_SOURCE_ROOT=$(mktemp -d -t qe-src.XXXXXX)
   _SOURCE_DIR_IS_TEMP=1
   SRC="${QE_SOURCE_ROOT}/q-e-omp"
   git clone --quiet --branch "${QE_GIT_BRANCH}" "${QE_GIT_REPO}" "${SRC}"
   git -C "${SRC}" reset --hard "${QE_GIT_COMMIT}"
fi

# ── Build dir (an in-tree copy) ──────────────────────────────────────
if [ -n "${BUILD_PATH_INPUT}" ]; then
   QE_BUILD_DIR="${BUILD_PATH_INPUT}"
else
   QE_BUILD_DIR=$(mktemp -d -t qe-build.XXXXXX)/q-e-omp
   _BUILD_DIR_IS_TEMP=1
fi
if [ -d "${QE_BUILD_DIR}" ]; then
   echo "quantum-espresso: reusing the build tree in ${QE_BUILD_DIR} (resuming an interrupted build)"
else
   mkdir -p "$(dirname "${QE_BUILD_DIR}")"
   cp -a "${SRC}" "${QE_BUILD_DIR}"
fi
cd "${QE_BUILD_DIR}"

# ── GCC runtime symbols, without linking libgfortran ─────────────────
# An OpenBLAS compiled with gfortran leaves exactly two libgfortran
# references in its netlib LAPACK members: _gfortran_concat_string, from
# the character arguments in dhseqr/dormhr/sgesvd and friends, and
# _gfortran_etime. The obvious answer, adding -lgfortran, is WRONG here
# and fails silently: libgfortran also defines Fortran I/O entry points
# that flang's own statically linked runtime provides, and the dynamic
# library wins at run time. The visible symptom is that namelist input
# stops working -- `celldm(1) = 10.20` is ignored while scalars on the
# same line are read, iostat stays 0, and pw.x then dies in iosys with
# "invalid lattice parameters". Measured: the same binary built without
# -lgfortran reads celldm(1) = 10.2000, with it reads 0.0000, on both
# the AFAR 24.4.0 and site ROCm 10.1.0 compilers.
#
# Linking libgfortran statically would avoid the interposition, because
# the linker would extract only the members that resolve the two
# symbols, but RHEL 9 ships no libgfortran.a. So we supply the two
# entry points ourselves: concat_string reimplements libgfortran's
# runtime/string.c, and etime is a stub because only LAPACK's unused
# SECOND/DSECND timing helpers reference it.
QE_GF_SHIM=""
if [ "${QE_NEEDS_GF_SHIM}" = "1" ]; then
   cat > "${QE_BUILD_DIR}/gfortran_shim.c" <<'SHIM'
#include <string.h>
#include <stddef.h>

/* Fortran character assignment: copy s1 then s2 into dest, truncating at
 * destlen and blank-padding the remainder. gfc_charlen_type is ptrdiff_t
 * on this target. Mirrors libgfortran runtime/string.c. */
void _gfortran_concat_string (ptrdiff_t destlen, char *dest,
                              ptrdiff_t len1, const char *s1,
                              ptrdiff_t len2, const char *s2)
{
   if (len1 >= destlen) { memcpy (dest, s1, (size_t) destlen); return; }
   memcpy (dest, s1, (size_t) len1);
   dest += len1; destlen -= len1;
   if (len2 >= destlen) { memcpy (dest, s2, (size_t) destlen); return; }
   memcpy (dest, s2, (size_t) len2);
   memset (dest + len2, ' ', (size_t) (destlen - len2));
}

/* Referenced only by LAPACK's SECOND/DSECND, which QE does not call.
 * Deliberately does not touch the array descriptor, whose layout is a
 * libgfortran internal. */
float _gfortran_etime (void *t) { (void) t; return 0.0f; }
SHIM
   # An ARCHIVE, not a bare object. These flags land on both BLAS_LIBS and
   # LAPACK_LIBS, and upflib links its tools with `$(LAPACK_LIBS)
   # $(BLAS_LIBS)`, so the shim appears on the link line twice. A plain .o
   # is always included and the second copy is a duplicate-symbol error;
   # an archive member is pulled in only to resolve an undefined symbol,
   # so naming it twice is harmless.
   QE_GF_SHIM="${QE_BUILD_DIR}/libgfshim.a"
   ${CC:-amdclang} -O2 -fPIC -c "${QE_BUILD_DIR}/gfortran_shim.c" \
      -o "${QE_BUILD_DIR}/gfortran_shim.o" ||
      { echo "ERROR: could not compile the libgfortran shim" >&2; exit 1; }
   rm -f "${QE_GF_SHIM}"
   ar rcs "${QE_GF_SHIM}" "${QE_BUILD_DIR}/gfortran_shim.o" ||
      { echo "ERROR: could not archive the libgfortran shim" >&2; exit 1; }
   echo "quantum-espresso: built ${QE_GF_SHIM} to supply _gfortran_concat_string and _gfortran_etime without libgfortran"
fi

# These go on BLAS_LIBS and LAPACK_LIBS, not only on LD_LIBS, because QE
# does not use LD_LIBS everywhere: upflib links its three standalone
# tools as `$(LD) $(LDFLAGS) -o $@ ... $(LAPACK_LIBS) $(BLAS_LIBS)` with
# no LD_LIBS at all, so an LD_LIBS-only fix leaves virtual_v2.x,
# upfconv.x and casino2upf.x failing while pw.x links. Repeating them is
# harmless.
_qe_extra=""
[ -n "${QE_GCC_LIBDIR}" ] && [ -d "${QE_GCC_LIBDIR}" ] && _qe_extra="-L${QE_GCC_LIBDIR}"
[ -n "${QE_GF_SHIM}" ] && _qe_extra="${_qe_extra:+${_qe_extra} }${QE_GF_SHIM}"
if [ -n "${_qe_extra}" ]; then
   echo "quantum-espresso: appending '${_qe_extra}' to BLAS_LIBS, LAPACK_LIBS and LD_LIBS"
   LD_LIBS="${_qe_extra}${LD_LIBS:+ ${LD_LIBS}}"
   [ -n "${BLAS_LIBS}" ]   && BLAS_LIBS="${BLAS_LIBS} ${_qe_extra}"
   [ -n "${LAPACK_LIBS}" ] && LAPACK_LIBS="${LAPACK_LIBS} ${_qe_extra}"
fi
unset _qe_extra

# ── Configure ────────────────────────────────────────────────────────
# Flag spellings follow this branch's configure, NOT the AMD slide deck
# (which writes --with-gpu-arch and --with-omp-many-fft with hyphens):
#   --with-gpu=openmp        selects the OpenMP-offload path (with_gpu=2)
#   --enable-omp_mpi_gpu     GPU-aware MPI under that path
#   --with-omp_many_fft=yes  batched/streamed FFTs
#   --with-gpu_arch=<gfx>    HIP target
# --enable-openmp is NOT implied by --with-gpu=openmp: configure
# defaults use_openmp=0, so without it the offload build has no host
# threading at all.
#
# A make.inc left by an earlier slice is reusable only if it was
# configured exactly the same way. Re-running configure regenerates
# make.inc but leaves the object files, so a corrected link line costs
# one configure rather than a whole rebuild.
#
# The comparison is against the WHOLE configure argument list, recorded
# in a stamp file, rather than against a few variables read back out of
# make.inc. Checking a hand-picked subset is how a corrected BLAS_LIBS
# once slipped through: LD_LIBS still matched, the resume path declared
# make.inc current, and the build relinked with the stale settings.
CONFIGURE_ARGS=(
   "ARCH=amdflang"
   "--prefix=${INSTALL_PATH}"
   "--enable-parallel"
   "--enable-openmp"
   "--with-gpu=openmp"
   "--enable-omp_mpi_gpu"
   "--with-rocm=${ROCM_PATH}"
   "--with-omp_many_fft=yes"
   "--with-gpu_arch=${QE_GPU_ARCH}"
)
[ -n "${BLAS_LIBS}" ]   && CONFIGURE_ARGS+=("BLAS_LIBS=${BLAS_LIBS}")
[ -n "${LAPACK_LIBS}" ] && CONFIGURE_ARGS+=("LAPACK_LIBS=${LAPACK_LIBS}")
[ -n "${LD_LIBS}" ]     && CONFIGURE_ARGS+=("LD_LIBS=${LD_LIBS}")

_qe_stamp="${QE_BUILD_DIR}/.qe-configure-args"
_qe_reconfigure=1
if [ -f "${QE_BUILD_DIR}/make.inc" ] && [ -f "${_qe_stamp}" ] \
   && [ "$(cat "${_qe_stamp}")" = "${CONFIGURE_ARGS[*]}" ]; then
   echo "quantum-espresso: make.inc matches the intended configure; skipping it (resuming an interrupted build)"
   _qe_reconfigure=0
elif [ -f "${QE_BUILD_DIR}/make.inc" ]; then
   echo "quantum-espresso: configure arguments changed since make.inc was written; re-running configure"
   echo "  was: $(cat "${_qe_stamp}" 2>/dev/null || echo '<no stamp from an older run>')"
   echo "  now: ${CONFIGURE_ARGS[*]}"
fi

if [ "${_qe_reconfigure}" = "1" ]; then
   echo "quantum-espresso: ./configure ${CONFIGURE_ARGS[*]}"
   ./configure "${CONFIGURE_ARGS[@]}"
   printf '%s' "${CONFIGURE_ARGS[*]}" > "${_qe_stamp}"
fi
unset _qe_reconfigure _qe_stamp

# ── Build + install ──────────────────────────────────────────────────
# make is naturally resumable, which is what makes a walltime-capped
# queue survivable: re-running this script picks up the remaining
# objects rather than starting over.
make -j "$(nproc)" ${QE_TARGETS}

${SUDO} mkdir -p "${INSTALL_PATH}"
# QE's install target copies bin/* to $(PREFIX)/bin and nothing else.
${SUDO} make install PREFIX="${INSTALL_PATH}"

# Pseudopotentials live in the source tree and QE looks for them
# through ESPRESSO_PSEUDO, which the modulefile sets.
if [ -d "${QE_BUILD_DIR}/pseudo" ]; then
   ${SUDO} mkdir -p "${INSTALL_PATH}/pseudo"
   ${SUDO} cp -a "${QE_BUILD_DIR}/pseudo/." "${INSTALL_PATH}/pseudo/"
fi

if [[ "${USER}" != "root" ]] && [ -n "${SUDO}" ]; then
   ${SUDO} find "${INSTALL_PATH}" -type f -execdir chown root:root "{}" +
fi
if [[ "${USER}" != "root" ]]; then
   ${SUDO} chmod -R go-w "${INSTALL_PATH}"
fi

echo "quantum-espresso: installed binaries:"
ls -1 "${INSTALL_PATH}/bin"

# Tolerate unloads under `set -e`: some module managers leave a no-op
# dependency state where these return non-zero, and that must not demote
# a successful build to FAILED at the very last step.
module unload "${MPI_MODULE}"       2>/dev/null || true
module unload "${ROCM_MODULE_NAME}" 2>/dev/null || true

# Create a module file for quantum-espresso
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
# script has cd'd into the build tree.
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

# ROCm prereq: accept rocm-new/<ver> OR rocm/<ver>. Mirrors elpa/lammps.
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

# SDMA workaround: "auto" turns it on for an AFAR drop newer than
# 23.2.1, which is where the slow large-chunk H2D transfers were
# reported. A non-AFAR SDK and the older drops leave it off.
if [ "${SDMA_WORKAROUND}" = "auto" ]; then
   SDMA_WORKAROUND=0
   case "${ROCM_MODULE_NAME}${ROCM_PATH}" in
      *afar*)
         _drop=$(echo "${_RPV}" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
         if [ -n "${_drop}" ] && \
            [ "$(printf '%s\n%s\n' "23.2.1" "${_drop}" | sort -V | tail -1)" = "${_drop}" ] && \
            [ "${_drop}" != "23.2.1" ]; then
            SDMA_WORKAROUND=1
         fi
         unset _drop
         ;;
   esac
   echo "quantum-espresso: --sdma-workaround auto resolved to ${SDMA_WORKAROUND}"
fi
unset _RPV

# ── Modulefile flavor: Lua (Lmod) vs Tcl (classic Environment Modules) ─
if [ -n "${LMOD_VERSION:-}${LMOD_CMD:-}${LMOD_DIR:-}" ]; then
   _QE_MODFILE="${MODULE_PATH}/${QE_VERSION}.lua"; _QE_MODFLAVOR="lua"
else
   _QE_MODFILE="${MODULE_PATH}/${QE_VERSION}"; _QE_MODFLAVOR="tcl"
fi
echo "quantum-espresso: modulefile flavor = ${_QE_MODFLAVOR} (${_QE_MODFILE})"

# The two OMPX/LIBOMPTARGET settings are not tuning knobs: without the
# first, offloaded runs can hang in AQL submission.
if [ "${_QE_MODFLAVOR}" = "lua" ]; then
{
cat <<-EOF
	whatis("Quantum ESPRESSO ${QE_VERSION} - plane-wave DFT, OpenMP-offload build for ${QE_GPU_ARCH}")
	whatis("Source: ${QE_GIT_REPO} (branch ${QE_GIT_BRANCH}, commit ${QE_GIT_COMMIT:0:12})")
	whatis("Targets built: ${QE_TARGETS}")
	whatis("Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})")

	local base = "${INSTALL_PATH}"

	${ROCM_PREREQ_LUA}
	load("${MPI_MODULE}")
	setenv("QE_PATH", base)
	setenv("QE_DIR",  base)
	setenv("QE_ROOT", base)
	setenv("QE_HOME", base)
	setenv("ESPRESSO_PSEUDO", pathJoin(base, "pseudo"))
	setenv("HSA_XNACK", "1")
	setenv("OMPX_FORCE_SYNC_REGIONS", "1")
	prepend_path("PATH", pathJoin(base, "bin"))
EOF
if [ "${SDMA_WORKAROUND}" = "1" ]; then
   echo 'setenv("LIBOMPTARGET_AMDGPU_USE_MULTIPLE_SDMA_ENGINES", "false")'
fi
} | ${PKG_SUDO_MOD} tee ${_QE_MODFILE}
else
{
cat <<EOF
#%Module1.0
module-whatis "Quantum ESPRESSO ${QE_VERSION} - plane-wave DFT, OpenMP-offload build for ${QE_GPU_ARCH}"
module-whatis "Source: ${QE_GIT_REPO} (branch ${QE_GIT_BRANCH}, commit ${QE_GIT_COMMIT:0:12})"
module-whatis "Targets built: ${QE_TARGETS}"
module-whatis "Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})"

set base "${INSTALL_PATH}"

prereq ${ROCM_PREREQ_TCL}
if { ![ is-loaded ${MPI_MODULE} ] } { module load ${MPI_MODULE} }
setenv QE_PATH \$base
setenv QE_DIR  \$base
setenv QE_ROOT \$base
setenv QE_HOME \$base
setenv ESPRESSO_PSEUDO \$base/pseudo
setenv HSA_XNACK 1
setenv OMPX_FORCE_SYNC_REGIONS 1
prepend-path PATH \$base/bin
EOF
if [ "${SDMA_WORKAROUND}" = "1" ]; then
   echo 'setenv LIBOMPTARGET_AMDGPU_USE_MULTIPLE_SDMA_ENGINES false'
fi
} | ${PKG_SUDO_MOD} tee ${_QE_MODFILE}
fi
unset _QE_MODFILE _QE_MODFLAVOR
