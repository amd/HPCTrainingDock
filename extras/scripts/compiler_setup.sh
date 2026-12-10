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

DISTRO=`cat /etc/os-release | grep '^NAME' | sed -e 's/NAME="//' -e 's/"$//' | tr '[:upper:]' '[:lower:]' `
DISTRO_VERSION=`cat /etc/os-release | grep '^VERSION_ID' | sed -e 's/VERSION_ID="//' -e 's/"$//' | tr '[:upper:]' '[:lower:]' `

SUDO="sudo"
DEB_FRONTEND="DEBIAN_FRONTEND=noninteractive"

if [  -f /.singularity.d/Singularity ]; then
   SUDO=""
   DEB_FRONTEND=""
fi

# PKG_SUDO is independent of the install-path-derived SUDO: apt/yum/dnf
# operate on root-owned /var/lib/{apt,dpkg,rpm} regardless of where the
# package files end up. See openmpi_setup.sh / audit_2026_05_01.md
# Issue 2.
PKG_SUDO=$([ "${EUID:-$(id -u)}" -eq 0 ] && echo "" || echo "sudo")

echo ""
echo "############# Compiler Setup script ################"
echo ""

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

${PKG_SUDO} apt-get update
ensure_os_packages software-properties-common
${PKG_SUDO} add-apt-repository -y ppa:ubuntu-toolchain-r/test

# autodetecting default version for distro and getting available gcc version list
GCC_BASE_VERSION=`ls /usr/bin/gcc-* | cut -f2 -d'-' | grep '^[[:digit:]]' | head -1`
#GCC_VERSION_LIST=`apt list |grep '^gcc-[[:digit:]]*\/' |cut -f2 -d'-' | cut -f1 -d'/' | sort -n | tr '\n' ' '`
GCC_VERSION_LIST=""
echo "GCC_BASE_VERSION is ${GCC_BASE_VERSION}, GCC_VERSION_LIST is ${GCC_VERSION_LIST}"

${PKG_SUDO} DEBIAN_FRONTEND=noninteractive apt-get -qy install gcc-$GCC_BASE_VERSION-offload-amdgcn

MODULE_PATH=/etc/lmod/modules/Linux/gcc
${SUDO} mkdir -p ${MODULE_PATH}


val=80
for GCC_VERSION in ${GCC_VERSION_LIST}
do
   result=`echo $GCC_VERSION | awk '$1<$GCC_BASE_VERSION'` && echo $result
   if [[ "$GCC_VERSION" -lt "$GCC_BASE_VERSION" ]]; then
      continue
   fi
   echo "Adding GCC_VERSION $GCC_VERSION"
   ${PKG_SUDO} DEBIAN_FRONTEND=noninteractive apt-get -qqy install gcc-$GCC_VERSION g++-$GCC_VERSION gfortran-$GCC_VERSION libstdc++-$GCC_VERSION-dev
   ${SUDO} update-alternatives \
         --install /usr/bin/gcc      gcc      /usr/bin/gcc-$GCC_VERSION      $val \
         --slave   /usr/bin/g++      g++      /usr/bin/g++-$GCC_VERSION           \
         --slave   /usr/bin/gfortran gfortran /usr/bin/gfortran-$GCC_VERSION      \
         --slave   /usr/bin/gcov     gcov     /usr/bin/gcov-$GCC_VERSION
   ${PKG_SUDO} DEBIAN_FRONTEND=noninteractive apt-get -qy install gcc-$GCC_VERSION-offload-amdgcn
   val=$((val - 5))
# The - option suppresses tabs
   cat <<-EOF | ${SUDO} tee ${MODULE_PATH}/${GCC_VERSION}.lua
	whatis("GCC Version ${GCC_VERSION} compiler")
	whatis("Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})")
	setenv("CC", "/usr/bin/gcc-${GCC_VERSION}")
	setenv("CXX", "/usr/bin/g++-${GCC_VERSION}")
	setenv("F77", "/usr/bin/gfortran-${GCC_VERSION}")
	setenv("F90", "/usr/bin/gfortran-${GCC_VERSION}")
	setenv("FC", "/usr/bin/gfortran-${GCC_VERSION}")
	setenv("OMPI_CC", "/usr/bin/gcc-${GCC_VERSION}")
	setenv("OMPI_CXX", "/usr/bin/g++-${GCC_VERSION}")
	setenv("OMPI_FC", "/usr/bin/gfortran-${GCC_VERSION}")
	append_path("INCLUDE_PATH", "/usr/include")
	prepend_path("LIBRARY_PATH", "/usr/lib/gcc/x86_64-linux-gnu/${GCC_VERSION}")
	prepend_path("LD_LIBRARY_PATH", "/usr/lib/gcc/x86_64-linux-gnu/${GCC_VERSION}")
	family("compiler")
EOF
done

cat <<-EOF | ${SUDO} tee ${MODULE_PATH}/base.lua
	whatis("GCC Version base version (${GCC_BASE_VERSION}) compiler")
	whatis("Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})")
	setenv("CC", "/usr/bin/gcc")
	setenv("CXX", "/usr/bin/g++")
	setenv("F77", "/usr/bin/gfortran")
	setenv("F90", "/usr/bin/gfortran")
	setenv("FC", "/usr/bin/gfortran")
	setenv("OMPI_CC", "/usr/bin/gcc")
	setenv("OMPI_CXX", "/usr/bin/g++")
	setenv("OMPI_FC", "/usr/bin/gfortran")
	append_path("INCLUDE_PATH", "/usr/include")
	prepend_path("LIBRARY_PATH", "/usr/lib/gcc/x86_64-linux-gnu/${GCC_BASE_VERSION}")
	prepend_path("LD_LIBRARY_PATH", "/usr/lib/gcc/x86_64-linux-gnu/${GCC_BASE_VERSION}")
	family("compiler")
EOF

cat <<-EOF | ${SUDO} tee ${MODULE_PATH}/.version
	#%Module
	set ModulesVersion "${GCC_BASE_VERSION}"
EOF

# Install the default clang version before getting the base version for the distro
${PKG_SUDO} DEBIAN_FRONTEND=noninteractive apt-get -q install -y clang
CLANG_BASE_VERSION=`ls /usr/bin/clang-* | cut -f2 -d'-' | grep '^[[:digit:]]'`
#CLANG_VERSION_LIST=`apt list |grep '^clang-[[:digit:]]*\/' |cut -f2 -d'-' | cut -f1 -d'/' | sort -n | tr '\n' ' '`
CLANG_VERSION_LIST=""
echo "CLANG_BASE_VERSION is ${CLANG_BASE_VERSION}, CLANG_VERSION_LIST is ${CLANG_VERSION_LIST}"

MODULE_PATH=/etc/lmod/modules/Linux/clang
${SUDO} mkdir -p ${MODULE_PATH}

val=80
for CLANG_VERSION in ${CLANG_VERSION_LIST}
do
   if [ "$CLANG_VERSION" -lt "$CLANG_BASE_VERSION" ]; then
      continue
   fi
   ${PKG_SUDO} apt-get -qq update && ${PKG_SUDO} DEBIAN_FRONTEND=noninteractive apt-get -q install -y clang-$CLANG_VERSION libomp-$CLANG_VERSION-dev
   ${SUDO} update-alternatives \
	 --install /usr/bin/clang     clang     /usr/bin/clang-$CLANG_VERSION      $val \
	 --slave   /usr/bin/clang++   clang++   /usr/bin/clang++-$CLANG_VERSION         \
	 --slave   /usr/bin/clang-cpp clang-cpp /usr/bin/clang-cpp-$CLANG_VERSION
   val=$((val - 5))
   cat <<-EOF | ${SUDO} tee ${MODULE_PATH}/${CLANG_VERSION}.lua
	whatis("Clang (LLVM) Version ${CLANG_VERSION} compiler")
	whatis("Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})")
	setenv("CC", "/usr/bin/clang-${CLANG_VERSION}")
	setenv("CXX", "/usr/bin/clang++-${CLANG_VERSION}")
	setenv("F77", "/usr/bin/flang-${CLANG_VERSION}")
	setenv("F90", "/usr/bin/flang-${CLANG_VERSION}")
	setenv("FC", "/usr/bin/flang-${CLANG_VERSION}")
	setenv("OMPI_CC", "/usr/bin/clang-${CLANG_VERSION}")
	setenv("OMPI_CXX", "/usr/bin/clang++-${CLANG_VERSION}")
	setenv("OMPI_FC", "/usr/bin/flang-${CLANG_VERSION}")
	append_path("INCLUDE_PATH", "/usr/include")
	prepend_path("LIBRARY_PATH", "/usr/lib/llvm-${CLANG_VERSION}/lib")
	prepend_path("LD_LIBRARY_PATH", "/usr/lib/llvm-${CLANG_VERSION}/lib")
	family("compiler")
EOF
done

cat <<-EOF | ${SUDO} tee ${MODULE_PATH}/base.lua
	whatis("Clang (LLVM) Base version ${CLANG_BASE_VERSION} compiler")
	whatis("Built by: ${LEAF_SCRIPT_NAME}@${LEAF_SCRIPT_COMMIT:0:12} (${LEAF_SCRIPT_DIRTY})")
	setenv("CC", "/usr/bin/clang")
	setenv("CXX", "/usr/bin/clang++")
	setenv("F77", "/usr/bin/flang")
	setenv("F90", "/usr/bin/flang")
	setenv("FC", "/usr/bin/flang")
	setenv("OMPI_CC", "/usr/bin/clang")
	setenv("OMPI_CXX", "/usr/bin/clang++")
	setenv("OMPI_FC", "/usr/bin/flang")
	append_path("INCLUDE_PATH", "/usr/include")
	prepend_path("LIBRARY_PATH", "/usr/lib/llvm-${CLANG_BASE_VERSION}/lib")
	prepend_path("LD_LIBRARY_PATH", "/usr/lib/llvm-${CLANG_BASE_VERSION}/lib")
	family("compiler")
EOF

cat <<-EOF | ${SUDO} tee ${MODULE_PATH}/.version
	#%Module
	set ModulesVersion "${CLANG_BASE_VERSION}"
EOF

${SUDO} chmod u+s /usr/bin/update-alternatives

# To change GCC version
# dad 3/23/23 add next line back in
#${SUDO} update-alternatives --config gcc
#${SUDO} update-alternatives --config clang

${PKG_SUDO} apt-get autoremove
${PKG_SUDO} apt-get -qy clean && ${SUDO} rm -rf /var/lib/apt/lists/*

# ${SUDO} apt purge --autoremove -y gcc-11

${SUDO} rm -rf /etc/apt/trusted.gpg.d/ubuntu-toolchain-r_ubuntu_test.gpg
${SUDO} rm -rf /etc/apt/sources.list.d/ubuntu-toolchain-r-ubuntu-test-focal.list
