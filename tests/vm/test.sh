#!/bin/bash
set -euo pipefail
[[ $(systemd-detect-virt) == kvm && -f /repo/cloud-config ]]
trap 'if (( $? )); then journalctl -b -t gnome-shell -n 30; fi; poweroff' EXIT
mkdir -p /store /nix/store /upper /work
mount -t 9p -o trans=virtio,version=9p2000.L,ro store /store
mount -t overlay overlay -o lowerdir=/store,upperdir=/upper,workdir=/work /nix/store
chown ubuntu /nix /nix/store
# Use the same tmux as the dev shell. Focal ships 3.0a without list-panes -f.
# shellcheck disable=SC1091
source /repo/env
ln --symbolic --force "${tmux:?}" /usr/local/bin/tmux
uid=$(id -u ubuntu)
systemctl start "user@$uid.service"
sudo -Hu ubuntu env "XDG_RUNTIME_DIR=/run/user/$uid" \
    "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$uid/bus" bash /repo/guest.sh
if [[ ! -e /installed ]]; then
    touch /installed
    trap - EXIT
    systemctl reboot
else
    echo RECALL_VM_PASSED
fi
