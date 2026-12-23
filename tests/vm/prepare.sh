#!/bin/bash
set -euo pipefail
[[ $(systemd-detect-virt) == kvm && -f /repo/cloud-config ]]
trap 'poweroff' EXIT
export DEBIAN_FRONTEND=noninteractive
# shellcheck disable=SC1091
source /etc/os-release
extra=()
case $VERSION_ID in
20.04) extra=(linux-generic-hwe-20.04 xvfb xauth) ;;
22.04) extra=(xvfb xauth) ;;
esac
apt-get -o Acquire::Retries=3 update
apt-get install --yes --no-install-recommends gnome-shell gjs gir1.2-vte-2.91 \
    fonts-dejavu-core dbus-user-session libgl1-mesa-dri "${extra[@]}"
systemctl set-default multi-user.target
echo RECALL_VM_PREPARED
