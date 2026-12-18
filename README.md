# recall

Recall saves tmux sessions in SQLite and restores their windows, panes, working
directories and layouts. Use the fuzzy picker to attach to a live session or
restore an archived one.

## Build and install

Install tmux and check that `command -v tmux` points to the client you use.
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

The installer links `~/.local/lib/recall/tmux` to the executable on your PATH.
The CLI and daemon use that link even when systemd has a different PATH. Upgrades
at the same path work automatically. If the path changes, rerun the installer.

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
    "server_opts": ["-L", "recall"]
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

## Azure DevOps

To show ticket titles and states for sessions named after ticket IDs, create
`~/.config/recall/ado.json`. The timer skips refreshes until this file exists.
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
