#!/usr/bin/env bash

fail() {
    echo "error: $*" >&2
    exit 1
}

profile="${XDG_STATE_HOME:-$HOME/.local/state}/recall/profile"
bin="$HOME/.local/bin"
units="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
hosts="${XDG_CONFIG_HOME:-$HOME/.config}/recall/hosts.json"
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
    for tool in nix-env sudo setcap tmux; do
        command -v "$tool" >/dev/null || fail "$tool is required"
    done

    [[ -n ${RECALL_PACKAGE:-} ]] || fail "Missing Recall package"
    for program in recall recall-daemon recall-hotkey; do
        [[ -x $RECALL_PACKAGE/bin/$program ]] || fail "Missing executable: $program"
    done

    session=$(systemctl --user show-environment) || fail "No systemd user session"
    session_path=$(sed --quiet 's/^PATH=//p' <<<"$session")

    # Without hosts.json, Recall manages one local host that runs tmux from PATH.
    local_tmux=(tmux)
    if [[ -f $hosts ]]; then
        listing=$(jq --raw-output '.[] | select(.kind == "local") | .tmux // "tmux"' "$hosts") ||
            fail "Cannot read $hosts"
        local_tmux=()
        [[ -z $listing ]] || mapfile -t local_tmux <<<"$listing"
    fi

    # A tmux client cannot talk to a server of another version. The daemon runs each local
    # host's tmux from the session PATH unless hosts.json sets its path.
    shell_version=$(tmux -V) || fail "Cannot run $(command -v tmux)"
    for path in "${local_tmux[@]}"; do
        if [[ $path == tmux ]]; then
            path=$(PATH=$session_path command -v tmux) ||
                fail "Add tmux to the PATH of your systemd user session or set its path in $hosts"
        fi
        version=$("$path" -V) || fail "Cannot run $path"
        [[ $version == "$shell_version" ]] ||
            fail "Your shell runs $shell_version, but Recall runs $version from $path. Use one tmux."
    done

    mkdir --parents "${profile%/*}" "$units" "$bin" "$extension_dir" ||
        fail "Cannot create Recall directories"

    # File capabilities must be applied to a private copy outside the Nix store.
    staged=$(mktemp "$bin/.recall-hotkey.XXXXXXXX") || fail "Cannot stage the hotkey"
    trap 'rm --force "$staged"' EXIT
    install --mode=0700 "$RECALL_PACKAGE/bin/recall-hotkey" "$staged" ||
        fail "Cannot install $hotkey"
    sudo "$(command -v setcap)" cap_sys_ptrace+ep "$staged" ||
        fail "Cannot grant the hotkey access to the focused terminal"

    nix-env --profile "$profile" --set "$RECALL_PACKAGE" || fail "Cannot set Recall profile"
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
    gjs "$RECALL_SETTINGS" "$RECALL_ACTION" || fail "Cannot configure Recall Focus"
elif [[ $RECALL_ACTION == install ]]; then
    echo "warning: Install gjs or enable Recall Focus manually after signing in." >&2
fi

share="$profile/share"
if [[ $RECALL_ACTION == install ]] && command -v gnome-shell >/dev/null; then
    version=$(LC_ALL=C gnome-shell --version) || fail "Cannot identify GNOME Shell"
    case $version in
        "GNOME Shell 3.36."* | "GNOME Shell 42."* | "GNOME Shell 42") share+=/recall/legacy ;;
    esac
fi
for file in extension.js metadata.json; do
    manage_link "$share/$extension/$file" "$extension_dir/$file"
    if [[ $RECALL_ACTION == uninstall ]]; then
        manage_link "$share/recall/legacy/$extension/$file" "$extension_dir/$file"
    fi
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

    if [[ -d $extension_dir ]]; then
        rmdir --ignore-fail-on-non-empty "$extension_dir" || fail "Cannot remove $extension_dir"
    fi

    rm --force "$profile" "$profile"-[0-9]*-link || fail "Cannot remove Recall profile"
fi
