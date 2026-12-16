#!/usr/bin/env bash
set -euo pipefail

base=/tmp/recall-e2e
tmux_dir=$base/tmux

export HOME=/root
export LANG=C.UTF-8
export LC_ALL=C.UTF-8
export TERM=xterm-256color
export NO_COLOR=1
export XDG_CONFIG_HOME=$base/config
export XDG_DATA_HOME=$base/data

cfg_dir=$XDG_CONFIG_HOME/recall
cfg_path=$cfg_dir/hosts.json
db_path=$XDG_DATA_HOME/recall/recall.db
log=$base/daemon.log
sshd_log=$base/sshd.log
ssh_key=$base/ssh/id_ed25519
daemon_pid=
sshd_pid=

say() {
  printf 'e2e: %s\n' "$*" >&2
}

dump_command() {
  local label=$1
  shift
  echo "--- $label ---" >&2
  "$@" >&2 || true
}

dump_db() {
  [ -f "$db_path" ] || {
    echo "--- db: missing $db_path ---" >&2
    return
  }

  echo "--- db: host_status ---" >&2
  sqlite3 "$db_path" "SELECT host, online, updated_at FROM host_status ORDER BY host;" >&2 || true
  echo "--- db: sessions ---" >&2
  sqlite3 "$db_path" "SELECT host, session_name FROM sessions ORDER BY host, session_name;" >&2 || true
  echo "--- db: host_state ---" >&2
  sqlite3 "$db_path" "SELECT host, active_session_name FROM host_state ORDER BY host;" >&2 || true
  echo "--- db: attach_state ---" >&2
  sqlite3 "$db_path" "SELECT host, session_name, attach_pid FROM attach_state ORDER BY host, session_name;" >&2 || true
}

fail() {
  echo "e2e: $*" >&2
  dump_command "recall list --no-color" recall list --no-color
  dump_db
  [ -f "$log" ] && dump_command "daemon log" tail -n 120 "$log"
  [ -f "$sshd_log" ] && dump_command "sshd log" tail -n 80 "$sshd_log"
  exit 1
}

cleanup() {
  stop_daemon_if_running
  if [ -n "${sshd_pid:-}" ]; then
    kill "$sshd_pid" 2>/dev/null || true
    wait "$sshd_pid" 2>/dev/null || true
  fi
  kill_named_tmux recall-e2e-a
  kill_named_tmux recall-e2e-b
  kill_named_tmux recall-e2e-ssh
  kill_named_tmux recall-e2e-switch-a
  kill_named_tmux recall-e2e-switch-b
  kill_named_tmux recall-e2e-docker-ssh
  kill_named_tmux recall-e2e-ssh-docker
  kill_socket_tmux flap keep-dir
  kill_socket_tmux reconnect keep-dir
  kill_socket_tmux restart keep-dir
  tmux kill-server 2>/dev/null || true
}
trap cleanup EXIT

eventually() {
  local message=$1
  shift
  local deadline=$((SECONDS + 35))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if "$@"; then
      return 0
    fi
    sleep 0.5
  done
  fail "$message"
}

write_hosts_fixture() {
  local fixture=$1
  local tmp=$cfg_path.tmp
  cp "/etc/recall/hosts.$fixture.json" "$tmp"
  mv "$tmp" "$cfg_path"
}

write_invalid_hosts() {
  local tmp=$cfg_path.tmp
  printf '{ "id": "broken"\n' >"$tmp"
  mv "$tmp" "$cfg_path"
}

write_hosts_local_a_flap() {
  local tmp=$cfg_path.tmp
  cat >"$tmp" <<JSON
[
  { "id": "local-a", "kind": "local", "server_opts": ["-L", "recall-e2e-a"] },
  { "id": "flap", "kind": "local", "server_opts": ["-S", "$tmux_dir/flap/socket"] }
]
JSON
  mv "$tmp" "$cfg_path"
}

write_hosts_reconnect() {
  local tmp=$cfg_path.tmp
  cat >"$tmp" <<JSON
[
  { "id": "reconnect", "kind": "local", "server_opts": ["-S", "$tmux_dir/reconnect/socket"] }
]
JSON
  mv "$tmp" "$cfg_path"
}

write_hosts_restart() {
  local tmp=$cfg_path.tmp
  cat >"$tmp" <<JSON
[
  { "id": "restart", "kind": "local", "server_opts": ["-S", "$tmux_dir/restart/socket"] }
]
JSON
  mv "$tmp" "$cfg_path"
}

write_hosts_switch_a() {
  local tmp=$cfg_path.tmp
  cat >"$tmp" <<JSON
[
  { "id": "hostA", "kind": "local", "server_opts": ["-L", "recall-e2e-switch-a"] }
]
JSON
  mv "$tmp" "$cfg_path"
}

write_hosts_switch_b() {
  local tmp=$cfg_path.tmp
  cat >"$tmp" <<JSON
[
  { "id": "hostA", "kind": "local", "server_opts": ["-L", "recall-e2e-switch-b"] }
]
JSON
  mv "$tmp" "$cfg_path"
}

write_hosts_layered() {
  local tmp=$cfg_path.tmp
  cat >"$tmp" <<JSON
[
  {
    "id": "docker-over-ssh",
    "layers": [
      {
        "kind": "ssh",
        "target": "root@127.0.0.1",
        "ssh_opts": [
          "-p", "2222",
          "-i", "$ssh_key",
          "-o", "BatchMode=yes",
          "-o", "StrictHostKeyChecking=no",
          "-o", "UserKnownHostsFile=/dev/null"
        ]
      },
      { "kind": "docker", "target": "fake-ctr" }
    ],
    "server_opts": ["-L", "recall-e2e-docker-ssh"]
  },
  {
    "id": "ssh-over-docker",
    "layers": [
      { "kind": "docker", "target": "fake-ctr" },
      {
        "kind": "ssh",
        "target": "root@127.0.0.1",
        "ssh_opts": [
          "-p", "2222",
          "-i", "$ssh_key",
          "-o", "BatchMode=yes",
          "-o", "StrictHostKeyChecking=no",
          "-o", "UserKnownHostsFile=/dev/null"
        ]
      }
    ],
    "server_opts": ["-L", "recall-e2e-ssh-docker"]
  }
]
JSON
  mv "$tmp" "$cfg_path"
}

delete_hosts() {
  rm -f "$cfg_path"
}

list_output() {
  recall list --no-color 2>/dev/null || true
}

list_contains_all() {
  local out expected
  out=$(list_output)
  for expected in "$@"; do
    grep -Fq -- "$expected" <<<"$out" || return 1
  done
}

list_omits_all() {
  local out unexpected
  out=$(list_output)
  for unexpected in "$@"; do
    if grep -Fq -- "$unexpected" <<<"$out"; then
      return 1
    fi
  done
}

list_contains_and_omits() {
  local out expected
  local contains_until=$1
  shift
  out=$(list_output)
  for expected in "${@:1:$contains_until}"; do
    grep -Fq -- "$expected" <<<"$out" || return 1
  done
  shift "$contains_until"
  list_omits_text "$out" "$@"
}

list_omits_text() {
  local out=$1
  shift
  local unexpected
  for unexpected in "$@"; do
    if grep -Fq -- "$unexpected" <<<"$out"; then
      return 1
    fi
  done
}

log_contains() {
  [ -f "$log" ] && grep -Fq -- "$1" "$log"
}

db_scalar() {
  sqlite3 "$db_path" "$1" 2>/dev/null
}

db_session_count_is() {
  local host=$1
  local session=$2
  local want=$3
  local got
  got=$(db_scalar "SELECT count(*) FROM sessions WHERE host = '$host' AND session_name = '$session';")
  [ "$got" = "$want" ]
}

db_host_online_is() {
  local host=$1
  local want=$2
  local got
  got=$(db_scalar "SELECT online FROM host_status WHERE host = '$host';")
  [ "$got" = "$want" ]
}

db_host_rows_are_gone() {
  local host=$1
  local got
  got=$(db_scalar "SELECT (SELECT count(*) FROM sessions WHERE host = '$host') + (SELECT count(*) FROM host_status WHERE host = '$host') + (SELECT count(*) FROM host_state WHERE host = '$host') + (SELECT count(*) FROM runtime_detach_sequence WHERE host_id = '$host') + (SELECT count(*) FROM attach_state WHERE host = '$host');")
  [ "$got" = "0" ]
}

db_readable() {
  sqlite3 "$db_path" "PRAGMA quick_check;" 2>/dev/null | grep -Fxq ok
}

tmux_monitor_clients_are_gone() {
  local server=$1
  local out
  out=$(tmux -L "$server" list-clients -F "#{client_session}" 2>/dev/null || true)
  ! grep -Fxq "recall-monitor" <<<"$out"
}

ssh_cmd() {
  ssh -p 2222 \
    -i "$ssh_key" \
    -o BatchMode=yes \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR \
    root@127.0.0.1 "$@"
}

ssh_ready() {
  ssh_cmd true >/dev/null 2>&1
}

start_ssh() {
  mkdir -p /run/sshd /root/.ssh "$(dirname "$ssh_key")"
  chmod 700 /root/.ssh
  ssh-keygen -A >/dev/null
  rm -f "$ssh_key" "$ssh_key.pub"
  ssh-keygen -t ed25519 -N '' -q -f "$ssh_key" >/dev/null
  cp "$ssh_key.pub" /root/.ssh/authorized_keys
  chmod 600 /root/.ssh/authorized_keys

  /usr/sbin/sshd -D -e -p 2222 \
    -o PermitRootLogin=prohibit-password \
    -o PasswordAuthentication=no \
    -o PubkeyAuthentication=yes \
    >"$sshd_log" 2>&1 &
  sshd_pid=$!

  eventually "sshd did not become reachable" ssh_ready
}

smoke_cli() {
  command -v recall >/dev/null || fail "recall was not installed"
  command -v recall-daemon >/dev/null || fail "recall-daemon was not installed"
  command -v recall-hotkey >/dev/null || fail "recall-hotkey was not installed"
  recall version | grep -Fxq "recall 0.1.0" || fail "version output changed"
  recall --help | grep -Fq "recall — tmux session manager" || fail "top-level help output changed"
  recall list --help | grep -Fq "usage: recall list" || fail "command help output changed"
}

start_named_tmux() {
  local server=$1
  shift
  local first=1
  local session
  for session in "$@"; do
    if [ "$first" = 1 ]; then
      tmux -L "$server" new-session -d -s "$session"
      first=0
    else
      tmux -L "$server" new-session -d -s "$session"
    fi
  done
}

kill_named_tmux() {
  tmux -L "$1" kill-server 2>/dev/null || true
}

socket_path() {
  printf '%s/%s/socket' "$tmux_dir" "$1"
}

socket_parent() {
  printf '%s/%s' "$tmux_dir" "$1"
}

start_socket_tmux() {
  local host=$1
  shift
  local socket parent first session
  socket=$(socket_path "$host")
  parent=$(socket_parent "$host")
  mkdir -p "$parent"
  first=1
  for session in "$@"; do
    if [ "$first" = 1 ]; then
      tmux -S "$socket" new-session -d -s "$session"
      first=0
    else
      tmux -S "$socket" new-session -d -s "$session"
    fi
  done
}

kill_socket_tmux() {
  local host=$1
  local mode=${2:-remove-dir}
  local socket parent
  socket=$(socket_path "$host")
  parent=$(socket_parent "$host")
  tmux -S "$socket" kill-server 2>/dev/null || true
  if [ "$mode" = "remove-dir" ]; then
    rm -rf "$parent"
  fi
}

start_tmux_fixtures() {
  start_named_tmux recall-e2e-a alpha shared
  start_named_tmux recall-e2e-b beta
  start_named_tmux recall-e2e-ssh remote
  start_named_tmux recall-e2e-switch-a same
  start_named_tmux recall-e2e-switch-b same new-transport
  start_named_tmux recall-e2e-docker-ssh docker-over-ssh-live
  start_named_tmux recall-e2e-ssh-docker ssh-over-docker-live
  tmux new-session -d -s default
}

start_daemon() {
  : >"$log"
  RECALL_DEBUG=1 recall-daemon >"$log" 2>&1 &
  daemon_pid=$!
  sleep 0.1
  kill -0 "$daemon_pid" 2>/dev/null || fail "recall-daemon exited immediately"
}

stop_daemon_if_running() {
  if [ -z "${daemon_pid:-}" ]; then
    return 0
  fi
  local pid=$daemon_pid
  daemon_pid=
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

stop_daemon_for_test() {
  [ -n "${daemon_pid:-}" ] || fail "daemon is not running"
  local pid=$daemon_pid
  daemon_pid=
  kill -TERM "$pid" 2>/dev/null || true
  local deadline=$((SECONDS + 10))
  while kill -0 "$pid" 2>/dev/null; do
    [ "$SECONDS" -lt "$deadline" ] || fail "daemon did not exit after SIGTERM"
    sleep 0.2
  done
  local rc=0
  if ! wait "$pid"; then
    rc=$?
  fi
  case "$rc" in
    0) ;;
    *) fail "daemon SIGTERM exit status was $rc" ;;
  esac
}

test_initial_sync() {
  say "initial sync"
  eventually "daemon did not mirror local-a" list_contains_all "[local-a] alpha" "[local-a] shared"
  eventually "daemon did not mirror local-b" list_contains_all "[local-b] beta"
  eventually "daemon did not mirror ssh-c" list_contains_all "[ssh-c] remote"
  eventually "daemon did not record unreachable host" log_contains "daemon[offline]: host pass failed"
  eventually "unreachable host did not render correctly" list_contains_all "[offline] <unreachable>"
}

test_unreachable_reconnect_and_drop() {
  say "unreachable reconnect"
  stop_daemon_if_running
  write_hosts_local_a_flap
  start_daemon

  eventually "daemon did not keep reachable local-a" list_contains_all "[local-a] alpha"
  eventually "flap worker did not record unreachable pass" log_contains "daemon[flap]: host pass failed"
  eventually "flap host did not render as unreachable" list_contains_all "[flap] <unreachable>"
  eventually "flap host was not stored offline" db_host_online_is flap 0

  start_socket_tmux flap flap-one
  eventually "daemon did not reconnect to flap host" list_contains_all "[flap] flap-one"
  eventually "flap session was not persisted" db_session_count_is flap flap-one 1
  eventually "flap host was not marked online" db_host_online_is flap 1

  kill_socket_tmux flap remove-dir
  eventually "flap host did not return to unreachable state" list_contains_all "[flap] <unreachable>"
  eventually "flap host was not stored offline after disconnect" db_host_online_is flap 0
  eventually "reachable local-a disappeared after flap disconnect" list_contains_all "[local-a] alpha"
}

test_session_rename() {
  say "session rename"
  tmux -L recall-e2e-a new-session -d -s rename-before
  eventually "new local-a session did not appear" list_contains_all "[local-a] rename-before"

  tmux -L recall-e2e-a rename-session -t rename-before rename-after
  eventually "renamed local-a session did not replace the old row" list_contains_and_omits 1 "[local-a] rename-after" "[local-a] rename-before"
}

test_rename_across_reconnect() {
  say "rename across reconnect"
  stop_daemon_if_running
  kill_socket_tmux reconnect remove-dir
  write_hosts_reconnect
  start_socket_tmux reconnect before-reconnect
  start_daemon

  eventually "reconnect fixture was not persisted before disconnect" list_contains_all "before-reconnect"
  kill_socket_tmux reconnect remove-dir
  eventually "reconnect host did not go offline" list_contains_all "<unreachable>"

  start_socket_tmux reconnect after-reconnect
  eventually "renamed reconnect session did not replace old row" list_contains_and_omits 1 "after-reconnect" "before-reconnect"
}

test_daemon_restart_persistence() {
  say "daemon restart persistence"
  stop_daemon_if_running
  write_hosts_fixture drop-b
  start_daemon

  eventually "daemon did not discover alpha before restart" list_contains_all "[local-a] alpha"
  tmux -L recall-e2e-a new-session -d -s before-daemon-restart
  eventually "pre-restart session was not persisted" list_contains_all "[local-a] before-daemon-restart"

  stop_daemon_for_test
  db_readable || fail "db was not readable after daemon stop"
  tmux -L recall-e2e-a new-session -d -s after-daemon-restart
  start_daemon

  eventually "persisted session disappeared across daemon restart" list_contains_all "[local-a] before-daemon-restart"
  eventually "live session was not refreshed after daemon restart" list_contains_all "[local-a] after-daemon-restart"
}

test_tmux_server_restart() {
  say "tmux server restart"
  stop_daemon_if_running
  kill_socket_tmux restart keep-dir
  write_hosts_restart
  start_socket_tmux restart restart-before
  start_daemon

  eventually "restart fixture was not persisted before tmux restart" list_contains_all "restart-before"
  kill_socket_tmux restart keep-dir
  start_socket_tmux restart restart-after
  eventually "daemon did not reconnect after tmux server restart" list_contains_and_omits 1 "restart-after" "restart-before"
}

test_invalid_reload_keeps_daemon_state() {
  say "invalid config reload"
  stop_daemon_if_running
  write_hosts_fixture initial
  start_daemon

  eventually "daemon did not mirror local-b before invalid reload" list_contains_all "[local-b] beta"
  write_invalid_hosts
  eventually "invalid host config was not logged" log_contains "daemon: reload hosts failed"
  eventually "invalid reload dropped local-b state" db_session_count_is local-b beta 1

  tmux -L recall-e2e-a new-session -d -s invalid-reload-live
  eventually "existing worker stopped updating after invalid reload" db_session_count_is local-a invalid-reload-live 1

  write_hosts_fixture drop-b
  eventually "restored valid config did not reload" list_contains_all "[local-a] invalid-reload-live" "[ssh-c] remote"
  eventually "restored valid config did not remove local-b" list_omits_all "[local-b] beta"
}

test_transport_change_same_host_id() {
  say "transport change with same host id"
  stop_daemon_if_running
  write_hosts_switch_a
  start_daemon

  eventually "hostA did not load first transport" list_contains_all "same"
  write_hosts_switch_b
  eventually "hostA did not load replacement transport" list_contains_all "new-transport"
  eventually "hostA lost overlapping replacement session" list_contains_all "same"
}

test_layered_transports() {
  say "layered ssh/docker transports"
  stop_daemon_if_running
  write_hosts_layered
  start_daemon

  eventually "docker-over-ssh session was not visible" list_contains_all "[docker-over-ssh] docker-over-ssh-live"
  eventually "ssh-over-docker session was not visible" list_contains_all "[ssh-over-docker] ssh-over-docker-live"
  eventually "docker-over-ssh session was not persisted" db_session_count_is docker-over-ssh docker-over-ssh-live 1
  eventually "ssh-over-docker session was not persisted" db_session_count_is ssh-over-docker ssh-over-docker-live 1
}

test_host_removal_reload() {
  say "host removal reload"
  stop_daemon_if_running
  write_hosts_fixture initial
  start_daemon

  eventually "daemon did not mirror local-b before removal" list_contains_all "[local-b] beta"
  write_hosts_fixture drop-b
  eventually "valid reload did not keep expected hosts" list_contains_all "[local-a] alpha" "[ssh-c] remote"
  eventually "daemon/config reload did not drop local-b from list" list_omits_all "[local-b] beta"
  eventually "daemon/config reload did not clean local-b rows" db_host_rows_are_gone local-b
  eventually "daemon/config reload did not clean offline rows" db_host_rows_are_gone offline
}

test_missing_config_fallback() {
  say "missing config fallback"
  stop_daemon_if_running
  delete_hosts
  tmux new-session -d -s fallback-live 2>/dev/null || true
  start_daemon
  eventually "missing config did not fall back to default local host" list_contains_and_omits 1 "fallback-live" "[local-a]" "[ssh-c]" "alpha" "remote"

  write_hosts_fixture drop-b
  eventually "recreated config did not restore configured hosts" list_contains_all "[local-a] alpha" "[ssh-c] remote"
  eventually "recreated config still listed the default host" list_omits_all "default"
  eventually "recreated config did not clean default host rows" db_host_rows_are_gone local
}

test_archived_restore() {
  say "archived restore"
  write_hosts_fixture drop-b
  eventually "local-a was not available before archive restore" list_contains_all "[local-a] alpha"
  # `recall` is intentionally a prefix of the hidden `recall-monitor` session.
  # Bare tmux targets prefix-match, so this locks down exact user-session targeting.
  tmux -L recall-e2e-a new-session -d -s recall
  eventually "archived source session was not persisted" list_contains_all "[local-a] recall"
  tmux -L recall-e2e-a kill-session -t '=recall'
  tmux -L recall-e2e-a has-session -t '=recall' 2>/dev/null && fail "archived fixture session was not killed"

  expect -f /etc/recall/restore_archived.expect || fail "archived fallback restore failed"
  tmux -L recall-e2e-a has-session -t '=recall' || fail "archived session was not restored"
}

test_attach_flows() {
  say "attach flows"
  write_hosts_fixture drop-b
  eventually "attach prerequisites were not visible" list_contains_all "[local-a] alpha" "[ssh-c] remote"

  expect -f /etc/recall/fallback_attach.expect || fail "fallback attach failed"
  tmux -L recall-e2e-a has-session -t alpha || fail "alpha session disappeared"

  expect -f /etc/recall/remote_attach.expect || fail "ssh fallback attach failed"
  tmux -L recall-e2e-ssh has-session -t remote || fail "remote session disappeared"

  expect -f /etc/recall/managed_switch.expect || fail "managed switch fallback failed"
  tmux -L recall-e2e-a has-session -t gamma || fail "gamma session disappeared"
}

test_daemon_shutdown() {
  say "daemon shutdown"
  stop_daemon_if_running
  write_hosts_fixture drop-b
  start_daemon

  eventually "daemon did not start workers before shutdown" list_contains_all "[local-a] alpha" "[ssh-c] remote"
  stop_daemon_for_test
  db_readable || fail "db was not readable after SIGTERM"
  eventually "daemon left local monitor clients attached" tmux_monitor_clients_are_gone recall-e2e-a
  eventually "daemon left ssh monitor clients attached" tmux_monitor_clients_are_gone recall-e2e-ssh
  log_contains "daemon: applying hosts config" || fail "daemon log did not flush startup output"
}

mkdir -p "$cfg_dir" "$XDG_DATA_HOME" "$tmux_dir"
smoke_cli
start_ssh
start_tmux_fixtures
write_hosts_fixture initial
start_daemon

test_initial_sync
test_unreachable_reconnect_and_drop
test_session_rename
test_rename_across_reconnect
test_daemon_restart_persistence
test_tmux_server_restart
test_invalid_reload_keeps_daemon_state
test_transport_change_same_host_id
test_layered_transports
test_host_removal_reload
test_missing_config_fallback
test_archived_restore
test_attach_flows
test_daemon_shutdown

echo "e2e ok"
