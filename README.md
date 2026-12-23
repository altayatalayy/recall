# recall

Recall saves tmux sessions in SQLite and restores their windows, panes, working
directories and layouts. Use the fuzzy picker to attach to a live session or
restore an archived one. It lists live sessions first, then archived ones, each
ordered by last use.

Recall snapshots each host on connection and every 30 seconds thereafter. Changes
since the last snapshot can be lost, including sessions created and closed between
polls. Closing a session keeps its most recent snapshot. Restoring it opens new
shells in the saved directories and preserves manual window names. Automatically
named windows follow the running command. New windows open in the session's original
directory.

If a restore is interrupted, select the archive again. Recall discards the
unfinished session and retries from the saved snapshot. It leaves attached
sessions alone. Save any work in a partial session before detaching from it.

Recall allows one restore at a time per local database. You can still attach
to live sessions during a restore. The empty `restore.lock` file beside `recall.db`
stays in place. Linux releases the lock automatically when Recall exits.

## Build and install

Install a current tmux first. Ubuntu 20.04 ships tmux 3.0a, which lacks
`list-panes -f`. Workbench supplies tmux through Nix.

On x86-64 Linux with Nix flakes, a systemd user session and `sudo`, run this
from the repository root outside the development shell.

```sh
nix run .#install
```

This replaces the Recall commands in `~/.local/bin` and starts the daemon and
ticket timer. The installer uses `sudo` to grant `CAP_SYS_PTRACE` to the hotkey
helper. On GNOME, the installer uses `gjs` to enable **Recall Focus**. Sign out and
back in to load the extension. If `gjs` is missing, enable Recall Focus
manually in GNOME Extensions.

Recall Focus targets GNOME Shell 3.36, 42, 46 and 50. Rerun the installer
after a GNOME upgrade. The detached hotkey requires `pidfd_getfd` (Linux 5.6+
upstream). On Ubuntu 20.04 use the 5.15 HWE kernel and an Xorg session.
GNOME 3.36 can return no PID for a focused Wayland terminal. The installer
leaves your kernel alone. You can use `recall select` without GNOME or the hotkey.

Recall runs the first `tmux` on PATH unless a host sets its `tmux` path. The
daemon uses the PATH of your systemd user session, so set it in
`~/.config/environment.d/` if needed. The installer stops if the daemon would run
a different tmux version than your shell for a local host. If no tmux server is
running, the daemon starts an empty one with the daemon's environment. To
control that environment, start tmux through systemd.

If a connection fails after a tmux upgrade, check the running server’s version.
An older server may need its original client until you can safely end its sessions.
Recall restores archived sessions only after it can list the live sessions.

Run `nix run .#uninstall` to remove Recall and keep your configuration and database.

## Hosts

Define hosts in `~/.config/recall/hosts.json`. Keep each `id` stable so Recall
can find saved sessions. Change `alias` to rename a host in the picker.

```json
[
  { "id": "local", "kind": "local" },
  {
    "id": "devbox",
    "alias": "work",
    "kind": "ssh",
    "target": "me@devbox",
    "ssh_opts": ["-p", "22"],
    "server_opts": ["-L", "recall"],
    "tmux": "/home/me/.nix-profile/bin/tmux"
  },
  {
    "id": "ctr-on-devbox",
    "layers": [
      { "kind": "ssh", "target": "me@devbox" },
      { "kind": "docker", "target": "build-ctr" }
    ],
    "server_opts": ["-L", "recall"]
  }
]
```

Use `ssh_opts` for SSH flags and `server_opts` for tmux flags such as a dedicated
socket. List `layers` from local to remote. The last example runs Docker over SSH.
Remote hosts need tmux, but only the local machine runs the Recall daemon.

Set `tmux` to an absolute path when the host's non-interactive shell cannot find
tmux on PATH. Use a path that follows upgrades, such as a profile link, rather
than a versioned store path. Recall cannot reach a server through a client of
another tmux version.

## Azure DevOps

To show ticket titles and states for sessions named after ticket IDs, create
`~/.config/recall/ado.json`. A timer then fetches new and stale tickets every
15 minutes. Run `recall tickets` to fetch them immediately.
The `pat_command` must print your token to stdout. Use an absolute executable
path if the command is outside your systemd user session’s `PATH`.

```json
{
  "org": "fodevops",
  "ticket_ttl_s": 900,
  "pat_command": ["pat-manager", "fetch"]
}
```

## One-key switcher

Bind a terminal shortcut to `recall-hotkey`. It opens the picker from a shell or
detaches a Recall session first, including over SSH. Press `Esc` to return to
that session.

For Alacritty, replace `/home/you` with your home directory.

```toml
[[keyboard.bindings]]
key = "R"
mods = "Control|Shift"
command = { program = "/home/you/.local/bin/recall-hotkey" }
```
