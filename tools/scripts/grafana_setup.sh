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

SUDO="sudo"

if [  -f /.singularity.d/Singularity ]; then
   SUDO=""
fi

# PKG_SUDO is independent of the install-path-derived SUDO: apt operates
# on root-owned /var/lib/{apt,dpkg} regardless of where the package files
# end up. See openmpi_setup.sh / audit_2026_05_01.md Issue 2.
PKG_SUDO=$([ "${EUID:-$(id -u)}" -eq 0 ] && echo "" || echo "sudo")

INSTALL_GRAFANA=0

usage()
{
   echo "Usage:"
   echo "  --help: display this usage information"
   echo "  --install-grafana: default value is 0, set it to 1 to install grafana"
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
          shift
          usage
          ;;
      "--install-grafana")
          shift
          INSTALL_GRAFANA=${1}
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

echo ""
echo "====================================="
echo "Installing Grafana:"
echo "INSTALL_GRAFANA is $INSTALL_GRAFANA"
echo "====================================="
echo ""

if [[ "$INSTALL_GRAFANA" == "0" ]];then
   exit
fi

# fix the nodejs install if broken
pushd /etc/apt/sources.list.d
ls -lsa
rm -f  nodesource.list
${PKG_SUDO} apt-get --fix-broken install
${PKG_SUDO} apt-get update
${PKG_SUDO} apt-get remove nodejs
${PKG_SUDO} apt-get remove nodejs-doc
popd

${PKG_SUDO} apt-get update
ensure_os_packages apt-transport-https software-properties-common  adduser libfontconfig1 wget curl
wget -q https://dl.grafana.com/enterprise/release/grafana-enterprise_8.3.4_amd64.deb
${SUDO} dpkg -i grafana-enterprise_8.3.4_amd64.deb
echo "deb https://packages.grafana.com/enterprise/deb stable main" | tee -a /etc/apt/sources.list.d/grafana.list
echo "deb [signed-by=/usr/share/keyrings/yarnkey.gpg] https://dl.yarnpkg.com/debian stable main" | tee /etc/apt/sources.list.d/yarn.list
ensure_os_packages gnupg
wget -qO - https://www.mongodb.org/static/pgp/server-6.0.asc -O server-6.0.asc
${PKG_SUDO} apt-key add server-6.0.asc
echo "deb [trusted=yes arch=amd64,arm64 ] https://repo.mongodb.org/apt/ubuntu jammy/mongodb-org/6.0 multiverse" | tee /etc/apt/sources.list.d/mongodb-org.list
wget -q -O - https://packages.grafana.com/gpg.key | apt-key add -
curl -sL https://dl.yarnpkg.com/debian/pubkey.gpg | gpg --dearmor | tee /usr/share/keyrings/yarnkey.gpg > /dev/null
${PKG_SUDO} apt-get update
ensure_os_packages mongodb-org
ensure_os_packages tzdata systemd apt-utils npm vim net-tools
${SUDO} mkdir -p /nonexistent
/usr/sbin/grafana-cli plugins install michaeldmoore-multistat-panel
/usr/sbin/grafana-cli plugins install ae3e-plotly-panel
/usr/sbin/grafana-cli plugins install natel-plotly-panel
/usr/sbin/grafana-cli plugins install grafana-image-renderer
${PKG_SUDO} apt-get autoremove -y
${SUDO} chown root:grafana /etc/grafana
pushd /var/lib/grafana/plugins/omniperfData_plugin
npm install
npm run build
curl --compressed -o- -L https://yarnpkg.com/install.sh | bash
${PKG_SUDO} apt-get autoremove -y
${PKG_SUDO} apt-get autoclean -y
popd
pushd /var/lib/grafana/plugins/custom-svg
${SUDO} sed -i "s/  bindIp.*/  bindIp: 0.0.0.0/" /etc/mongod.conf
${SUDO} mkdir -p /var/lib/grafana
${SUDO} touch /var/lib/grafana/grafana.lib
${SUDO} chown grafana:grafana /var/lib/grafana/grafana.lib
popd
rm grafana-enterprise_8.3.4_amd64.deb server-6.0.asc

# switch Grafana port to 4000
sed -i "s/^;http_port = 3000/http_port = 4000/" /etc/grafana/grafana.ini
sed -i "s/^http_port = 3000/http_port = 4000/" /usr/share/grafana/conf/defaults.ini
