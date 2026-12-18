#!/usr/bin/env bash

fail() {
    echo "error: $*" >&2
    exit 1
}

profile="${XDG_STATE_HOME:-$HOME/.local/state}/recall/profile"
bin="$HOME/.local/bin"
tmux_dir="$HOME/.local/lib/recall"
units="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
extension="gnome-shell/extensions/recall-focus@recall.local"
extension_dir="${XDG_DATA_HOME:-$HOME/.local/share}/$extension"
hotkey="$bin/recall-hotkey"

manage_link() {
    local source="$1" target="$2"

    if [[ $RECALL_ACTION == install ]]; then
        ln --symbolic --force --no-target-directory "$source" "$target" ||
            fail "Cannot link $target"
    elif [[ -L $target && $(readlink "$target") == "$source" ]]; then
        unlink "$target" || fail "Cannot remove $target"
    fi
}

command -v systemctl >/dev/null || fail "systemctl is required"

case ${RECALL_ACTION:-} in
install)
    for tool in nix-env sudo setcap; do
        command -v "$tool" >/dev/null || fail "$tool is required"
    done

    tmux_bin=$(command -v tmux) || fail "Install tmux before installing Recall"
    # A shell inside a Recall-managed server can inherit the private link.
    if [[ $tmux_bin == "$tmux_dir/tmux" ]]; then
        tmux_bin=$(readlink "$tmux_bin") || fail "Cannot read $tmux_bin"
    fi
    [[ $tmux_bin == /* && -f $tmux_bin && -x $tmux_bin ]] ||
        fail "Expected an absolute path to a tmux executable, got $tmux_bin"

    [[ -n ${RECALL_PACKAGE:-} ]] || fail "Missing Recall package"
    for program in recall recall-daemon recall-hotkey; do
        [[ -x $RECALL_PACKAGE/bin/$program ]] || fail "Missing executable: $program"
    done

    systemctl --user show-environment >/dev/null || fail "No systemd user session"

    mkdir --parents "${profile%/*}" "$units" "$bin" "$tmux_dir" "$extension_dir" ||
        fail "Cannot create Recall directories"

    # File capabilities must be applied to a private copy outside the Nix store.
    staged=$(mktemp "$bin/.recall-hotkey.XXXXXXXX") || fail "Cannot stage the hotkey"
    trap 'rm --force "$staged"' EXIT
    install --mode=0700 "$RECALL_PACKAGE/bin/recall-hotkey" "$staged" ||
        fail "Cannot install $hotkey"
    sudo "$(command -v setcap)" cap_sys_ptrace+ep "$staged" ||
        fail "Cannot grant the hotkey access to the focused terminal"

    nix-env --profile "$profile" --set "$RECALL_PACKAGE" || fail "Cannot set Recall profile"
    manage_link "$tmux_bin" "$tmux_dir/tmux"
    mv --force --no-target-directory "$staged" "$hotkey" || fail "Cannot replace $hotkey"
    trap - EXIT
    ;;
uninstall)
    [[ -L $profile ]] || exit 0

    systemctl --user stop recall-tickets.timer recall-tickets.service recall-daemon.service ||
        fail "Cannot stop Recall units"
    systemctl --user disable recall-tickets.timer recall-daemon.service ||
        fail "Cannot disable Recall units"
    ;;
*)
    fail "Run nix run .#install or nix run .#uninstall"
    ;;
esac

for program in recall recall-daemon; do
    manage_link "$profile/bin/$program" "$bin/$program"
done

for unit in recall-daemon.service recall-tickets.service recall-tickets.timer; do
    manage_link "$profile/lib/systemd/user/$unit" "$units/$unit"
done

if command -v gjs >/dev/null; then
    gjs --module "$RECALL_SETTINGS" "$RECALL_ACTION" || fail "Cannot configure Recall Focus"
elif [[ $RECALL_ACTION == install ]]; then
    echo "warning: Install gjs or enable Recall Focus manually after signing in." >&2
fi

for file in extension.js metadata.json; do
    manage_link "$profile/share/$extension/$file" "$extension_dir/$file"
done

systemctl --user daemon-reload || fail "Cannot reload systemd user units"

if [[ $RECALL_ACTION == install ]]; then
    # systemd resolves profile links to the current store path when enabling units.
    systemctl --user enable --force recall-daemon.service recall-tickets.timer ||
        fail "Cannot enable Recall units"
    systemctl --user restart recall-daemon.service recall-tickets.timer ||
        fail "Cannot start Recall units"
else
    if cmp --silent "$profile/bin/recall-hotkey" "$hotkey"; then
        unlink "$hotkey" || fail "Cannot remove $hotkey"
    fi

    if [[ -L $tmux_dir/tmux ]]; then
        unlink "$tmux_dir/tmux" || fail "Cannot remove the Recall tmux link"
        rmdir --ignore-fail-on-non-empty "$tmux_dir" || fail "Cannot remove $tmux_dir"
    fi

    if [[ -d $extension_dir ]]; then
        rmdir --ignore-fail-on-non-empty "$extension_dir" || fail "Cannot remove $extension_dir"
    fi

    rm --force "$profile" "$profile"-[0-9]*-link || fail "Cannot remove Recall profile"
fi
