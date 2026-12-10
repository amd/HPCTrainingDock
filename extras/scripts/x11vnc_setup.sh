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

# Variables controlling setup process
BUILD_X11VNC=0

SUDO="sudo"
DEB_FRONTEND="DEBIAN_FRONTEND=noninteractive"

if [  -f /.singularity.d/Singularity ]; then
   SUDO=""
   DEB_FRONTEND=""
fi

# PKG_SUDO is independent of the install-path-derived SUDO: apt operates
# on root-owned /var/lib/{apt,dpkg} regardless of where the package files
# end up. See openmpi_setup.sh / audit_2026_05_01.md Issue 2.
PKG_SUDO=$([ "${EUID:-$(id -u)}" -eq 0 ] && echo "" || echo "sudo")

usage()
{
    echo "Usage:"
    echo "  --build-x11vnc [ BUILD_X11VNC ] default ${BUILD_X11VNC}"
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
      "--build-x11vnc")
         shift
	 BUILD_X11VNC=${1}
	 reset-last
	 ;;
      "--help")
          usage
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

${PKG_SUDO} apt-get update
ensure_os_packages xserver-xorg-video-dummy \
        lxde \
        x11-xserver-utils xdotool \
        xterm \
        gnome-themes-standard \
        gtk2-engines-pixbuf \
        gtk2-engines-murrine \
        libcanberra-gtk-module libcanberra-gtk3-module \
        fonts-liberation \
        xfonts-base xfonts-100dpi xfonts-75dpi xfonts-scalable xfonts-cyrillic \
        libopengl0 mesa-utils libglu1-mesa libgl1-mesa-dri libjpeg8 libjpeg62 \
        xauth xdg-utils \
        x11vnc \
	novnc \
	dbus-x11
echo "Starting dbus"
${SUDO} service dbus status
${SUDO} service dbus start
echo "Checking dbus status"
${SUDO} service dbus status

#curl -O https://bootstrap.pypa.io/get-pip.py && \
#    python3 get-pip.py && \
#    pip3 install --no-cache-dir \
#        setuptools && \

#     pip3 install -U https://github.com/novnc/websockify/archive/refs/tags/v0.10.0.tar.gz && \
#     mkdir /usr/local/noVNC && \
#     curl -s -L https://github.com/x11vnc/noVNC/archive/refs/heads/x11vnc.zip | \
#           bsdtar zxf - -C /usr/local/noVNC --strip-components 1 && \
#     (chmod a+x /usr/local/noVNC/utils/launch.sh || \
#         (chmod a+x /usr/local/noVNC/utils/novnc_proxy && \
#          ln -s -f /usr/local/noVNC/utils/novnc_proxy /usr/local/noVNC/utils/launch.sh))
#    #rm -rf /tmp/* /var/tmp/*
${SUDO} sed -i -e '/allowed_users/s/console/anybody/' /etc/X11/Xwrapper.config
