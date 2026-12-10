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

# ── JAX version / ROCm pairing + PyPI popularity ─────────────────────
# Default JAX line this script selects per ROCm major + Python version.
# The "JAX_VERSION policy gate" block further down is the source of
# truth; --jax-version always overrides it. "PyPI share" is the
# version's fraction of jax PyPI downloads over the trailing 90 days
# (CI traffic included; pepy.tech, ~Nov 2026) -- a rough popularity
# proxy, not distinct users.
#
#   JAX     PyPI share   ROCm pairing (default; Python)
#   ------  -----------  ------------------------------------------
#   0.11.2    6.2%       ROCm >= 10, Python >= 3.12   <- current default
#   0.11.1    9.9%
#   0.11.0    5.9%
#   0.10.2    7.7%       ROCm >= 10, Python == 3.11
#   0.10.1    7.1%
#   0.8.0    <4.8%       ROCm 7-9,   Python >= 3.11   (JAX_VERSION default below)
#   0.7.1     6.9%
#   0.6.2     7.5%
#   0.6.0    <4.8%       ROCm 7-9,   Python == 3.10
#   0.5.0    <4.8%       ROCm 6.x,   Python == 3.10
#

# Capture this script's absolute path BEFORE any cd, so the inline
# git-provenance block lower down can resolve the script in the repo
# even after the build has cd'd into a temp dir. (BASH_SOURCE[0] is
# whatever path was used to invoke the script -- often relative when
# called from main_setup.sh -- so we absolutize it once, here.)
LEAF_SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P)/$(basename "${BASH_SOURCE[0]}")"

# Variables controlling setup process
ROCM_VERSION=7.2.0
BUILD_JAX=0
MODULE_PATH=/etc/lmod/modules/ROCmPlus-AI/jax
AMDGPU_GFXMODEL_INPUT=""
JAX_VERSION=8.0
# Tracked separately so the post-arg-parsing policy block (search
# "JAX policy gate") can tell "user passed --jax-version" from "we
# fell through to the default", and only override the default when
# the user has not asked for a specific version.
JAX_VERSION_USER_SET=0
# Versioned install dirs: /opt/rocmplus-X/jax-v0.${JAX_VERSION},
# /opt/rocmplus-X/jaxlib-v0.${JAX_VERSION}. Modulefile is
# 0.${JAX_VERSION}.lua so the version naming matches across all three.
JAX_PATH=/opt/rocmplus-${ROCM_VERSION}/jax-v0.${JAX_VERSION}
JAX_PATH_INPUT=""
JAXLIB_PATH=/opt/rocmplus-${ROCM_VERSION}/jaxlib-v0.${JAX_VERSION}
JAXLIB_PATH_INPUT=""
# --install-path: parent dir; the script appends both
# jax-v0.${JAX_VERSION} and jaxlib-v0.${JAX_VERSION} itself (after the
# JAX policy gate has finalized JAX_VERSION). Used by main_setup.sh so
# the orchestrator never has to know the version (which is itself ROCm-
# aware here). Per-component --jax-install-path-no-version / --jaxlib-install-path-no-version
# (full leaf dirs) still win when set.
ROCMPLUS_PATH_INPUT=""
PATCHELF_VERSION=0.18.0
# jax is multi-component (jax + jaxlib both written by this script).
# Like openmpi_setup.sh's --replace-xpmem/--replace-ucx pattern:
#   --replace-jax     removes jax + 0.${JAX_VERSION}.lua
#   --replace-jaxlib  removes jaxlib (no separate modulefile of its own;
#                     the jax modulefile prepends both into PYTHONPATH)
# --replace is a convenience alias that flips both on and is what
# main_setup.sh threads through from --replace-existing.
# --keep-failed-installs 1: skip EXIT-trap fail-cleanup. See hypre_setup.sh.
REPLACE=0
REPLACE_JAX=0
REPLACE_JAXLIB=0
KEEP_FAILED_INSTALLS=0

SUDO="sudo"
DEB_FRONTEND="DEBIAN_FRONTEND=noninteractive"

if [  -f /.singularity.d/Singularity ]; then
   SUDO=""
   DEB_FRONTEND=""
fi

DISTRO=`cat /etc/os-release | grep '^NAME' | sed -e 's/NAME="//' -e 's/"$//' | tr '[:upper:]' '[:lower:]' `
DISTRO_VERSION=`cat /etc/os-release | grep '^VERSION_ID' | sed -e 's/VERSION_ID="//' -e 's/"$//' | tr '[:upper:]' '[:lower:]' `
# Compatibility-driven JAX_VERSION / BUILD_JAX selection lives in the
# "JAX policy gate" block AFTER arg parsing (so we have the final
# ROCM_VERSION + a flag indicating whether the user passed
# --jax-version). The earlier per-distro fixup that lived here used
# to force JAX_VERSION=6.0 on Ubuntu 22.04, but 6.0 is not in the
# upstream ROCm/JAX compatibility matrix at all (job 8063 audit) so
# every 22.04 build wedged on the Python-3.10 check; that fixup has
# been removed in favor of the policy gate further down.

usage()
{
   echo "Usage:"
   echo "  WARNING: when specifying --jax-install-path-no-version, --jaxlib-install-path-no-version, and --module-path, the directories have to already exist because the script checks for write permissions"
   echo "--amdgpu-gfxmodel [ AMDGPU-GFXMODEL ] default autodetected, specify as a comma separated list"
   echo "--build-jax [ BUILD_JAX ] set to 1 to build jax default is 0"
   echo "--jax-version [ JAX_VERSION ] version of JAX, XLA, and JAXLIB, default is $JAX_VERSION"
   echo "--jax-install-path-no-version [ JAX_PATH ] directory where JAX will be installed, default is $JAX_PATH"
   echo "--jaxlib-install-path-no-version [ JAXLIB_PATH ] directory where JAX will be installed, default is $JAXLIB_PATH"
   echo "--install-path [ ROCMPLUS_PATH_INPUT ] parent dir; if set, fills both component install paths from \${ROCMPLUS_PATH}/{jax,jaxlib}-v0.\${JAX_VERSION}"
   echo "--help: this usage information"
   echo "--module-path [ MODULE_PATH ] default $MODULE_PATH"
   echo "--rocm-version [ ROCM_VERSION ] default $ROCM_VERSION"
   echo "--replace [ 0|1 ] convenience: same as --replace-jax 1 --replace-jaxlib 1, default $REPLACE"
   echo "--replace-jax [ 0|1 ] remove prior jax install + modulefile before building, default $REPLACE_JAX"
   echo "--replace-jaxlib [ 0|1 ] remove prior jaxlib install before building, default $REPLACE_JAXLIB"
   echo "--keep-failed-installs [ 0|1 ] skip EXIT-trap cleanup of partial installs on failure, default $KEEP_FAILED_INSTALLS"
   echo "--help: print this usage information"
}

# true when dotted version $1 >= $2 (sort -V: a non-numeric prefix such as
# therock- sorts after digits, so therock-7.13.0 counts as >= 7.0)
_jax_ver_ge() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$2" ]; }

# JAX lines whose ROCm GPU support ships as separate jax_rocm*_plugin wheels.
# The separate rocm-jax plugin was deprecated for JAX 0.10.0 onwards (ROCm GPU
# support ships in the upstream pip wheels from 0.10.1), so 0.10+ is NOT a
# plugin-wheel line and must not be gated on a jax_rocm*_plugin dir.
_jax_uses_plugin_wheels() {
   [[ ${JAX_VERSION} == 5.0 || ${JAX_VERSION} == 6.0 ]] && return 0
   _jax_ver_ge "0.${JAX_VERSION}" 0.7.1 && ! _jax_ver_ge "0.${JAX_VERSION}" 0.10
}

# prints "sudo" unless the caller can already write $1 (or its nearest
# existing ancestor), so user-writable prefixes build without sudo
_jax_sudo_for() {
   local _d=$1
   local _t
   while [ ! -e "${_d}" ] && [ "${_d}" != "/" ]; do _d=$(dirname "${_d}"); done
   # probe with a real write: on the compute nodes' NFS mount `[ -w ]` reports
   # root-owned 0755 dirs as writable although mkdir there fails with EACCES
   if [ "${EUID:-$(id -u)}" -eq 0 ] || { _t=$(mktemp -d -p "${_d}" .jax_wtest.XXXXXX 2>/dev/null) && rmdir "${_t}"; }; then echo ""; else echo "sudo"; fi
}

compat_info()
{
   echo " List of compatible versions according to https://github.com/ROCm/jax/releases and https://github.com/ROCm/rocm-jax: "
   echo " JAX version 11.x --> ROCm version 7.0.0 or higher and Python 3.12 or higher "
   echo " JAX version 10.x --> ROCm version 7.0.0 or higher and Python 3.11 or higher "
   echo " JAX version 7.1 to 9.x --> ROCm version 7.0.0 or higher and Python higher than 3.10 "
   echo "   (requires rocm-jaxlib-v0.X.Y branches in ROCm/xla, ROCm/jax and ROCm/rocm-jax; e.g. 8.1 has no ROCm/xla branch) "
   echo " JAX version 6.0 --> ROCm version 7.0.0 or higher and Python 3.10 supported (transition release) "
   echo " JAX version 5.0 --> ROCm versions 6.0.3, 6.2.4 and 6.3.1 "
   echo " JAX version 4.35 --> ROCm versions 6.0.3, 6.1.3 and 6.2.4 "
   echo " JAX version 4.34 --> ROCm versions 6.0.3, 6.1.3 and 6.2.3 "
   echo " JAX version 4.33 --> ROCm versions 6.0.3, 6.1.3 and 6.2.3 "
   echo " JAX version 4.31 --> ROCm versions 6.0.3, 6.1.3 and 6.2.3 "
   echo " JAX version 4.30 --> ROCm versions 6.1.1, 6.0.2 "
   echo " ... see https://github.com/ROCm/jax/releases for full list ... "
   echo " NOTE: ROCm versions not listed in the compatibility matrix might still work! "
   echo " For instance, ROCm 6.4.0 can be selected in this script with JAX version 5.0 and 4.35 "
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
          AMDGPU_GFXMODEL_INPUT=${1}
	  reset-last
          ;;
      "--build-jax")
          shift
          BUILD_JAX=${1}
	  reset-last
          ;;
      "--jax-version")
          shift
          JAX_VERSION=${1}
          JAX_VERSION_USER_SET=1
	  reset-last
          ;;
      "--jax-install-path-no-version")
          shift
          JAX_PATH_INPUT=${1}
	  reset-last
          ;;
      "--jaxlib-install-path-no-version")
          shift
          JAXLIB_PATH_INPUT=${1}
	  reset-last
          ;;
      "--install-path")
          shift
          ROCMPLUS_PATH_INPUT=${1}
	  reset-last
          ;;
      "--help")
          usage
          compat_info
          ;;
      "--module-path")
          shift
          MODULE_PATH=${1}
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
      "--replace-jax")
          shift
          REPLACE_JAX=${1}
          reset-last
          ;;
      "--replace-jaxlib")
          shift
          REPLACE_JAXLIB=${1}
          reset-last
          ;;
      "--keep-failed-installs")
          shift
          KEEP_FAILED_INSTALLS=${1}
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

# 1 = policy gate below blocked a requested build (for jax.SKIPPED / inventory 'N').
JAX_POLICY_SKIP=0

# ── JAX policy gate ──────────────────────────────────────────────────
# Compatibility table (per upstream ROCm/JAX release notes, also
# echoed by compat_info() further down):
#   JAX 8.0  -- ROCm >= 7.0,  Python > 3.10 (i.e. 3.11+)
#   JAX 7.1  -- ROCm >= 7.0,  Python > 3.10
#   JAX 6.0  -- ROCm >= 7.0,  Python 3.10 wheels ship (cp310, jax_rocm7_*
#                              plugin) -- the transition release that
#                              bridges the ROCm 7 ABI to Python 3.10.
#   JAX 5.0  -- ROCm 6.0.3 / 6.2.4 / 6.3.1, Python 3.10 supported
#   (older JAX lines drop further into the 6.x series.)
#
# Two facts force the policy here:
#   1. Ubuntu 22.04 ships Python 3.10 as system python; this driver
#      auto-detects PYTHON_VERSION=3.10 (bare_system/main_setup.sh).
#      JAX 7.1 / 8.0 drop Python 3.10 support, so the default 8.0
#      cannot be used on 22.04. (Job 8063: 9 s bail at the "Python
#      3.10 is not supported from JAX 7.1" check.) JAX 6.0 IS still
#      buildable on ROCm 7.x + Python 3.10 -- it ships cp310 wheels
#      and the jax_rocm7_* plugin -- so we downshift to it instead
#      of skipping entirely (as the prior policy did).
#   2. JAX 6.0 requires ROCm 7.x; on ROCm 6.x JAX 5.0 is still the
#      newest line that supports Python 3.10.
#
# Resulting policy (applied AFTER arg parsing so user CLI overrides
# can defeat it deliberately):
#   * ROCm major >= 7  AND  Ubuntu 22.04  AND  user did NOT pass
#     --jax-version  ->  default JAX_VERSION to 6.0 (the transition
#       release that supports both ROCm 7 ABI and Python 3.10).
#   * ROCm major == 6  AND  user did NOT pass --jax-version  ->
#       default JAX_VERSION to 5.0 (the newest line that supports
#       both ROCm 6.x and Python 3.10).
#
# Operator escape hatches:
#   * To force-attempt JAX 7.1/8.0 on Ubuntu 22.04 anyway, pass
#     --jax-version 8.0 (or 7.1). JAX_VERSION_USER_SET will keep
#     that override intact; the inner Python-3.10 gate inside the
#     7.1/8.0 build branch will then fail fast via compat_info()
#     so the failure is cheap and legible instead of opaque.
#   * To use a non-5.0 JAX line on ROCm 6.x, pass --jax-version X.Y
#     and JAX_VERSION_USER_SET will keep that override intact.
# ── Ensure a JAX-capable Python, preferring Cray-python ──────────────
# The JAX_VERSION policy below is keyed on the *effective* Python
# version (MAJOR.MINOR of the python3 that will actually drive
# build/build.py and the final pip install), NOT on the distro. The
# old gate keyed on Ubuntu 22.04 and silently mis-fired on RHEL9/Cray,
# where the system python is 3.9 -- too old for ANY ROCm-7 JAX line and
# the direct cause of the job-8354 failure ("Specified python version:
# 3.9 ... available: 3.11, 3.12, 3.13, 3.14").
#
# Preferred remedy on a Cray: load a cray-python module that provides
# Python >= 3.11 (e.g. cray-python/3.11.7, cray-python/3.12.12). That
# lets us keep the newest JAX line (8.0). We only do this when the
# current python3 is < 3.11 so we never perturb an already-adequate
# interpreter. If no such module exists (non-Cray host), we fall
# through to selecting an older JAX line that matches the python we
# have (see policy gate below).
_jax_pymajor() { python3 -c 'import sys; print(sys.version_info.major)' 2>/dev/null || echo 0; }
_jax_pyminor() { python3 -c 'import sys; print(sys.version_info.minor)' 2>/dev/null || echo 0; }
PYMAJOR=$(_jax_pymajor); PYMINOR=$(_jax_pyminor)
echo "jax: system python3 is ${PYMAJOR}.${PYMINOR} ($(command -v python3 2>/dev/null))"
if { [ "${PYMAJOR}" -lt 3 ] || { [ "${PYMAJOR}" -eq 3 ] && [ "${PYMINOR}" -lt 11 ]; }; } 2>/dev/null; then
   echo "jax: python3 < 3.11; looking for a cray-python >= 3.11 module ..."
   # Pick the newest cray-python whose version is >= 3.11.
   # Split on any whitespace so this works with both terse (`-t`, one
   # module per line) and verbose (`cray-python/3.11.7  cray-python/...`)
   # `module avail` output, on Lmod or environment-modules.
   _cray_py_mod=$(module -t avail cray-python 2>&1 \
                    | tr '[:space:]' '\n' | sed 's/(default)//' \
                    | grep -E '^cray-python/3\.(1[1-9]|[2-9][0-9])(\.|$)' \
                    | sort -V | tail -1)
   if [ -n "${_cray_py_mod}" ]; then
      echo "jax: loading ${_cray_py_mod} to satisfy the JAX >= 3.11 Python requirement"
      module load "${_cray_py_mod}" 2>&1 || echo "jax: WARNING: 'module load ${_cray_py_mod}' failed"
      PYMAJOR=$(_jax_pymajor); PYMINOR=$(_jax_pyminor)
      echo "jax: python3 is now ${PYMAJOR}.${PYMINOR} ($(command -v python3 2>/dev/null))"
   else
      echo "jax: no cray-python >= 3.11 module available; will select an older JAX line if the python allows it."
   fi
fi
# Persist the cray-python module (if one had to be loaded) so the emitted
# modulefile re-loads the SAME >=3.11 interpreter that jaxlib's C-extensions
# were built against. Without it, `import jax` fails at runtime with an
# undefined-symbol ABI error (e.g. PyObject_Vectorcall) whenever the node's
# default python3 (3.9 on this RHEL 9 Cray) differs from the build python.
JAX_RUNTIME_PYTHON_MODULE="${_cray_py_mod:-}"
unset -f _jax_pymajor _jax_pyminor

# ── JAX_VERSION policy gate (python-version-keyed) ───────────────────
# Only applies when the operator did NOT pass --jax-version (that
# override always wins; see JAX_VERSION_USER_SET). Compatibility:
#   ROCm >= 10 + py >= 3.12  ->  JAX 11.2 (current supported line; ROCm GPU
#                                support ships in pip wheels, not the
#                                deprecated rocm-jax plugin)
#   ROCm >= 10 + py == 3.11  ->  JAX 10.2 (newest line still supporting 3.11)
#   ROCm 7-9  + py >= 3.11   ->  keep default JAX 8.0
#   ROCm 7-9  + py == 3.10   ->  JAX 6.0 (transition line, cp310 wheels)
#   py < 3.10 (ROCm 7+)      ->  no supported JAX line; mark not-buildable
#   ROCm 6.x                 ->  JAX 5.0 (newest line for ROCm 6.x + py3.10)
ROCM_MAJOR=${ROCM_VERSION%%.*}
if [ "${JAX_VERSION_USER_SET}" = "0" ]; then
   if [ "${ROCM_MAJOR}" -ge 10 ] 2>/dev/null; then
      if [ "${PYMAJOR}" -eq 3 ] && [ "${PYMINOR}" -ge 12 ] 2>/dev/null; then
         echo "[jax policy] ROCm ${ROCM_VERSION} (>= 10) + python ${PYMAJOR}.${PYMINOR} (>= 3.12):"
         echo "             defaulting JAX_VERSION to 11.2 (current supported line; ROCm GPU"
         echo "             support ships in the pip wheels, not the deprecated rocm-jax plugin)."
         echo "             Override with --jax-version X.Y for a different line."
         JAX_VERSION=11.2
      elif [ "${PYMAJOR}" -eq 3 ] && [ "${PYMINOR}" -eq 11 ] 2>/dev/null; then
         echo "[jax policy] ROCm ${ROCM_VERSION} (>= 10) + python 3.11: JAX 0.11 needs 3.12;"
         echo "             defaulting JAX_VERSION to 10.2 (newest line still supporting 3.11)."
         echo "             Override with --jax-version X.Y for a different line."
         JAX_VERSION=10.2
      else
         echo "[jax policy] python ${PYMAJOR}.${PYMINOR} is too old for the ROCm >= 10 JAX lines"
         echo "             (JAX 0.11 needs 3.12, JAX 0.10 needs 3.11) and no cray-python"
         echo "             >= 3.12 module was found: marking jax NOT buildable on this stack."
         echo "             Fixes: load/install Python >= 3.12 (cray-python)."
         JAX_POLICY_SKIP=1
         BUILD_JAX=0
      fi
   elif [ "${ROCM_MAJOR}" -ge 7 ] 2>/dev/null; then
      if [ "${PYMAJOR}" -eq 3 ] && [ "${PYMINOR}" -ge 11 ] 2>/dev/null; then
         echo "[jax policy] python ${PYMAJOR}.${PYMINOR} (>= 3.11) on ROCm ${ROCM_VERSION}: keeping JAX ${JAX_VERSION}."
      elif [ "${PYMAJOR}" -eq 3 ] && [ "${PYMINOR}" -eq 10 ] 2>/dev/null; then
         echo "[jax policy] python 3.10 on ROCm ${ROCM_VERSION}: JAX 7.1/8.0 dropped 3.10;"
         echo "             defaulting JAX_VERSION to 6.0 (transition release, cp310 wheels)."
         echo "             Override with --jax-version X.Y for a different line."
         JAX_VERSION=6.0
      else
         echo "[jax policy] python ${PYMAJOR}.${PYMINOR} is too old for any ROCm-7 JAX line"
         echo "             (JAX 6.0 needs 3.10, JAX 7.1/8.0 need >= 3.11) and no cray-python"
         echo "             >= 3.11 module was found: marking jax NOT buildable on this stack."
         echo "             Fixes: load/install Python >= 3.11 (cray-python) or use ROCm 6.x."
         JAX_POLICY_SKIP=1
         BUILD_JAX=0
      fi
   elif [ "${ROCM_MAJOR}" = "6" ]; then
      echo "[jax policy] ROCm ${ROCM_VERSION} (6.x): defaulting JAX_VERSION to 5.0"
      echo "             (the newest line that supports both ROCm 6.x and Python 3.10)."
      echo "             Override with --jax-version X.Y if you want a different line."
      JAX_VERSION=5.0
   fi
fi
unset ROCM_MAJOR

if [ "${JAX_PATH_INPUT}" != "" ]; then
   JAX_PATH=${JAX_PATH_INPUT}
elif [ "${ROCMPLUS_PATH_INPUT}" != "" ]; then
   # Orchestrator-friendly: caller passes the rocmplus parent dir;
   # this script appends jax-v0.${JAX_VERSION} from the (now
   # policy-gate-resolved) JAX_VERSION.
   JAX_PATH=${ROCMPLUS_PATH_INPUT}/jax-v0.${JAX_VERSION}
else
   # override jax path in case ROCM_VERSION or JAX_VERSION has been supplied as input
   JAX_PATH=/opt/rocmplus-${ROCM_VERSION}/jax-v0.${JAX_VERSION}
fi

if [ "${JAXLIB_PATH_INPUT}" != "" ]; then
   JAXLIB_PATH=${JAXLIB_PATH_INPUT}
elif [ "${ROCMPLUS_PATH_INPUT}" != "" ]; then
   # Same as JAX_PATH above but for the jaxlib companion.
   JAXLIB_PATH=${ROCMPLUS_PATH_INPUT}/jaxlib-v0.${JAX_VERSION}
else
   # override jaxlib path in case ROCM_VERSION or JAX_VERSION has been supplied as input
   JAXLIB_PATH=/opt/rocmplus-${ROCM_VERSION}/jaxlib-v0.${JAX_VERSION}
fi

if [ -n "${SUDO}" ] && [ -z "$(_jax_sudo_for "${JAX_PATH}")" ] && [ -z "$(_jax_sudo_for "${JAXLIB_PATH}")" ]; then
   SUDO=""
fi

# Sibling markers for bare_system/inventory_packages.py ('N' = not buildable on
# this stack), mirroring pytorch.SKIPPED / ftorch.SKIPPED.
_jax_write_policy_skip_markers() {
   local _root _line
   _root="$(dirname "${JAX_PATH}")"
   ${SUDO} mkdir -p "${_root}" 2>/dev/null || true
   if [ ! -d "${_root}" ]; then
      echo "jax: could not create skip-marker dir ${_root}" >&2
      return 0
   fi
   _line="ROCm ${ROCM_VERSION} on ${DISTRO} ${DISTRO_VERSION}: JAX lines for ROCm 7+ need Python 3.10+ (3.11+ from JAX 7.1); this stack uses Python ${PYMAJOR}.${PYMINOR}. Not buildable without upgrading Python or using ROCm 6.x with JAX 5.0."
   for _pkg in jax jaxlib; do
      ${SUDO} tee "${_root}/${_pkg}.SKIPPED" >/dev/null 2>/dev/null <<MARKER_EOF || true
SKIPPED package: ${_pkg} (jax driver also governs jaxlib)
ROCm version:    ${ROCM_VERSION}
Distro:          ${DISTRO} ${DISTRO_VERSION}
JAX line:        ${JAX_VERSION} (see jax_setup.sh policy gate)
Date:            $(date -u +%Y-%m-%dT%H:%M:%SZ)
Setup script:    jax_setup.sh (ROCm 7+ vs Python 3.10 policy)
Reason:          ${_line}
MARKER_EOF
   done
   unset _pkg _line
}

# ── --replace + EXIT trap (see hypre_setup.sh for design) ────────────
# Modulefile name is 0.${JAX_VERSION}.lua to match the
# `tee ${MODULE_PATH}/0.${JAX_VERSION}.lua` write below.
# ── BUILD_JAX=0 short-circuit: operator opt-out (see hypre_setup.sh) ─
NOOP_RC=43
if [ "${BUILD_JAX}" = "0" ]; then
   if [ "${JAX_POLICY_SKIP}" = "1" ]; then
      _jax_write_policy_skip_markers
      echo "[jax BUILD_JAX=0] policy skip: ROCm 7+ on Ubuntu 22.04 requires Python 3.11+ for JAX; wrote jax.SKIPPED + jaxlib.SKIPPED under $(dirname "${JAX_PATH}")."
   else
      echo "[jax BUILD_JAX=0] operator opt-out; skipping (no jax build, no jaxlib build, no cache restore)."
   fi
   exit ${NOOP_RC}
fi

if [ "${REPLACE}" = "1" ]; then
   REPLACE_JAX=1
   REPLACE_JAXLIB=1
fi
_root_mark="$(dirname "${JAX_PATH}")"
if [ "${REPLACE}" = "1" ] || [ "${REPLACE_JAX}" = "1" ] || [ "${REPLACE_JAXLIB}" = "1" ]; then
   ${SUDO} rm -f "${_root_mark}/jax.SKIPPED" "${_root_mark}/jaxlib.SKIPPED"
fi
unset _root_mark
if [ "${REPLACE_JAX}" = "1" ]; then
   echo "[jax --replace-jax 1] removing prior jax install + modulefile if present"
   echo "  install dir: ${JAX_PATH}"
   echo "  modulefile:  ${MODULE_PATH}/0.${JAX_VERSION}{.lua,} (both flavors)"
   ${SUDO} rm -rf "${JAX_PATH}"
   ${SUDO} rm -f  "${MODULE_PATH}/0.${JAX_VERSION}.lua" \
                  "${MODULE_PATH}/0.${JAX_VERSION}"
fi
if [ "${REPLACE_JAXLIB}" = "1" ]; then
   echo "[jax --replace-jaxlib 1] removing prior jaxlib install"
   echo "  install dir: ${JAXLIB_PATH}"
   ${SUDO} rm -rf "${JAXLIB_PATH}"
fi

# ── Existence guard (see hypre_setup.sh) ─────────────────────────────
# Multi-component: skip ONLY if BOTH jax-v0.${VER} AND jaxlib-v0.${VER}
# are present. Either alone is non-functional (jax python imports
# jaxlib at runtime).
NOOP_RC=43
if [ -d "${JAX_PATH}" ] && [ -d "${JAXLIB_PATH}" ]; then
   echo ""
   echo "[jax existence-check] both components already installed; skipping."
   echo "  jax:    ${JAX_PATH}"
   echo "  jaxlib: ${JAXLIB_PATH}"
   echo "  pass --replace 1 (or --replace-jax/--replace-jaxlib) to rebuild."
   echo ""
   exit ${NOOP_RC}
fi

# Consolidated EXIT trap: build-dir cleanup (JAX_BUILD_ROOT, set later
# under BUILD_JAX=1) PLUS fail-cleanup of jax + jaxlib installs +
# modulefile. Replaces inline `trap '... rm JAX_BUILD_ROOT ...' EXIT`.
_jax_on_exit() {
   local rc=$?
   [ -n "${JAX_BUILD_ROOT:-}" ] && ${SUDO} rm -rf "${JAX_BUILD_ROOT}"
   # attempted-but-failed markers (inventory 'F' glyph): persistent siblings
   # of the install dirs that survive the rm -rf below; cleared on success.
   # Inventory tracks 'jax' and 'jaxlib' as separate rows, so drop one
   # marker each (this script builds the pair together).
   _jax_fail_marker="$(dirname "${JAX_PATH}")/jax.FAILED"
   _jaxlib_fail_marker="$(dirname "${JAXLIB_PATH}")/jaxlib.FAILED"
   if [ ${rc} -ne 0 ]; then
      ${SUDO} mkdir -p "$(dirname "${JAX_PATH}")" 2>/dev/null || true
      ${SUDO} tee "${_jax_fail_marker}" >/dev/null 2>/dev/null <<MARKER_EOF || true
FAILED package: jax
ROCm SDK:        ${ROCM_PATH:-unknown}
ROCm token:      ${ROCM_VERSION:-unknown}
Date:            $(date -u +%Y-%m-%dT%H:%M:%SZ)
Setup script:    jax_setup.sh (EXIT-trap fail marker)
Reason:          build exited rc=${rc}; partial install wiped (see log_jax_*.txt).
MARKER_EOF
      ${SUDO} mkdir -p "$(dirname "${JAXLIB_PATH}")" 2>/dev/null || true
      ${SUDO} tee "${_jaxlib_fail_marker}" >/dev/null 2>/dev/null <<MARKER_EOF || true
FAILED package: jaxlib
ROCm SDK:        ${ROCM_PATH:-unknown}
ROCm token:      ${ROCM_VERSION:-unknown}
Date:            $(date -u +%Y-%m-%dT%H:%M:%SZ)
Setup script:    jax_setup.sh (EXIT-trap fail marker)
Reason:          build exited rc=${rc}; partial install wiped (see log_jax_*.txt).
MARKER_EOF
   else
      ${SUDO} rm -f "${_jax_fail_marker}" "${_jaxlib_fail_marker}"
   fi
   if [ ${rc} -ne 0 ] && [ "${KEEP_FAILED_INSTALLS}" != "1" ]; then
      echo "[jax fail-cleanup] rc=${rc}: removing partial jax + jaxlib installs + modulefile"
      ${SUDO} rm -rf "${JAX_PATH}" "${JAXLIB_PATH}"
      ${SUDO} rm -f  "${MODULE_PATH}/0.${JAX_VERSION}.lua" \
                           "${MODULE_PATH}/0.${JAX_VERSION}"
   elif [ ${rc} -ne 0 ]; then
      echo "[jax fail-cleanup] rc=${rc} but KEEP_FAILED_INSTALLS=1: leaving artifacts on disk"
   fi
   return ${rc}
}
trap _jax_on_exit EXIT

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

# Load the ROCm version for this JAX build
#source /etc/profile.d/lmod.sh
#source /etc/profile.d/z00_lmod.sh
module load ${ROCM_MODULE_NAME}

if [[ "$AMDGPU_GFXMODEL_INPUT" != "" ]]; then
   AMDGPU_GFXMODEL=$AMDGPU_GFXMODEL_INPUT
else
   # Stderr-silenced + `|| true`: rocminfo can fail when the SDK is built
   # against a newer glibc than the host (ROCm 7.2.3 binaries need
   # GLIBC_2.38; jammy has 2.35) and under pipefail would kill the script.
   AMDGPU_GFXMODEL=$(rocminfo 2>/dev/null | grep gfx | sed -e 's/Name://' | head -1 | sed 's/ //g' || true)
fi

echo ""
echo "====================================="
echo " Installing JAXLIB and JAX"
echo " JAX Install directory: $JAX_PATH"
echo " JAXLIB Install directory: $JAXLIB_PATH"
echo " JAX Module directory: $MODULE_PATH"
echo " ROCm Version: $ROCM_VERSION"
echo "====================================="
echo ""

if [ "${BUILD_JAX}" = "0" ]; then

   echo "JAX will not be built, according to the specified value of BUILD_JAX"
   echo "BUILD_JAX: $BUILD_JAX"
   exit

else
   # Per-job throwaway build dir; replaces a fixed `cd /tmp` (and the
   # later `rm -rf /tmp/{jax,rocm-jax,xla}` cleanup) that would race
   # with -- and clobber -- any other concurrent jax build on the
   # same node (different ROCm versions, sweeps, etc.).
   JAX_BUILD_ROOT=$(mktemp -d -t jax-build.XXXXXX)
   # NOTE: build-dir cleanup is consolidated into _jax_on_exit
   # installed above (so the same EXIT handler also does fail-cleanup
   # of jax + jaxlib installs and the modulefile).
   cd "${JAX_BUILD_ROOT}"

   AMDGPU_GFXMODEL_STRING=`echo ${AMDGPU_GFXMODEL} | sed -e 's/;/_/g'`
   CACHE_FILES=/CacheFiles/${DISTRO}-${DISTRO_VERSION}-rocm-${ROCM_VERSION}-${AMDGPU_GFXMODEL_STRING}
   if [ -f "${CACHE_FILES}/jax-v0.${JAX_VERSION}.tgz" ] && [ -f "${CACHE_FILES}/jaxlib-v0.${JAX_VERSION}.tgz" ]; then
      echo ""
      echo "==================================="
      echo " Installing Cached JAXLIB and JAX v0.${JAX_VERSION}"
      echo "==================================="
      echo ""

      # Install the cached version. Tarball top-level dirs are
      # jax-v0.${JAX_VERSION}/ and jaxlib-v0.${JAX_VERSION}/ -- match the
      # versioned JAX_PATH / JAXLIB_PATH layout the from-source branch
      # writes to, so multiple jax releases coexist on disk.
      ${SUDO} mkdir -p "$(dirname "${JAX_PATH}")"
      cd "$(dirname "${JAX_PATH}")"

      ${SUDO} tar -xzpf ${CACHE_FILES}/jax-v0.${JAX_VERSION}.tgz
      ${SUDO} chown -R root:root ${JAX_PATH}

      ${SUDO} tar -xzpf ${CACHE_FILES}/jaxlib-v0.${JAX_VERSION}.tgz
      ${SUDO} chown -R root:root ${JAXLIB_PATH}

      if [ "${USER}" != "sysadmin" ]; then
         ${SUDO} rm  ${CACHE_FILES}/jax-v0.${JAX_VERSION}.tgz ${CACHE_FILES}/jaxlib-v0.${JAX_VERSION}.tgz
      fi
   else
      echo ""
      echo "======================================="
      echo " Installing JAXLIB and JAX from source"
      echo "======================================="
      echo ""

      if [ -n "${SUDO}" ]; then
         echo "WARNING: using sudo, make sure you have sudo privileges"
      fi

      # ── Build recipe selection ───────────────────────────────────────
      #   fork         (>= 0.10) jax + jaxlib from PyPI; plugin + pjrt from the
      #                ROCm/jax rocm-jaxlib-v0.X branch (rocm-jax README).
      #   split        (0.7.1 - 0.9.x) jax + jaxlib from PyPI; plugin + pjrt from
      #                the ROCm/rocm-jax release tag, on the XLA commit it pins.
      #   monorepo     (5.0, 6.0) all three wheels from ROCm/jax.
      #   clang_legacy (4.35 on ROCm >= 6.4) / gcc_legacy (ROCm < 6.4): jaxlib
      #                with the built-in GPU plugin from ROCm/jax.
      JAX_V="0.${JAX_VERSION}"
      JAX_MIN_ROCM=""; JAX_MIN_PY=""
      if _jax_ver_ge "${JAX_V}" 0.10; then
         JAX_RECIPE=fork; JAX_MIN_ROCM=7.0; JAX_MIN_PY=3.11
         _jax_ver_ge "${JAX_V}" 0.11 && JAX_MIN_PY=3.12
      elif _jax_ver_ge "${JAX_V}" 0.7.1; then
         JAX_RECIPE=split; JAX_MIN_ROCM=7.0; JAX_MIN_PY=3.11
      elif [[ ${JAX_VERSION} == 5.0 || ${JAX_VERSION} == 6.0 ]]; then
         JAX_RECIPE=monorepo
      elif ! _jax_ver_ge "${ROCM_VERSION}" 6.4; then
         JAX_RECIPE=gcc_legacy
      elif [[ ${JAX_VERSION} == 4.35 ]]; then
         JAX_RECIPE=clang_legacy
      else
         echo " JAX version $JAX_VERSION not compatible with ROCm 6.4.0 "
         compat_info
      fi
      if [ -n "${JAX_MIN_ROCM}" ] && ! _jax_ver_ge "${ROCM_VERSION}" "${JAX_MIN_ROCM}"; then
         echo "JAX ${JAX_V} needs ROCm >= ${JAX_MIN_ROCM} (got ${ROCM_VERSION})"
         compat_info
      fi
      if [ -n "${JAX_MIN_PY}" ] && ! _jax_ver_ge "${PYMAJOR}.${PYMINOR}" "${JAX_MIN_PY}"; then
         echo "JAX ${JAX_V} needs Python >= ${JAX_MIN_PY} (got ${PYMAJOR}.${PYMINOR}): https://docs.jax.dev/en/latest/deprecation.html"
         compat_info
      fi
      if [[ "${JAX_V}" == 0.9.0* && "${ROCM_VERSION}" =~ (^|-)7\.13(\.|$) ]]; then
         echo "JAX ${JAX_V} fails to link libamd_comgr_stub.a against ROCm 7.13; use JAX 0.10 or later"
         compat_info
      fi

      # first of the given refs (branch or tag) that exists in the remote
      _jax_first_ref() {
         local _url=$1 _ref; shift
         for _ref in "$@"; do
            if git ls-remote --exit-code "${_url}" "refs/heads/${_ref}" "refs/tags/${_ref}" >/dev/null 2>&1; then
               echo "${_ref}"; return 0
            fi
         done
         echo "jax: none of [$*] found in ${_url} (or remote unreachable)" >&2
         return 1
      }
      if [ "${JAX_RECIPE}" != split ]; then
         JAX_REF=$(_jax_first_ref https://github.com/ROCm/jax.git "rocm-jaxlib-v${JAX_V}") || compat_info
      fi
      if [ "${JAX_RECIPE}" != fork ] && [ "${JAX_RECIPE}" != split ]; then
         XLA_REF=$(_jax_first_ref https://github.com/ROCm/xla.git "rocm-jaxlib-v${JAX_V}") || compat_info
      fi
      if [ "${JAX_RECIPE}" = split ]; then
         # some releases were only tagged as -rc (e.g. 0.9.0); their release
         # branch is the closest equivalent
         if ! PLUGIN_REF=$(_jax_first_ref https://github.com/ROCm/rocm-jax.git "rocm-jax-v${JAX_V}"); then
            echo "jax: WARNING: no rocm-jax-v${JAX_V} release tag; falling back to the rocm-jaxlib-v${JAX_V} branch"
            PLUGIN_REF=$(_jax_first_ref https://github.com/ROCm/rocm-jax.git "rocm-jaxlib-v${JAX_V}") || compat_info
         fi
      fi
      echo "jax: recipe=${JAX_RECIPE} jax_ref=${JAX_REF:-pypi} xla_ref=${XLA_REF:-pinned} plugin_ref=${PLUGIN_REF:-n/a}"

      ROCM_VERSION_BAZEL=`echo "$ROCM_VERSION" | sed 's/therock-//' | awk -F. '{print $1}'`
      if [[ "${ROCM_VERSION_BAZEL}" == "6" ]]; then
         ROCM_VERSION_BAZEL="${ROCM_VERSION_BAZEL}0"
      fi

      # PKG_SUDO: apt needs root regardless of the install-path-derived
      # SUDO. The original `if [[ ${SUDO} != "" ]]` guard conflated
      # "install path needs sudo to write" with "I have sudo authority
      # for apt", which broke any build to an admin-writable install
      # path. We change the guard to a sudo-availability check
      # (root or passwordless sudo); the no-sudo branch -- the
      # ~/bin/python symlink workaround -- is preserved for
      # environments that genuinely lack sudo. See openmpi_setup.sh /
      # audit_2026_05_01.md Issue 2.
      PKG_SUDO=$([ "${EUID:-$(id -u)}" -eq 0 ] && echo "" || echo "sudo")
      if [[ `which python | wc -l` -eq 0 ]]; then
         if [ "${EUID:-$(id -u)}" -eq 0 ] || sudo -n true 2>/dev/null; then
            echo "============================"
   	    echo "WARNING: python needs to be linked to python3 for the build to work"
	    echo ".....Installing python-is-python3 with sudo......"
            echo "============================"
    	    ${PKG_SUDO} apt-get update
            ensure_os_packages python-is-python3
         else
            ln -s $(which python3) ~/bin/python
            export PATH="$HOME/bin:$PATH"
            source $HOME/.bashrc
         fi
      fi

      source /etc/profile.d/lmod.sh
      # /etc/profile.d/z01_lmod.sh removal (job 8063 audit): the file
      # is part of an older Lmod packaging that does not exist on this
      # distro (Ubuntu 22.04 + the system Lmod we use). Sourcing it
      # produced a spurious "No such file or directory" line in every
      # jax_setup.sh run; the real lmod.sh above is sufficient to
      # bring `module` into scope. Restore only if a future Lmod
      # repackaging actually ships z01_lmod.sh.
      module load ${ROCM_MODULE_NAME}

      # ---------------------------------------------------------------------
      # Bazel performance tuning applied to every `python3 build/build.py`
      # invocation below (audit_2026_05_01.md, bazel-perf inventory items B
      # + C). Each --bazel_options / --bazel_startup_options pair below
      # accumulates -- Bazel allows --host_jvm_args to be repeated.
      #
      # JVM startup args (sized for the long "Computing main repo mapping"
      # / "Loading" / "Analyzing" phases that hold up jaxlib for ~20-30 min
      # on a cold workspace):
      #   -Xmx16g            : the previous values of -Xmx512m / -Xmx4g
      #                         force constant GC during JAX's external-
      #                         repo resolution (jax + xla + ~400
      #                         transitive). 16g eliminates GC pressure.
      #   -XX:+UseG1GC       : reduces resolve-phase pause clusters.
      #   -XX:+AlwaysPreTouch: pre-faults the heap so the resolution loop
      #                         doesn't stall on lazy page faults.
      #
      # Build flag:
      #   --noexperimental_check_external_repository_files :
      #     skip per-build re-stat of the freshly-extracted external repos
      #     (they were just unpacked into the per-job mktemp workspace --
      #     no opportunity for drift between extraction and analysis).
      # ---------------------------------------------------------------------

      export JAX_PLATFORMS="rocm,cpu"

      # Bazel output_base off NFS, per-job. By default bazel writes its
      # server state and external/ tree under ${HOME}/.cache/bazel which
      # on this cluster is NFS (/home/admin), producing the warning
      #   WARNING: Output base '/home/admin/.cache/bazel/_bazel_admin/...'
      #     is on NFS. This may lead to surprising failures and undetermined
      #     behavior.
      # observed in the tensorflow run of job 7974 and equally applicable
      # to jax (same bazel server, different workspace). Putting it under
      # the per-job mktemp ${JAX_BUILD_ROOT} keeps each build independent
      # AND off NFS. Cleaned up by the EXIT trap on JAX_BUILD_ROOT.
      # Used below in every `python3 build/build.py` invocation as
      #   --bazel_startup_options=--output_base="${BAZEL_OUTPUT_BASE}"
      BAZEL_OUTPUT_BASE="${JAX_BUILD_ROOT}/bazel-output"
      mkdir -p "${BAZEL_OUTPUT_BASE}"
      echo "jax: bazel --output_base=${BAZEL_OUTPUT_BASE} (off NFS, per-job)"

      # Pin HERMETIC_PYTHON_VERSION to the system python3's MAJOR.MINOR.
      # JAX's hermetic_python rule defaults to a hardcoded version that
      # may not match the python3 used to drive build/build.py and the
      # final pip3 install --target=${JAX_PATH} step, leading to silent
      # ABI / extension-module mismatches. Same pattern as
      # tensorflow_setup.sh.
      HERMETIC_PYTHON_VERSION=$(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')
      export HERMETIC_PYTHON_VERSION
      echo "jax: HERMETIC_PYTHON_VERSION=${HERMETIC_PYTHON_VERSION}"

      # ── Keep ROCm's include dirs off the vendored-LLVM compiles ───────
      # The rocm modulefile does `prepend-path CPATH $ROCM_PATH/include`
      # (and the Cray build adds $ROCM_PATH/mpich-wrappers/include).
      # Bazel's autoconfigured C++ toolchain bakes CPATH into EVERY
      # compile action as explicit -I flags -- including the compiles of
      # jax's *vendored* @llvm-project (e.g. mlir:CAPIIR) -- even though
      # each action runs under `env -`. On ROCm 7.13.0 the packaged
      # $ROCM_PATH/include/mlir-c/Dialect/Func.h #includes a generated
      # companion (mlir/Dialect/Func/Transforms/Passes.capi.h.inc) that
      # ROCm ships only under $ROCM_PATH/lib/llvm/include, so that stray
      # -I$ROCM_PATH/include makes clang pick up the system mlir-c header
      # whose .inc companion is absent from that prefix -> "file not
      # found" and jaxlib_wheel fails to build (job 8406, ROCm 7.13.0).
      # jax/xla receive their ROCm headers through --rocm_path, not
      # CPATH, so scrub the ROCm entries out of the *_INCLUDE_PATH vars
      # before invoking bazel. Call this immediately before each
      # `python3 build/build.py` (after any `module load amdclang`, which
      # can re-prepend CPATH).
      _jax_strip_rocm_cpath() {
         local _var _out _dir _p _OLD_IFS
         for _var in CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH; do
            _p="${!_var:-}"
            [ -z "${_p}" ] && continue
            _out=""
            _OLD_IFS="${IFS}"; IFS=":"
            for _dir in ${_p}; do
               case "${_dir}" in
                  "${ROCM_PATH}"/include|"${ROCM_PATH}"/mpich-wrappers/include) ;;
                  *) _out="${_out:+${_out}:}${_dir}" ;;
               esac
            done
            IFS="${_OLD_IFS}"
            export "${_var}=${_out}"
         done
         echo "jax: sanitized include env for bazel (dropped \$ROCM_PATH include dirs): CPATH='${CPATH:-}'"
      }

      # ── Ubuntu 24.04 / ROCm-clang C runtime fix (compiler-rt crtbegin) ───
      # AMD's clang ($ROCM_PATH/llvm/bin/clang) links shared objects with the
      # LLVM compiler-rt crtbegin and defaults its unwinder to LLVM libunwind.
      # That crtbegin's constructor eagerly calls __register_frame_info(...),
      # whose object layout is ABI-incompatible with Ubuntu 24.04's GCC-14
      # libgcc_s.so.1 frame registry. The result: dlopen of the plugin kernel
      # objects (jax_rocm7_plugin/_solver.so, _linalg.so, _prng.so, _rnn.so,
      # _hybrid.so, _triton.so, rocm_plugin_extension.so) segfaults inside
      # __register_frame_info_bases during `import jax` (job: 24.04 nightly).
      # Verified on the node: a default AMD-clang `-shared` link emits a local
      # `__do_init` + weak `__register_frame_info` (exactly the crashing
      # _solver.so signature), whereas adding --rtlib=libgcc --unwindlib=libgcc
      # switches it to GCC's `frame_dummy` crtbegin that matches the system
      # libgcc_s.so.1. Force GCC's runtime + unwinder on every clang *link*
      # action (linkopt, not copt -- these are link-time driver flags) so the
      # plugin objects load on 24.04. This also makes the libunwind LD_PRELOAD
      # in the modulefile redundant. Applied to the plugin-based clang builds
      # (JAX 5.0/6.0/7.1/8.0); the gcc build path (--nouse_clang) is unaffected.
      #
      # The SAME crtbegin/libgcc mismatch also crashes the build's HOST/exec
      # tools (protoc_stage0, llvm-min-tblgen, ...) -- these are compiled with
      # the ROCm clang in the exec configuration and segfault at process
      # startup inside libgcc_s __register_frame_info_bases (during .init_array
      # / __do_init), which manifested as the rocm-jax GPU-kernels wheel build
      # failing with "(Segmentation fault): llvm-min-tblgen failed" on ROCm
      # 7.12+ (reproduced + verified: adding the --host_linkopt variants below
      # makes protoc_stage0/llvm-min-tblgen run cleanly and the wheels build).
      # --linkopt only reaches the target config, so we MUST also pass the
      # --host_linkopt variants to fix the exec-config host tools.
      JAX_CLANG_RUNTIME_BAZELOPTS=(
         --bazel_options=--linkopt=--rtlib=libgcc
         --bazel_options=--linkopt=--unwindlib=libgcc
         --bazel_options=--host_linkopt=--rtlib=libgcc
         --bazel_options=--host_linkopt=--unwindlib=libgcc
      )

      AMDGPU_GFXMODEL=`echo ${AMDGPU_GFXMODEL} | sed -e 's/;/,/g'`

      # each branch's bazelrc carries its own default target list; replace it whatever it is
      _jax_set_gfx_targets() {
         sed -i -E "s|(TF_ROCM_AMDGPU_TARGETS[= ]+\")[^\"]*\"|\1${AMDGPU_GFXMODEL}\"|g" "$@"
      }

      # point the bazelrc's hardcoded /usr/lib/llvm-18 clang at the ROCm clang
      _jax_use_amdclang() {
         if [ -z "${_JAX_AMDCLANG_LOADED:-}" ]; then
            module load amdclang
            export CLANG_COMPILER=`which clang`
            _JAX_AMDCLANG_LOADED=1
         fi
         sed -i "s|/usr/lib/llvm-18/bin/clang|$CLANG_COMPILER|g" "$@"
      }

      _jax_build_patchelf() {
         PATCHELF_PATH=${JAX_PATH}/patchelf
         ${SUDO} mkdir -p ${PATCHELF_PATH}
         git clone -b ${PATCHELF_VERSION} https://github.com/NixOS/patchelf.git
         cd patchelf
         ./bootstrap.sh
         ./configure --prefix=$PATCHELF_PATH
         make -j
         ${SUDO} make install
         export PATH=$PATH:$PATCHELF_PATH/bin
         cd ../
         rm -rf patchelf
      }

      JAX_BAZEL_PERF_OPTS=(
         --bazel_options=--jobs=128
         --bazel_options=--noexperimental_check_external_repository_files
         --bazel_startup_options=--output_base="${BAZEL_OUTPUT_BASE}"
         # per-job install bases (one per bazel release, as the split recipe
         # runs two): concurrent builds unpacking the same release into the
         # shared ~/.cache/bazel corrupt it
         --bazel_startup_options=--output_user_root="${JAX_BUILD_ROOT}/bazel-root"
         --bazel_startup_options=--host_jvm_args=-Xmx16g
         --bazel_startup_options=--host_jvm_args=-XX:+UseG1GC
         --bazel_startup_options=--host_jvm_args=-XX:+AlwaysPreTouch
      )
      # --repo_env=ROCM_PATH: XLA's ROCm repository rule downloads its own ROCm
      # distribution when ROCM_PATH is absent from the repository environment,
      # and build.py --rocm_path only sets --action_env
      _jax_build_py() {
         _jax_strip_rocm_cpath
         python3 build/build.py "$@" --bazel_options=--repo_env=ROCM_PATH=${ROCM_PATH} \
                 "${JAX_BAZEL_PERF_OPTS[@]}" || exit 1
      }

      # $ROCM_PATH/llvm is a symlink on TheRock-style installs; XLA's ROCm
      # crosstool lists clang's builtin headers via the symlinked path, so
      # clang must not canonicalize it or Bazel rejects the includes as
      # "absolute path inclusion(s)" (e.g. cet.h from zstd's .S files).
      JAX_CLANG_OPTS=(
         --clang_path=$ROCM_PATH/llvm/bin/clang
         --rocm_version=$ROCM_VERSION_BAZEL
         --use_clang=true
         "${JAX_CLANG_RUNTIME_BAZELOPTS[@]}"
         --bazel_options=--copt=-no-canonical-prefixes
         --bazel_options=--host_copt=-no-canonical-prefixes
      )

      # from a ROCm/jax checkout: the built jaxlib wheel(s), then jax itself
      _jax_install_jaxlib_and_jax() {
         pip3 install -v --target=${JAXLIB_PATH} dist/jax*.whl --force-reinstall || exit 1
         pip3 install --no-deps --target=${JAX_PATH} . || exit 1
         pip3 install --no-deps --target=${JAX_PATH} opt-einsum || exit 1
      }

      XLA_OVERRIDE=()
      if [ -n "${XLA_REF:-}" ]; then
         git clone --depth 1 --branch ${XLA_REF} https://github.com/ROCm/xla.git
         cd xla
         export XLA_PATH=$PWD
         cd ..
         XLA_OVERRIDE=( --bazel_options=--override_repository=xla=$XLA_PATH )
      fi
      if [ -n "${JAX_REF:-}" ]; then
         git clone --depth 1 --branch ${JAX_REF} https://github.com/ROCm/jax.git
         cd jax
         _jax_set_gfx_targets .bazelrc
      fi

      # install necessary packages in installation directory
      ${SUDO} mkdir -p ${JAXLIB_PATH}
      ${SUDO} mkdir -p ${JAX_PATH}
      if [[ "${USER}" != "root" ]]; then
         ${SUDO} chmod a+w ${JAX_PATH}
         ${SUDO} chmod a+w ${JAXLIB_PATH}
      fi

      case "${JAX_RECIPE}" in
         gcc_legacy)
            _jax_build_py --enable_rocm --rocm_path=$ROCM_PATH "${XLA_OVERRIDE[@]}" \
                          --rocm_amdgpu_targets=$AMDGPU_GFXMODEL \
                          --bazel_options=--action_env=CC=/usr/bin/gcc --nouse_clang \
                          --build_gpu_plugin --gpu_plugin_rocm_version=$ROCM_VERSION_BAZEL --build_gpu_kernel_plugin=rocm
            _jax_install_jaxlib_and_jax
            ;;
         clang_legacy)
            sed -i '$a build:rocm --copt=-Wno-error=c23-extensions' .bazelrc
            _jax_use_amdclang .bazelrc
            _jax_build_py --enable_rocm --rocm_path=$ROCM_PATH "${XLA_OVERRIDE[@]}" \
                          --rocm_amdgpu_targets=$AMDGPU_GFXMODEL \
                          --build_gpu_plugin --gpu_plugin_rocm_version=$ROCM_VERSION_BAZEL --build_gpu_kernel_plugin=rocm
            _jax_install_jaxlib_and_jax
            ;;
         monorepo)
            _jax_build_patchelf
            _jax_use_amdclang .bazelrc
            _jax_build_py build --rocm_path=$ROCM_PATH "${XLA_OVERRIDE[@]}" \
                          --rocm_amdgpu_targets=$AMDGPU_GFXMODEL "${JAX_CLANG_OPTS[@]}" \
                          --wheels=jaxlib,jax-rocm-plugin,jax-rocm-pjrt
            _jax_install_jaxlib_and_jax
            ;;
         split)
            # no XLA override: the plugin's third_party/xla/workspace.bzl
            # fetches the pinned commit and applies its patches
            _jax_build_patchelf
            git clone --depth 1 --branch ${PLUGIN_REF} https://github.com/ROCm/rocm-jax.git
            cd rocm-jax/jax_rocm_plugin
            _jax_use_amdclang .bazelrc
            _jax_set_gfx_targets .bazelrc
            _jax_build_py build --rocm_path=$ROCM_PATH \
                          --rocm_amdgpu_targets=$AMDGPU_GFXMODEL "${JAX_CLANG_OPTS[@]}" \
                          --wheels=jax-rocm-plugin,jax-rocm-pjrt
            pip3 install -v --target=${JAXLIB_PATH} "jaxlib==${JAX_V}" dist/jax*.whl --force-reinstall || exit 1
            pip3 install --no-deps --target=${JAX_PATH} "jax==${JAX_V}" opt-einsum || exit 1
            ;;
         fork)
            # config:rocm lives only in build/rocm/rocm.bazelrc, whose
            # common:rocm --repo_env TF_ROCM_AMDGPU_TARGETS outranks build.py's
            # --action_env; the trailing --repo_env re-asserts our targets.
            _jax_use_amdclang .bazelrc build/rocm/rocm.bazelrc
            # from 0.11 config:rocm no longer selects the ROCm crosstool (which
            # handles `-x rocm`), and under Bazel 8 the --crosstool_top set by
            # rocm_clang_local is ignored: register it for toolchain resolution
            JAX_ROCM_LOCAL_CFG=()
            if grep -q '^common:rocm_clang_local' build/rocm/rocm.bazelrc; then
               JAX_ROCM_LOCAL_CFG=( --bazel_options=--config=rocm_clang_local
                                    --bazel_options=--extra_toolchains=@local_config_rocm//crosstool:toolchain-linux-x86_64 )
            fi
            # ââ Fix ROCm/xla hardcoded APPARENT bzlmod repo name âââââââ
            # From jax 0.11, XLA routes the hipcc toolchain through a separate
            # config_rocm_hipcc repo but hardcodes its APPARENT name
            #   external/config_rocm_hipcc/rocm/...
            # in third_party/gpus/crosstool/{hipcc_cc_toolchain_config.bzl,
            # BUILD.rocm}.tpl. Under bzlmod the execroot only exposes the
            # CANONICAL name (xla++rocm_configure_ext+config_rocm_hipcc), so
            # HIPCC_PATH resolves to a path that does not exist and the
            # make_batch_pointers.cu.cc compile dies with "sh: ... hipcc: not
            # found" though hipcc IS present. Override xla with a local copy of
            # the SAME pinned commit whose templates derive the prefix from the
            # repo's real workspace_root. The sed is a no-op on XLA refs that
            # predate this wiring, and a failed fetch leaves the build unchanged.
            FORK_XLA_OVERRIDE=()
            # highway 1.3.0 mis-detects AMD clang (major 22) as upstream clang>=18/20 and
            # emits evex512/avx10.2-512 target tokens this ROCm fork rejects, dropping the
            # whole target attribute and losing avx512f -> _mm512 always_inline errors in
            # xla/packing.cc. Disable highway's AVX-512 targets; host dispatch falls to AVX2.
            JAX_HWY_COPT=( '--bazel_options=--copt=-DHWY_DISABLED_TARGETS=(HWY_AVX3|HWY_AVX3_DL|HWY_AVX3_ZEN4|HWY_AVX3_SPR|HWY_AVX10_2)' '--bazel_options=--host_copt=-DHWY_DISABLED_TARGETS=(HWY_AVX3|HWY_AVX3_DL|HWY_AVX3_ZEN4|HWY_AVX3_SPR|HWY_AVX10_2)' )
            _xla_commit=$(grep -oE 'xla/archive/[0-9a-f]{40}' MODULE.bazel 2>/dev/null | head -1 | grep -oE '[0-9a-f]{40}')
            if [ -n "${_xla_commit}" ]; then
               _xla_local="${JAX_BUILD_ROOT}/xla-${_xla_commit}"
               if [ ! -d "${_xla_local}" ]; then
                  ( cd "${JAX_BUILD_ROOT}" \
                    && curl -fsSL "https://github.com/ROCm/xla/archive/${_xla_commit}.tar.gz" | tar xz ) \
                    || rm -rf "${_xla_local}"
               fi
               if [ -d "${_xla_local}" ]; then
                  for _tpl in \
                     "${_xla_local}/third_party/gpus/crosstool/hipcc_cc_toolchain_config.bzl.tpl"; do
                     [ -f "${_tpl}" ] && sed -i 's#"external/config_rocm_hipcc/rocm#"external/" + Label("@config_rocm_hipcc//rocm:build_defs.bzl").repo_name + "/rocm#g' "${_tpl}"
                  done
                  FORK_XLA_OVERRIDE=( --local_xla_path=${_xla_local} )
                  echo "jax: overriding xla with locally-patched ${_xla_local} (config_rocm_hipcc apparent-name fix)"
               else
                  echo "jax: WARNING could not fetch xla ${_xla_commit}; building unpatched (hipcc fix NOT applied)" >&2
               fi
            fi
            _jax_build_py build --bazel_startup_options=--bazelrc=build/rocm/rocm.bazelrc \
                          --rocm_path=$ROCM_PATH \
                          --rocm_amdgpu_targets=$AMDGPU_GFXMODEL "${JAX_CLANG_OPTS[@]}" \
                          --wheels=jax-rocm-plugin,jax-rocm-pjrt \
                          "${JAX_ROCM_LOCAL_CFG[@]}" \
                          "${FORK_XLA_OVERRIDE[@]}" \
                          "${JAX_HWY_COPT[@]}" \
                          --bazel_options=--repo_env=TF_ROCM_AMDGPU_TARGETS=$AMDGPU_GFXMODEL
            pip3 install -v --target=${JAXLIB_PATH} "jaxlib==${JAX_V}" dist/jax*.whl --force-reinstall || exit 1
            pip3 install --no-deps --target=${JAX_PATH} "jax==${JAX_V}" opt-einsum || exit 1
            ;;
      esac

      # cleanup: trap on JAX_BUILD_ROOT (set in the build entry below)
      # handles removal of jax / rocm-jax / xla source trees. The
      # original `rm -rf /tmp/jax /tmp/rocm-jax /tmp/xla` pattern
      # would clobber any other concurrent jax build on the same node.
      cd /

      if [[ "${USER}" != "root" ]] && [ -n "${SUDO}" ]; then
         ${SUDO} find ${JAXLIB_PATH} -type f -execdir chown root:root "{}" +
         ${SUDO} find ${JAXLIB_PATH} -type d -execdir chown root:root "{}" +
         ${SUDO} find ${JAX_PATH} -type f -execdir chown root:root "{}" +
         ${SUDO} find ${JAX_PATH} -type d -execdir chown root:root "{}" +
      fi

      if [[ "${USER}" != "root" ]]; then
         ${SUDO} chmod go-w ${JAXLIB_PATH}
         ${SUDO} chmod go-w ${JAX_PATH}
      fi

      # Capture ROCM_PATH BEFORE the unload so the modulefile heredoc
      # below resolves it correctly. Without this the heredoc's
      # ${ROCM_PATH} expanded to empty, producing the LD_PRELOAD line
      # `prepend_path("LD_PRELOAD","/lib/llvm/lib/libunwind.so.1")`
      # which then hit `cannot be preloaded ... ignored` at every
      # module-load and silently disabled the libunwind workaround
      # that commit b173acf added to keep jax compute kernels from
      # segfaulting on ROCm 7.x. (Cached-install branch above does not
      # unload, so ROCM_PATH is still valid there; we set ROCM_PATH_FOR_MODULE
      # in both branches for symmetry via the fallback below.)
      ROCM_PATH_FOR_MODULE="${ROCM_PATH}"
      module unload ${ROCM_MODULE_NAME}
   fi
   : "${ROCM_PATH_FOR_MODULE:=${ROCM_PATH}}"

   # ── Fix ROCm PJRT plugin discovery list ──────────────────────────────
   # The jax_plugins/xla_rocm*/__init__.py that ships in the plugin wheel
   # hardcodes the set of plugin packages it will import rocm_plugin_extension
   # from, e.g.:
   #     for pkg_name in ["jax_rocm7_plugin", "jax_rocm60_plugin", "jaxlib.rocm"]:
   # The plugin wheel's own package name is derived from the ROCm major
   # (ROCM_VERSION_BAZEL): 6 -> jax_rocm60_plugin, 7 -> jax_rocm7_plugin,
   # 10 -> jax_rocm10_plugin. ROCm 10's wheel is jax_rocm10_plugin, which is
   # NOT in the upstream list, so rocm_plugin_extension stays None, the
   # plugin's initialize() returns before xb.register_plugin("rocm", ...), and
   # jax only ever sees CPU:
   #     RuntimeError: Backend 'rocm' is not in the list of known backends: ['cpu','tpu'].
   # (Validated on sh5-pl1-s12-09, gfx942 present: without this patch
   # jax.devices() raised the above; with jax_rocm10_plugin prepended it
   # returned [RocmDevice(id=0)].) Prepend the actually-built package name so
   # discovery finds it. Idempotent (skips if already present) and
   # major-agnostic, so it self-corrects for 6/7/10/future majors and is a
   # no-op for the cached lines that already list the right name.
   if ls -d ${JAXLIB_PATH}/jax_rocm*_plugin >/dev/null 2>&1; then
      # files are root-owned after the cached tar-extract and the from-source
      # chown, so a non-root operator needs sudo to edit them
      PKG_SUDO_PLUGIN=$(_jax_sudo_for "${JAXLIB_PATH}/jax_plugins")
      # the plugin dir that actually carries the native extension .so
      _jax_plugin_pkg=""
      for _d in ${JAXLIB_PATH}/jax_rocm*_plugin; do
         if ls ${_d}/rocm_plugin_extension*.so >/dev/null 2>&1; then
            _jax_plugin_pkg="$(basename ${_d})"
            break
         fi
      done
      if [ -n "${_jax_plugin_pkg}" ]; then
         for _init in ${JAXLIB_PATH}/jax_plugins/xla_rocm*/__init__.py; do
            [ -f "${_init}" ] || continue
            if grep -q 'for pkg_name in \[' "${_init}" && ! grep -q "\"${_jax_plugin_pkg}\"" "${_init}"; then
               echo "[jax] patching plugin discovery list in ${_init}: prepending ${_jax_plugin_pkg}"
               ${PKG_SUDO_PLUGIN} sed -i "s/for pkg_name in \[/for pkg_name in [\"${_jax_plugin_pkg}\", /" "${_init}"
            fi
            # drop stale bytecode so the edited list is what actually imports
            ${PKG_SUDO_PLUGIN} rm -rf "$(dirname "${_init}")/__pycache__" 2>/dev/null || true
         done
      fi
   fi

   # ── Post-install smoke test ──────────────────────────────────────────
   # Catch broken installs at BUILD time instead of in the nightly. Guards
   # the two failure modes observed on Ubuntu 24.04 + ROCm 7.x:
   #   (1) `import jax` segfaults because the plugin kernel objects cannot be
   #       dlopen'd (compiler-rt-crtbegin vs libgcc frame registry -- the very
   #       thing JAX_CLANG_RUNTIME_BAZELOPTS above is meant to fix);
   #   (2) the ROCm PJRT plugin silently did not get installed, so jax imports
   #       but only exposes CPU ("Backend 'rocm' is not in the list of known
   #       backends"), seen when the plugin wheel step produced nothing.
   # Runs in a fresh env mirroring what the jax modulefile provides (PYTHONPATH
   # + JAX_PLATFORMS + libunwind LD_PRELOAD), so it does not depend on the
   # modulefile being written yet. On failure we `exit 1`, which triggers the
   # _jax_on_exit trap: it wipes the partial jax + jaxlib installs, removes the
   # (not-yet-written) modulefile, and drops the jax/jaxlib .FAILED markers.
   _jax_smoke_test() {
      echo ""
      echo "===== JAX post-install smoke test ====="
      local _rc _out
      # from-source branch unloaded rocm above; reload so the ROCm math libs
      # the plugin dlopens are on LD_LIBRARY_PATH (no-op if still loaded).
      module load ${ROCM_MODULE_NAME} 2>/dev/null || true
      local _env=( "PYTHONPATH=${JAXLIB_PATH}:${JAX_PATH}${PYTHONPATH:+:${PYTHONPATH}}" "JAX_PLATFORMS=rocm,cpu" )
      # ROCm 10.2+ moved libunwind from lib/llvm/lib/ into the per-triple subdir
      # lib/llvm/lib/x86_64-unknown-linux-gnu/. Prefer that, fall back to flat.
      local _libunwind="${ROCM_PATH_FOR_MODULE}/lib/llvm/lib/x86_64-unknown-linux-gnu/libunwind.so.1"
      [ -f "${_libunwind}" ] || _libunwind="${ROCM_PATH_FOR_MODULE}/lib/llvm/lib/libunwind.so.1"
      if [ -f "${_libunwind}" ]; then
         _env+=( "LD_PRELOAD=${_libunwind}${LD_PRELOAD:+:${LD_PRELOAD}}" )
      fi

      # (1) import must not crash. This exercises the plugin dlopen path
      #     (jax -> jaxlib/gpu_solver -> jax_rocm*_plugin/_solver.so).
      env "${_env[@]}" python3 -c 'import jax; print("jax", jax.__version__, "import OK")'
      _rc=$?
      if [ ${_rc} -ne 0 ]; then
         echo "[jax smoke test] FATAL: 'import jax' failed/segfaulted (rc=${_rc})." >&2
         echo "  The ROCm plugin objects likely cannot be dlopen'd on this distro" >&2
         echo "  (Ubuntu 24.04 compiler-rt-crtbegin vs libgcc frame registry -- see" >&2
         echo "  the JAX_CLANG_RUNTIME_BAZELOPTS toolchain note in this script)." >&2
         return 1
      fi

      # (2) the ROCm PJRT plugin must actually be installed for the plugin-based
      #     JAX lines. The pre-plugin lines build GPU support into jaxlib
      #     itself (no separate jax_rocm*_plugin dir), so skip them.
      if _jax_uses_plugin_wheels && ! ls -d ${JAXLIB_PATH}/jax_rocm*_plugin >/dev/null 2>&1; then
         echo "[jax smoke test] FATAL: no jax_rocm*_plugin found under ${JAXLIB_PATH};" >&2
         echo "  the ROCm PJRT plugin did not get installed -- jax would only see CPU." >&2
         return 1
      fi

      # (3) if a GPU is visible on the build node, try to enumerate a ROCm
      #     device. Two outcomes are distinguished here:
      #       - the 'rocm' backend fails to REGISTER ("not in the list of known
      #         backends" / "Unable to initialize backend 'rocm'") -> FATAL.
      #         This is a build defect (e.g. the plugin-discovery list omitted
      #         this build's jax_rocm*_plugin, patched above); it shipped
      #         silently once because this check used to only WARN. It cannot
      #         be transient, so fail the build.
      #       - any other non-enumeration (rc!=0 without that message) -> WARNING,
      #         since checks (1)+(2) already proved the backend is loadable and
      #         this is more likely transient GPU/driver state on the build node.
      if rocminfo 2>/dev/null | grep -q gfx; then
         _out=$(env "${_env[@]}" python3 -c 'import jax; print(jax.devices())' 2>&1); _rc=$?
         echo "${_out}"
         if [ ${_rc} -eq 0 ] && echo "${_out}" | grep -qiE 'rocm|gfx'; then
            echo "[jax smoke test] PASS: import + ROCm device enumeration OK."
         elif echo "${_out}" | grep -qiE "not in the list of known backends|Unable to initialize backend .rocm."; then
            echo "[jax smoke test] FATAL: the 'rocm' backend failed to register (rc=${_rc})." >&2
            echo "  jax sees only CPU/TPU -- this is a build defect, not transient GPU state." >&2
            echo "  Most often the jax_plugins/xla_rocm*/__init__.py plugin-discovery list does" >&2
            echo "  not include this build's plugin package (e.g. jax_rocm10_plugin); see the" >&2
            echo "  discovery-list patch earlier in this script." >&2
            return 1
         else
            echo "[jax smoke test] WARNING: jax.devices() did not enumerate a ROCm device (rc=${_rc})." >&2
            echo "  import + plugin checks passed and the rocm backend registered, so this looks" >&2
            echo "  like transient GPU/driver state on the build node -- verify GPU availability." >&2
         fi
      else
         echo "[jax smoke test] PASS (partial): import OK + plugin present; no GPU visible on build node, skipped device check."
      fi
      echo "======================================="
      return 0
   }
   if ! _jax_smoke_test; then
      echo "[jax] post-install smoke test FAILED; failing the build so the EXIT trap cleans up the broken install." >&2
      exit 1
   fi

   # Create a module file for jax
   #
   PKG_SUDO_MOD=$(_jax_sudo_for "${MODULE_PATH}")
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

   # ── XLA_FLAGS for the modulefile ─────────────────────────────────────
   # Triton GEMM is now left ENABLED (XLA's own default for supported
   # gfx targets). The historical `--xla_gpu_enable_triton_gemm=False`
   # (carried since commit fd96ac2, no recorded rationale) forces the
   # non-Triton hipBLASLt GEMM path, which SEGFAULTS on ROCm 7.2.4 /
   # MI300A (gfx942) when executing the compiled fused kernel of a plain
   # MLP -- reproduced with the jax examples/mnist_classifier.py nightly
   # test (1024-1024-10 layers): eager grad works, jit(grad) crashes with
   # triton off at any autotune level, and passes with triton on. Setting
   # it True (validated end-to-end: 10/10 epochs, ~94% test acc) restores
   # the working path. autotune_level=3 is retained unchanged.
   JAX_XLA_FLAGS="--xla_gpu_enable_triton_gemm=True --xla_gpu_autotune_level=3"
   # hipGraphLaunch of XLA command buffers aborts with "AQL packet is malformed"
   # on these releases (ROCR fix shipped in 7.2.1); an empty list disables them
   case "${ROCM_VERSION}" in
      7.1.1|7.2.0) JAX_XLA_FLAGS+=" --xla_gpu_enable_command_buffer=" ;;
   esac
   # XLA 0.9.1-0.9.x autotunes every hipBLASLt algorithm per GEMM through the
   # hipblaslt_fission backend: ~50 s per GEMM shape on gfx942 (mnist first epoch
   # ~880 s vs ~3 s without it), for ~35% more large-GEMM bf16 throughput.
   # The flag's default list is empty (= all backends), so "-hipblaslt_fission"
   # is a no-op: pass the keep-list. Older XLA aborts on the flag and newer XLA
   # has a different backend enum (ROCBLAS removed), hence the version window.
   _JAX_HELP_LUA=""
   _JAX_HELP_TCL=""
   if _jax_ver_ge "0.${JAX_VERSION}" 0.9.1 && ! _jax_ver_ge "0.${JAX_VERSION}" 0.10.0; then
      JAX_XLA_FLAGS+=" --xla_gpu_experimental_autotune_backends=triton,miopen,rocblas,hipblaslt,native_emitter,block_level_emitter"
      _jax_help="XLA_FLAGS excludes the hipblaslt_fission autotune backend (first compile on MI300A ~50 s per GEMM shape with it). For peak large-GEMM throughput: export XLA_FLAGS=\"--xla_gpu_enable_triton_gemm=True --xla_gpu_autotune_level=3\""
      _JAX_HELP_LUA="help([[${_jax_help}]])"$'\n'
      _JAX_HELP_TCL="proc ModulesHelp { } { puts stderr {${_jax_help}} }"$'\n'
      unset _jax_help
   fi

   # ── Device bitcode dir (ocml.bc etc.) for XLA ────────────────────────
   # A from-source jaxlib does NOT bundle the ROCm device libraries, so XLA
   # must locate them at runtime. XLA loads <dir>/ocml.bc directly from
   # --xla_gpu_cuda_data_dir (it does NOT append amdgcn/bitcode), and its
   # default (${ROCM_PATH}/amdgcn/bitcode) does not exist on ROCm >= 6, where
   # the bitcode lives under the versioned clang resource dir
   # (lib/llvm/lib/clang/<N>/lib/amdgcn/bitcode). Without this flag, any GPU
   # kernel that pulls in ocml (erf/tanh/truncated_normal -- i.e. most real
   # models) dies with "bitcode module not found at ./ocml.bc". Resolve the
   # dir at build time (prefer the clang resource path, fall back to the
   # legacy flat layout) and emit the flag only if ocml.bc is really there.
   _jax_bc=""
   for _cand in "${ROCM_PATH_FOR_MODULE}"/lib/llvm/lib/clang/*/lib/amdgcn/bitcode \
                "${ROCM_PATH_FOR_MODULE}"/amdgcn/bitcode; do
      if [ -f "${_cand}/ocml.bc" ]; then _jax_bc="${_cand}"; break; fi
   done
   if [ -n "${_jax_bc}" ]; then
      JAX_XLA_FLAGS+=" --xla_gpu_cuda_data_dir=${_jax_bc}"
      echo "jax: XLA device bitcode dir = ${_jax_bc}"
   else
      echo "jax: WARNING: ocml.bc not found under ${ROCM_PATH_FOR_MODULE}; XLA may fail to locate device bitcode at runtime"
   fi
   unset _jax_bc _cand

   # ── Modulefile flavor: Lua (Lmod) vs Tcl (classic Environment Modules) ─
   # Lmod consumes <name>.lua; classic Tcl environment-modules consumes an
   # extensionless Tcl file and CANNOT read .lua (a .lua modulefile is
   # invisible to a Tcl `module load jax`). Detect Lmod via its env markers;
   # default to Tcl when Lmod is absent. Mirrors fftw/hdf5/magma.
   if [ -n "${LMOD_VERSION:-}${LMOD_CMD:-}${LMOD_DIR:-}" ]; then
      _MODFILE="${MODULE_PATH}/0.${JAX_VERSION}.lua"; _MODFLAVOR="lua"
   else
      _MODFILE="${MODULE_PATH}/0.${JAX_VERSION}"; _MODFLAVOR="tcl"
   fi
   echo "jax: modulefile flavor = ${_MODFLAVOR} (${_MODFILE})"

   # Emit a python-load directive only when a cray-python module was needed
   # at build time (see JAX_RUNTIME_PYTHON_MODULE above). Blank otherwise.
   if [ -n "${JAX_RUNTIME_PYTHON_MODULE}" ]; then
      _JAX_PY_LUA="load(\"${JAX_RUNTIME_PYTHON_MODULE}\")"
      _JAX_PY_TCL="if { ![ is-loaded ${JAX_RUNTIME_PYTHON_MODULE} ] } { module load ${JAX_RUNTIME_PYTHON_MODULE} }"
   else
      _JAX_PY_LUA=""
      _JAX_PY_TCL=""
   fi

   # LD_PRELOAD for libunwind: ROCm 10.2+ relocated it from lib/llvm/lib/ into the
   # per-triple subdir lib/llvm/lib/x86_64-unknown-linux-gnu/. Resolve at build
   # time (prefer triple, fall back to flat) so the module self-adapts per ROCm;
   # emit nothing if neither exists.
   _jax_uw="${ROCM_PATH_FOR_MODULE}/lib/llvm/lib/x86_64-unknown-linux-gnu/libunwind.so.1"
   [ -f "${_jax_uw}" ] || _jax_uw="${ROCM_PATH_FOR_MODULE}/lib/llvm/lib/libunwind.so.1"
   if [ -f "${_jax_uw}" ]; then
      _JAX_UW_LUA="prepend_path(\"LD_PRELOAD\",\"${_jax_uw}\")"
      _JAX_UW_TCL="prepend-path LD_PRELOAD \"${_jax_uw}\""
   else
      _JAX_UW_LUA=""
      _JAX_UW_TCL=""
   fi

   # The - option suppresses tabs
   if [ "${_MODFLAVOR}" = "lua" ]; then
   cat <<-EOF | ${PKG_SUDO_MOD} tee ${_MODFILE}
	whatis("JAX version 0.${JAX_VERSION} with ROCm support")
	whatis("Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})")

	${_JAX_HELP_LUA}prereq("${ROCM_MODULE_NAME}")
	${_JAX_PY_LUA}
	setenv("XLA_FLAGS","${JAX_XLA_FLAGS}")
	setenv("JAX_PLATFORMS","rocm,cpu")
	${_JAX_UW_LUA}
	prepend_path("PYTHONPATH","${JAX_PATH}")
	prepend_path("PYTHONPATH","${JAXLIB_PATH}")
EOF
   else
   cat <<EOF | ${PKG_SUDO_MOD} tee ${_MODFILE}
#%Module1.0
module-whatis "JAX version 0.${JAX_VERSION} with ROCm support"
module-whatis "Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})"

${_JAX_HELP_TCL}prereq ${ROCM_MODULE_NAME}
${_JAX_PY_TCL}
setenv XLA_FLAGS "${JAX_XLA_FLAGS}"
setenv JAX_PLATFORMS "rocm,cpu"
${_JAX_UW_TCL}
prepend-path PYTHONPATH "${JAX_PATH}"
prepend-path PYTHONPATH "${JAXLIB_PATH}"
EOF
   fi
   unset _MODFILE _MODFLAVOR _JAX_PY_LUA _JAX_PY_TCL _JAX_UW_LUA _JAX_UW_TCL _jax_uw _JAX_HELP_LUA _JAX_HELP_TCL

fi
