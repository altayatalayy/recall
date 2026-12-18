# Tests

Recall has two test layers.

Run source tests with tmux on PATH. The Nix development shell includes it.

```sh
zig build test
```

Run the container/process suite when a change touches installed binaries, daemon
lifecycle behavior, tmux control-mode integration, config reloads, XDG paths, SSH,
or terminal attach flows:

```sh
zig build test-e2e
```

`zig build test-e2e` builds the Recall binaries, builds `tests/Dockerfile`, and
runs `tests/run.sh` inside Docker. It requires Docker, tmux-compatible Linux
behavior in the container, `expect`, OpenSSH, and SQLite. The suite must not use
the developer's real home directory, tmux server, SSH config, or Recall DB.

## E2E State

The E2E harness creates all mutable state below `/tmp/recall-e2e` inside the
container:

- `XDG_CONFIG_HOME=/tmp/recall-e2e/config`
- `XDG_DATA_HOME=/tmp/recall-e2e/data`
- `hosts.json` at `$XDG_CONFIG_HOME/recall/hosts.json`
- SQLite DB at `$XDG_DATA_HOME/recall/recall.db`
- daemon log at `/tmp/recall-e2e/daemon.log`
- sshd log at `/tmp/recall-e2e/sshd.log`
- tmux sockets under `/tmp/recall-e2e/tmux`

The script uses bounded retry helpers for daemon and tmux state changes. Avoid
fixed sleeps in new cases unless they are terminal-control timing inside an
`expect` script.

## Debugging

On failure, `tests/run.sh` prints:

- `recall list --no-color` output and errors
- selected DB state from `host_status`, `sessions`, `host_state`, and
  `attach_state`
- the tail of the daemon log
- the tail of the sshd log

For local iteration, edit `tests/run.sh`, then run `zig build test-e2e`. The
Docker image copies the installed binaries from `zig-out/bin`, so run through the
build step instead of invoking the script directly on the host.

## Feature / Risk Matrix

| Feature / risk | Source tests | E2E/container coverage | Notes |
| --- | --- | --- | --- |
| CLI parsing, help, installed artifacts | `src/commands.zig` and command modules | Smokes `recall version`, `recall --help`, `recall list --help`, and installed `recall`, `recall-daemon`, `recall-hotkey` | Keep argument validation in source tests. |
| Isolated XDG config/data paths | Path/config modules | Container sets temporary XDG dirs and verifies daemon/CLI use them | Never rely on the developer's real home, SSH config, tmux server, or DB. |
| Host config parsing and validation | `src/config/hosts.zig` | Uses real `hosts.json`, invalid JSON reload, missing config fallback, and config recreation | Malformed schema detail belongs in source tests. |
| SQLite persistence and cleanup | `src/common/db.zig`, `src/tmux/db.zig`, `src/ado/db.zig` | Checks daemon-created rows, host cleanup, DB readability after daemon stop, and restart persistence | SQL shape belongs in source tests; process wiring belongs here. |
| Initial multi-host sync | tmux client/reconciler/host worker tests | Local hosts, SSH host, and unreachable host are discovered through the real daemon | Proves installed daemon and CLI agree through SQLite. |
| Daemon reconnect after initially unreachable host | Reconciler and host worker tests | Host starts unreachable, later gets a tmux socket, daemon reconnects without restart, sessions persist | Uses a local socket path with a missing parent directory to model outage. |
| Reachable-to-unreachable detection and display | Candidate builder tests | Live host is killed and socket path removed; list shows `[host] <unreachable>` while other hosts remain visible | Ensures offline status affects selector/list output. |
| tmux session rename | Reconciler tests | Creates and renames a real tmux session; old list row disappears and new row appears without daemon restart | Covers control-mode event path. |
| Rename across reconnect | Reconciler tests | Host disconnects, tmux server is recreated with the renamed state before reconnect, old row disappears | Models a changed tmux state while the daemon is disconnected. |
| Daemon restart persistence | DB/reconciler tests | Stops daemon, keeps the same XDG/DB state, restarts daemon, verifies persisted and newly live sessions | Covers process restart, not systemd. |
| tmux server restart | Host worker/control stream tests | Kills and restarts a tmux server, recreates sessions, daemon reconnects and updates output | Exercises control-mode reattach behavior. |
| Invalid config reload | Config watcher/supervisor tests | Invalid JSON is rejected/logged, existing workers keep updating, valid config works afterward | This must stay process-level because it depends on watcher plus workers. |
| Transport change with same host id | Transport equality tests | Same host id changes tmux transport; daemon replaces the worker and new live state appears | Overlapping session names should remain sane, with the replacement transport's live state visible. |
| Daemon SIGTERM shutdown and log flush | Limited source coverage | Sends SIGTERM, verifies daemon exits, DB remains readable, and startup log output reached disk | This is lifecycle coverage, not a systemd unit test. |
| Local attach, fallback attach, managed attach state | Active-state and tmux client tests | `expect` scripts drive real terminal attach/detach and managed switch behavior | Terminal behavior is hard to model in source tests. |
| SSH/Docker transport argv and tty behavior | `src/tmux/transport.zig` | Container starts sshd, verifies SSH listing plus fallback attach, and covers Docker-over-SSH plus SSH-over-Docker with a fake `docker exec` shim | Network is local to the container; the shim avoids host Docker socket access. |
| Archived restore | tmux client/reconciler tests | Checks that an unavailable server blocks restore, then tests restoration through `recall select --fallback` | Proves DB snapshots can recreate tmux state. |
| Hotkey helper artifact | `src/hotkey/*.zig` | Container checks `recall-hotkey` is installed | GNOME focus behavior is out of scope here. |

## Out Of Scope

Do not add these to this suite yet:

- Real Docker daemon behavior. The suite covers Recall's Docker argv/process
  wiring with a fake `docker exec` shim, not container runtime semantics.
- Azure DevOps network and PAT behavior. Use source tests or a future local fake
  server.
- GNOME focus integration.
- systemd user units.
- GNOME extension behavior.
- Distribution packaging and desktop-session tests.
