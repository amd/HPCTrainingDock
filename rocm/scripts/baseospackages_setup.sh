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

# Autodetect defaults
DISTRO=`cat /etc/os-release | grep '^NAME' | sed -e 's/NAME="//' -e 's/"$//' | tr '[:upper:]' '[:lower:]' `
DISTRO_VERSION=`cat /etc/os-release | grep '^VERSION_ID' | sed -e 's/VERSION_ID="//' -e 's/"$//' | tr '[:upper:]' '[:lower:]' `
DISTRO_CODENAME=`cat /etc/os-release | grep '^VERSION_CODENAME' | sed -e 's/VERSION_CODENAME=//' -e 's/"$//' | tr '[:upper:]' '[:lower:]' `
SUDO="sudo"
DEB_FRONTEND="DEBIAN_FRONTEND=noninteractive"

if [  -f /.singularity.d/Singularity ]; then
   SUDO=""
   DEB_FRONTEND=""
fi

# PKG_SUDO is independent of the install-path-derived SUDO: apt/yum
# operate on root-owned /var/lib/{apt,dpkg,rpm} regardless of where the
# package files end up. See openmpi_setup.sh / audit_2026_05_01.md
# Issue 2.
PKG_SUDO=$([ "${EUID:-$(id -u)}" -eq 0 ] && echo "" || echo "sudo")

RHEL_COMPATIBLE=0
if [[ "${DISTRO}" = "red hat enterprise linux" || "${DISTRO}" = "rocky linux" || "${DISTRO}" == "almalinux" ]]; then
   RHEL_COMPATIBLE=1
fi

echo ""
echo "==================================="
echo "Starting BaseOSPackages Install with"
echo "DISTRO: $DISTRO" 
echo "DISTRO_VERSION: $DISTRO_VERSION" 
echo "DISTRO_CODENAME is $DISTRO_CODENAME"
echo "==================================="
echo ""

if [ "${DISTRO}" = "ubuntu" ]; then

   export DEBIAN_FRONTEND=noninteractive
   # Python3-dev and python3-venv are for AI/ML
   # Make sure we have a default compiler for the system -- gcc, g++, gfortran
   SUDO_COMMAND=`which sudo`
   if [ "${SUDO_COMMAND}" != "/usr/bin/sudo" ]; then
      apt-get -q -y update
      apt-get -q -y install ${SUDO}
   fi
   ${PKG_SUDO} apt-get -q -y update
   ${PKG_SUDO} apt-get dist-upgrade -y
   ensure_os_packages build-essential cmake libnuma1 wget gnupg2 m4 bash-completion git-core autoconf libtool autotools-dev \
      lsb-release libpapi-dev libpfm4-dev libudev1 rpm librpm-dev curl apt-utils vim tmux rsync ${SUDO} \
      bison flex texinfo libnuma-dev pkg-config libibverbs-dev rdmacm-utils ssh locales gpg ca-certificates \
      gcc g++ gfortran ninja-build libtbb-dev nano ccache

# Install python packages
   ensure_os_packages python3-pip python3-dev python3-venv

   # Profiler-GUI runtime deps (see MPI-examples/cg-solver-example/docs/PROFILER_ISSUES.md
   # §2.1/§2.3). Placed in the base OS layer so they land in the runtime image, not just a
   # tool-build image: default-jre lets TAU's paraprof start; libturbojpeg ships
   # libturbojpeg.so.0 (fixes TurboVNC's Xvnc); xvfb + libxcb-cursor0 let CubeGUI (Qt/xcb)
   # render on a headless node so screenshots can be scripted. NB: on Ubuntu 24.04 the
   # runtime TurboJPEG package is 'libturbojpeg' (not the Debian-era 'libturbojpeg0').
   ensure_os_packages \
      default-jre libturbojpeg xvfb libxcb-cursor0

   ${SUDO} localedef -i en_US -c -f UTF-8 -A /usr/share/locale/locale.alias en_US.UTF-8
elif [[ "${RHEL_COMPATIBLE}" == 1 ]]; then
   if [[ `type sudo |& grep "not found" | wc -l` == "1" ]]; then
      yum install -y which sudo
   fi
   # EPEL + CRB (CodeReady Builder) provide the -devel packages below
   # (dpkg-devel, numactl-devel, papi-devel, ...) and many ROCm runtime deps.
   # rocky/alma ship an `epel-release` package and name the CRB repo `crb`;
   # Red Hat UBI (redhat/ubi9) has neither -- it has no epel-release package
   # (install the Fedora EPEL RPM by URL) and names CRB
   # `ubi-9-codeready-builder-rpms`. Enable all candidates so the same code
   # path works on rocky, almalinux and UBI.
   ${PKG_SUDO} yum install -y epel-release || \
      ${PKG_SUDO} dnf install -y https://dl.fedoraproject.org/pub/epel/epel-release-latest-9.noarch.rpm || true
   ${PKG_SUDO} dnf config-manager --set-enabled crb 2>/dev/null || true
   ${PKG_SUDO} dnf config-manager --set-enabled ubi-9-codeready-builder-rpms 2>/dev/null || true
   ${PKG_SUDO} /usr/bin/crb enable 2>/dev/null || true
   ${PKG_SUDO} yum groupinstall -y "Development Tools"
   #${PKG_SUDO} yum install -y ${SUDO}
   ${PKG_SUDO} yum install -y --allowerasing curl dpkg-devel numactl-devel openmpi-devel papi-devel python3-pip wget zlib-devel 
   # Profiler-GUI runtime deps (see PROFILER_ISSUES.md §2.1/§2.3): java for TAU paraprof,
   # turbojpeg for TurboVNC's Xvnc, Xvfb + xcb-util-cursor for headless CubeGUI (Qt/xcb).
   # Best-effort (|| true) so a package absent on a given RHEL variant/repo set cannot
   # abort the base OS layer.
   ${PKG_SUDO} yum install -y java-latest-openjdk turbojpeg xorg-x11-server-Xvfb xcb-util-cursor || true
   ${PKG_SUDO} yum clean all
elif [ "${DISTRO}" = "opensuse leap" ]; then
   ${SUDO} zypper update -y && \
   ${SUDO} zypper dist-upgrade -y && \
   ${SUDO} zypper install -y -t pattern devel_basis && \
   ${SUDO} zypper install -y python3-pip openmpi3-devel gcc-c++ git libnuma-devel dpkg-devel rpm-build wget curl binutils-gold
else
   echo "DISTRO version ${DISTRO} not recognized or supported"
   exit
fi

#if [[ "${DISTRO}" == "ubuntu" ]]; then
#   # Instructions from https://apt.kitware.com/
#   # Remove standard version installed with ubuntu packages
#   ${PKG_SUDO} apt-get purge --auto-remove -y cmake
#
#   # Step 1
#   ${PKG_SUDO} apt-get -y update
#   ${PKG_SUDO} DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates gpg wget
#   # Step 2
#   test -f /usr/share/doc/kitware-archive-keyring/copyright || \
#      wget -O - https://apt.kitware.com/keys/kitware-archive-latest.asc 2>/dev/null | \
#      gpg --dearmor - | ${SUDO} tee /usr/share/keyrings/kitware-archive-keyring.gpg >/dev/null
#   # Step 3
#   echo "deb [signed-by=/usr/share/keyrings/kitware-archive-keyring.gpg] https://apt.kitware.com/ubuntu/ ${DISTRO_CODENAME} main" | \
#      ${SUDO} tee /etc/apt/sources.list.d/kitware.list >/dev/null
#   # Step 4
#   ${PKG_SUDO} apt-get -y update
#   test -f /usr/share/doc/kitware-archive-keyring/copyright || \
#      ${SUDO} rm /usr/share/keyrings/kitware-archive-keyring.gpg
#   # Step 5
#   ${PKG_SUDO} DEBIAN_FRONTEND=noninteractive apt-get install -y kitware-archive-keyring
#
#   ${PKG_SUDO} DEBIAN_FRONTEND=noninteractive apt-get install -y cmake=3.31.6-0kitware1ubuntu22.04.1
#   CMAKE_VERSION=`cmake --version`
#   echo "Installed latest version of cmake ($CMAKE_VERSION)"
#else
#   CMAKE_VERSION=`cmake --version | head -1`
#   echo "CMAKE_VERSION ${CMAKE_VERSION}"
#   CMAKE_VERSION_OK=`echo $CMAKE_VERSION | awk '$1>3.28.3'` && echo $CMAKE_VERSION_OK
#   echo "CMAKE_VERSION_OK: ${CMAKE_VERSION_OK}"
#   if [[ "${CMAKE_VERSION_OK}" = "" ]]; then
#   else
    if [ "${DISTRO}" = "ubuntu" ]; then
       result=`echo $DISTRO_VERSION | awk '$1<24.00'` && echo $result
       if [[ "${result}" ]]; then
          echo "Installing cmake 3.28.3"
          ${SUDO} python3 -m pip install 'cmake==3.28.3'
       fi
    fi
#fi
