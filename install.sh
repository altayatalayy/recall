#!/usr/bin/env bash

export PATH="$PATH:/usr/sbin:/sbin"

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
bin_dir="${HOME}/.local/bin"
unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
env_dir="${HOME}/.config/recall"
uuid="recall-focus@recall.local"
ext_dir="${HOME}/.local/share/gnome-shell/extensions/${uuid}"

for cmd in zig systemctl install sed id sudo setcap gdbus; do
    command -v "$cmd" >/dev/null 2>&1 || {
        echo "error: required command '$cmd' not found" >&2
        exit 1
    }
done

echo "Building (ReleaseFast)" >&2
zig build -Doptimize=ReleaseFast || {
    echo "error: zig build failed" >&2
    exit 1
}

echo "Installing binaries to ${bin_dir}" >&2
mkdir -p "$bin_dir" || {
    echo "error: could not create ${bin_dir}" >&2
    exit 1
}
install -m 0755 "${repo_dir}/zig-out/bin/recall" "${bin_dir}/recall" || {
    echo "error: could not install binary" >&2
    exit 1
}
install -m 0755 "${repo_dir}/zig-out/bin/recall-daemon" "${bin_dir}/recall-daemon" || {
    echo "error: could not install recall-daemon" >&2
    exit 1
}

echo "Installing hotkey helper to ${bin_dir}/recall-hotkey" >&2
install -m 0755 "${repo_dir}/zig-out/bin/recall-hotkey" "${bin_dir}/recall-hotkey" || {
    echo "error: could not install recall-hotkey" >&2
    exit 1
}

# recall-hotkey acquires the focused terminal's pty master via pidfd_getfd, which
# needs CAP_SYS_PTRACE under ptrace_scope=1. Grant it narrowly (not cap_sys_admin).
sudo setcap cap_sys_ptrace+ep "${bin_dir}/recall-hotkey" || {
    echo "warning: 'sudo setcap cap_sys_ptrace+ep ${bin_dir}/recall-hotkey' failed;" >&2
    echo "         run it manually or the hotkey cannot read the focused terminal." >&2
}

echo "Installing environment file to ${env_dir}/recall-daemon.env" >&2
mkdir -p "$env_dir" || {
    echo "error: could not create ${env_dir}" >&2
    exit 1
}
sed -e "s|@HOME@|${HOME}|g" -e "s|@UID@|$(id -u)|g" "${repo_dir}/systemd/recall-daemon.env.in" >"${env_dir}/recall-daemon.env" || {
    echo "error: could not write recall-daemon.env" >&2
    exit 1
}
chmod 0644 "${env_dir}/recall-daemon.env" || {
    echo "error: could not chmod recall-daemon.env" >&2
    exit 1
}

echo "Installing systemd --user units to ${unit_dir}" >&2
mkdir -p "$unit_dir" || {
    echo "error: could not create ${unit_dir}" >&2
    exit 1
}
install -m 0644 \
    "${repo_dir}/systemd/recall-daemon.service" \
    "${repo_dir}/systemd/recall-tickets.service" \
    "${repo_dir}/systemd/recall-tickets.timer" \
    "$unit_dir/" || {
    echo "error: could not install systemd units" >&2
    exit 1
}

echo "Reloading and enabling systemd --user units" >&2
systemctl --user daemon-reload || {
    echo "error: systemctl daemon-reload failed" >&2
    exit 1
}
systemctl --user enable --now recall-daemon.service || {
    echo "error: could not enable recall-daemon.service" >&2
    exit 1
}
systemctl --user enable --now recall-tickets.timer || {
    echo "error: could not enable recall-tickets.timer" >&2
    exit 1
}

echo "Restarting recall-daemon.service" >&2
systemctl --user restart recall-daemon.service || {
    echo "error: could not restart recall-daemon.service" >&2
    exit 1
}

echo "Installing GNOME extension to ${ext_dir}" >&2
mkdir -p "$ext_dir" || {
    echo "error: mkdir failed" >&2
    exit 1
}
cp "${repo_dir}/gnome-extension/${uuid}/metadata.json" \
    "${repo_dir}/gnome-extension/${uuid}/extension.js" "$ext_dir/" || {
    echo "error: cp failed" >&2
    exit 1
}
echo "to load the extension log out and log in" >&2
