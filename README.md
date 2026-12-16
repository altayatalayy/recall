# recall

A tmux session manager that saves your live sessions to a database and restores
them later, with optional Azure DevOps ticket annotations.

## Features

- Background daemon syncs live tmux sessions (windows, panes, cwd, layout) into
  a SQLite database via tmux control mode.
- Jump to any session with a built-in fuzzy picker; live sessions attach,
  archived ones are rebuilt first.
- One terminal keybinding opens the picker from anywhere — at a shell it
  attaches, and from a recall-managed attach (even over SSH) it detaches and
  reopens the picker with the current session as the `Esc` fallback.
- Annotates sessions named after Azure DevOps ticket IDs with title and state.

## Build with Nix

On x86-64 Linux, run these commands from the repository root.

```sh
nix build
./result/bin/recall --help
nix flake check
```

The package builds and tests all three binaries. It leaves the existing installation,
user services and GNOME extension alone.

## Manual install

The manual installer replaces the active installation. SQLite comes bundled with `zig-sqlite`.
It requires Zig 0.17.1, `tmux`, `gdbus`, `sudo`, `setcap` and a systemd user session.

```sh
bash install.sh
```

This builds `recall`, `recall-daemon`, and `recall-hotkey`, installs them to
`~/.local/bin`, writes the daemon environment file to `~/.config/recall/`, and
enables the systemd `--user` units. Ensure `~/.local/bin` is on your `PATH`.

## Usage

```
recall list [--no-color]      list live and saved sessions
recall select [name]          jump to a session (no name → fuzzy picker)
recall tickets                refresh stale open Azure tickets
recall --help                 show help (recall <command> --help for details)
```

The picker searches host aliases and session names fuzzily (fzf-style). Move with the
arrow keys or `Ctrl-J`/`Ctrl-K` (also `Ctrl-N`/`Ctrl-P`), `Enter` attaches,
`Esc`/`Ctrl-C` cancels.

Logs: `journalctl --user -u recall-daemon -f`

## Hosts

`~/.config/recall/hosts.json` is the complete host set. `id` is the stable,
unique host key used in the database and should not be renamed once sessions
have been synced. `alias` is optional, renameable, and shown in `recall list`
and the picker; when omitted it defaults to `id`. Detach keys are discovered
from each live tmux session at runtime; they are not configured in `hosts.json`.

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

`server_opts` is optional for every host kind and holds flags passed straight to
the remote `tmux` server invocation — most commonly `["-L", "<socket>"]` to pin
recall to a dedicated tmux socket so it never collides with your interactive
sessions. `ssh_opts` is optional and applies only to `ssh` hosts. Use `layers`
for stacked transports, ordered from local to remote; for example `ssh` then
`docker` means Docker over SSH, while `docker` then `ssh` means SSH from inside
the container.

The daemon brings up its hidden `recall-monitor` session on each host itself
(over ssh/docker), starting the tmux server if needed — so a remote host needs no
recall service of its own.

## Azure DevOps

Ticket annotations are enabled by `~/.config/recall/ado.json`:

```json
{
  "org": "fodevops",
  "ticket_ttl_s": 900,
  "pat_command": ["pat-manager", "fetch"]
}
```

`pat_command` is executed directly as argv and must print the personal access
token to stdout. When this file is absent, recall skips Azure ticket annotation.

## One-key switcher

Bind a key to **run** (spawn) the `recall-hotkey` program. It runs detached on
the local host and acts on the terminal you are looking at:

- inside a recall-managed attach (even over SSH) it detaches the session, waits,
  and reopens the picker with the current session as fallback;
- at a local shell it opens the picker directly.

Any terminal emulator that can launch a command on a keypress works; only the
binding syntax is terminal-specific. For Alacritty:

```toml
[[keyboard.bindings]]
key = "R"
mods = "Control|Shift"
command = { program = "/home/you/.local/bin/recall-hotkey" }
```

## Development

Run `nix develop` for Zig 0.17.1, ZLS, SQLite and the test tools. The Docker tests
require a running Docker Engine. Zig fetches the pinned libraries from
`build.zig.zon` on the first build.

```sh
zig build test      # source unit/integration tests
zig build test-e2e  # Docker black-box tests
zig build perf      # local perf counters: time, allocations, SQLite, processes
```

For comparison runs, prefer `zig build perf -Doptimize=ReleaseFast`. Track
allocation count/bytes, SQLite statements, child process count, and wall time;
external SSH/Docker/network behavior belongs in E2E or manual profiling.
