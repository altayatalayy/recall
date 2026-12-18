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

The E2E harness keeps Recall data and logs below `/tmp/recall-e2e` inside the
container:

- `XDG_CONFIG_HOME=/tmp/recall-e2e/config`
- `XDG_DATA_HOME=/tmp/recall-e2e/data`
- `hosts.json` at `$XDG_CONFIG_HOME/recall/hosts.json`
- SQLite DB at `$XDG_DATA_HOME/recall/recall.db`
- daemon log at `/tmp/recall-e2e/daemon.log`
- sshd log at `/tmp/recall-e2e/sshd.log`
- explicit tmux socket paths under `/tmp/recall-e2e/tmux`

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

## Coverage

The container checks that all three executables are present. It exercises CLI
help and errors, daemon restarts and shutdown, configuration reloads, SQLite
persistence, host outages, archived session restoration and terminal switching.
SSH runs locally. A fake Docker command exercises layered transports without
access to the host Docker socket.

The suite does not exercise the Nix installer, systemd, GNOME focus, hotkey
injection or the Azure DevOps service.

For a desktop check, install Recall as described in the main README. Use the
shortcut in a local shell to attach to a session, then use it again to switch.
Press Esc in the picker to verify that the previous session reattaches.
