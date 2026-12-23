#!/bin/bash
set -euo pipefail
[[ $(systemd-detect-virt) == kvm && $HOME == /home/ubuntu && -f /installed ]]
export LIBGL_ALWAYS_SOFTWARE=1
gsettings set org.gnome.desktop.interface enable-animations false

# GNOME 3.36 does not report the PID of native Wayland windows.
if [[ $(gnome-shell --version) == "GNOME Shell 3.36"* ]]; then
    [[ $(uname -r) == 5.15.* ]]
    [[ -n ${DISPLAY-} ]] || exec xvfb-run -a bash /repo/desktop.sh
    export XDG_SESSION_TYPE=x11 GDK_BACKEND=x11
    gnome-shell --x11 &
else
    export XDG_SESSION_TYPE=wayland
    gsettings set org.gnome.shell welcome-dialog-last-shown-version 99.0
    gnome-shell --no-x11 --headless --wayland --virtual-monitor=1280x800 &
    export GDK_BACKEND=wayland WAYLAND_DISPLAY=wayland-0
fi
shell=$!
trap 'kill "$shell" 2>/dev/null || true' EXIT
gdbus wait --session --timeout 45 org.recall.Focus

# Wait for the startup overview before dismissing it. Otherwise Shell 42
# can steal focus from the first window.
if [[ $XDG_SESSION_TYPE == wayland ]]; then
    overview() {
        gdbus call --session --dest org.gnome.Shell --object-path /org/gnome/Shell \
            --method "org.freedesktop.DBus.Properties.$1" org.gnome.Shell OverviewActive "${@:2}"
    }
    until overview Get | grep -q true; do sleep 0.2; done
    overview Set '<false>'
    until overview Get | grep -q false; do sleep 0.2; done
fi

gjs /repo/terminal.js &
terminal=$!
until gdbus call --session --dest org.recall.Focus --object-path /org/recall/Focus \
    --method org.recall.Focus.GetFocused | grep -F "uint32 $terminal,"; do
    kill -0 "$terminal"
    sleep 1
done
recall-hotkey || {
    cat "$XDG_RUNTIME_DIR/recall-hotkey.log"
    exit 1
}
wait "$terminal"
