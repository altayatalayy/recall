#!/bin/bash
set -Eeuo pipefail
[[ $(systemd-detect-virt) == kvm && $HOME == /home/ubuntu && -f /repo/cloud-config ]]
# shellcheck disable=SC1091
source /repo/env
trap 'echo "Failed at $LINENO: $BASH_COMMAND"; journalctl --user -n 20' ERR
cd "$HOME"
export PATH="$HOME/.local/bin:${nix_bin:?}:$PATH"
export NIX_CONFIG='substituters ='
uname -r
gnome-shell --version
if [[ ! -e /installed ]]; then
    mkdir -p /nix/var/nix .config/recall
    nix-store --load-db </repo/db
    echo '[{"id":"local","kind":"local","server_opts":["-L","desktop"]}]' >.config/recall/hosts.json
    tmux -L desktop new-session -d -s desktop-test
    "${install:?}/bin/recall-install"
    "$install/bin/recall-install"
fi

# The unit can be active before the daemon has reconciled the host.
timeout 30 bash -c 'until recall list | grep -F desktop-test; do sleep 1; done'
systemctl --user is-active recall-daemon.service
systemctl --user is-active recall-tickets.timer
[[ -e /installed ]] || exit 0

timeout 90 bash /repo/desktop.sh
"${uninstall:?}/bin/recall-uninstall"
[[ ! -e .local/bin/recall && ! -e .local/bin/recall-hotkey ]]
[[ ! -e .local/share/gnome-shell/extensions/recall-focus@recall.local ]]
[[ -s .local/share/recall/recall.db ]]
