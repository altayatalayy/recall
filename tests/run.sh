#!/usr/bin/env bash
set -o pipefail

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
  sqlite3 "$db_path" "SELECT host, session_name FROM sessions;" >&2 || true
  echo "--- db: host_state ---" >&2
  sqlite3 "$db_path" "SELECT host, active_session_name FROM host_state ORDER BY host;" >&2 || true
  echo "--- db: attach_state ---" >&2
  sqlite3 "$db_path" "SELECT host, session_name, attach_pid FROM attach_state;" >&2 || true
}

fail() {
  echo "e2e: $*" >&2
  dump_command "recall list --no-color" recall list --no-color
  dump_db
  [ -f "$log" ] && dump_command "daemon log" tail --lines=120 "$log"
  [ -f "$sshd_log" ] && dump_command "sshd log" tail --lines=80 "$sshd_log"
  exit 1
}

cleanup() {
  if [ -n "$daemon_pid" ]; then
    kill "$daemon_pid" 2>/dev/null || true
  fi
  if [ -n "${sshd_pid:-}" ]; then
    kill "$sshd_pid" 2>/dev/null || true
    wait "$sshd_pid" 2>/dev/null || true
  fi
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

write_hosts() {
  cat >"$cfg_path.tmp" || fail "could not write hosts"
  mv "$cfg_path.tmp" "$cfg_path" || fail "could not update hosts"
}

write_hosts_fixture() {
  write_hosts <"/etc/recall/hosts.$1.json" || fail "missing fixture $1"
}

write_hosts_local_a_flap() {
  write_hosts <<JSON
[
  { "id": "local-a", "kind": "local", "server_opts": ["-L", "recall-e2e-a"] },
  { "id": "flap", "kind": "local", "server_opts": ["-S", "$tmux_dir/flap/socket"] }
]
JSON
}

write_switch_host() {
  write_hosts <<JSON
[{"id": "hostA", "kind": "local", "server_opts": ["-L", "recall-e2e-switch-$1"]}]
JSON
}

write_hosts_layered() {
  write_hosts <<JSON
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
}

list_contains_all() {
  local out expected
  out=$(recall list --no-color) || return 1
  for expected in "$@"; do
    [[ $out == *"$expected"* ]] || return 1
  done
}

list_replaced() {
  local out unexpected
  out=$(recall list --no-color) || return 1
  [[ $out == *"$1"* ]] || return 1
  shift
  for unexpected in "$@"; do
    [[ $out != *"$unexpected"* ]] || return 1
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
  got=$(db_scalar "SELECT count(*) FROM sessions\
    WHERE host = '$host' AND session_name = '$session';")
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
  got=$(db_scalar "
    SELECT (SELECT count(*) FROM sessions WHERE host = '$host')
         + (SELECT count(*) FROM host_status WHERE host = '$host')
         + (SELECT count(*) FROM host_state WHERE host = '$host')
         + (SELECT count(*) FROM runtime_detach_sequence WHERE host_id = '$host')
         + (SELECT count(*) FROM attach_state WHERE host = '$host')
  ") || return 1
  [ "$got" = 0 ]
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
  mkdir --parents /run/sshd /root/.ssh "$(dirname "$ssh_key")" || fail "SSH fixture setup failed"
  chmod 700 /root/.ssh || fail "SSH fixture setup failed"
  ssh-keygen -A >/dev/null || fail "SSH fixture setup failed"
  rm --force "$ssh_key" "$ssh_key.pub" || fail "SSH fixture setup failed"
  ssh-keygen -t ed25519 -N '' -q -f "$ssh_key" >/dev/null || fail "SSH fixture setup failed"
  cp "$ssh_key.pub" /root/.ssh/authorized_keys || fail "SSH fixture setup failed"
  chmod 600 /root/.ssh/authorized_keys || fail "SSH fixture setup failed"

  /usr/sbin/sshd -D -e -p 2222 \
    -o PermitRootLogin=prohibit-password \
    -o PasswordAuthentication=no \
    -o PubkeyAuthentication=yes \
    >"$sshd_log" 2>&1 &
  sshd_pid=$!

  eventually "sshd did not become reachable" ssh_ready
}

start_named_tmux() {
  local server=$1 session
  shift
  for session in "$@"; do
    tmux -L "$server" new-session -d -s "$session" || fail "cannot start $server/$session"
  done
}

start_flap_server() {
  mkdir --parents "$tmux_dir/flap" || fail "cannot create socket directory"
  tmux -S "$tmux_dir/flap/socket" new-session -d -s "$1" || fail "cannot start $1"
}

start_tmux_fixtures() {
  start_named_tmux recall-e2e-a alpha shared
  start_named_tmux recall-e2e-b beta
  start_named_tmux recall-e2e-ssh remote
  start_named_tmux recall-e2e-switch-a same
  start_named_tmux recall-e2e-switch-b same new-transport
  start_named_tmux recall-e2e-docker-ssh docker-over-ssh-live
  start_named_tmux recall-e2e-ssh-docker ssh-over-docker-live
}

start_daemon() {
  : >"$log" || fail "cannot reset daemon log"
  RECALL_DEBUG=1 recall-daemon >>"$log" 2>&1 &
  daemon_pid=$!
  eventually "daemon did not read hosts" log_contains "daemon: applying hosts config"
}

stop_daemon() {
  local pid=$daemon_pid rc=0
  kill -TERM "$pid" || fail "daemon exited before SIGTERM"
  local deadline=$((SECONDS + 10))
  while kill -0 "$pid" 2>/dev/null; do
    [ "$SECONDS" -lt "$deadline" ] || fail "daemon did not exit after SIGTERM"
    sleep 0.2
  done
  wait "$pid" || rc=$?
  daemon_pid=
  [[ $rc == 0 || $rc == 143 ]] || fail "daemon exited with status $rc"
}

test_empty_startup() {
  say "empty server startup"
  write_hosts <<'JSON'
[{"id": "empty", "kind": "local", "server_opts": ["-L", "recall-e2e-empty"]}]
JSON
  start_daemon
  eventually "empty host offline" db_host_online_is empty 1
  local sessions
  sessions=$(tmux -L recall-e2e-empty list-sessions) || fail "no standalone server"
  [[ -z $sessions ]] || fail "daemon created a session"
  stop_daemon
}

test_initial_sync() {
  say "initial sync"
  eventually "daemon did not mirror local-a" \
    list_contains_all "[local-a] alpha" "[local-a] shared"
  eventually "daemon did not mirror local-b" list_contains_all "[local-b] beta"
  eventually "daemon did not mirror ssh-c" list_contains_all "[ssh-c] remote"
  eventually "daemon did not record unreachable host" \
    log_contains "daemon[offline]: host pass failed"
  eventually "unreachable host did not render correctly" \
    list_contains_all "[offline] <unreachable>"
}

test_unreachable_reconnect_and_drop() {
  say "unreachable reconnect"
  stop_daemon
  write_hosts_local_a_flap
  start_daemon

  eventually "daemon did not keep reachable local-a" list_contains_all "[local-a] alpha"
  eventually "flap worker did not record unreachable pass" \
    log_contains "daemon[flap]: host pass failed"
  eventually "flap host did not render as unreachable" list_contains_all "[flap] <unreachable>"
  eventually "flap host was not stored offline" db_host_online_is flap 0

  start_flap_server flap-one
  eventually "daemon did not reconnect to flap host" list_contains_all "[flap] flap-one"
  eventually "flap session was not persisted" db_session_count_is flap flap-one 1
  eventually "flap host was not marked online" db_host_online_is flap 1

  mv "$tmux_dir/flap" "$tmux_dir/offline" || fail "cannot disconnect flap"
  tmux -S "$tmux_dir/offline/socket" kill-server || fail "cannot stop flap"
  eventually "flap host did not return to unreachable state" \
    list_contains_all "[flap] <unreachable>"
  eventually "flap host was not stored offline after disconnect" db_host_online_is flap 0
  eventually "local-a disappeared after disconnect" list_contains_all "[local-a] alpha"

  start_flap_server flap-two
  eventually "lost archive after reconnect" \
    list_contains_all "[flap] flap-one" "[flap] flap-two"
}

test_session_rename() {
  say "session rename"
  start_named_tmux recall-e2e-a rename-before
  eventually "new local-a session did not appear" list_contains_all "[local-a] rename-before"

  tmux -L recall-e2e-a rename-session -t rename-before rename-after || fail "rename failed"
  eventually "renamed local-a session did not replace the old row" \
    list_replaced "[local-a] rename-after" "[local-a] rename-before"
}

test_daemon_restart_persistence() {
  say "daemon restart persistence"
  stop_daemon
  write_hosts_fixture drop-b
  start_daemon

  eventually "daemon did not discover alpha before restart" list_contains_all "[local-a] alpha"
  start_named_tmux recall-e2e-a before-daemon-restart
  eventually "pre-restart session was not persisted" \
    list_contains_all "[local-a] before-daemon-restart"

  stop_daemon
  tmux -L recall-e2e-a kill-session -t '=before-daemon-restart' || fail "cannot archive session"
  start_named_tmux recall-e2e-a after-daemon-restart
  start_daemon

  eventually "persisted session disappeared across daemon restart" \
    list_contains_all "[local-a] before-daemon-restart"
  eventually "live session was not refreshed after daemon restart" \
    list_contains_all "[local-a] after-daemon-restart"
}

test_invalid_reload_keeps_daemon_state() {
  say "invalid config reload"
  stop_daemon
  write_hosts_fixture initial
  start_daemon

  eventually "daemon did not mirror local-b before invalid reload" \
    list_contains_all "[local-b] beta"
  write_hosts <<<'{"id": "broken"'
  eventually "invalid host config was not logged" log_contains "daemon: cannot load $cfg_path"
  eventually "invalid reload dropped local-b state" db_session_count_is local-b beta 1

  start_named_tmux recall-e2e-a invalid-reload-live
  eventually "existing worker stopped updating after invalid reload" \
    db_session_count_is local-a invalid-reload-live 1

  write_hosts_fixture drop-b
  eventually "restored valid config did not reload" \
    list_contains_all "[local-a] invalid-reload-live" "[ssh-c] remote"
  eventually "restored valid config did not remove local-b" \
    list_replaced "[local-a] alpha" "[local-b]"
}

test_transport_change_same_host_id() {
  say "transport change with same host id"
  stop_daemon
  write_switch_host a
  start_daemon

  eventually "hostA did not load first transport" list_contains_all "same"
  write_switch_host b
  eventually "hostA did not load replacement transport" list_contains_all "new-transport"
  eventually "hostA lost overlapping replacement session" list_contains_all "same"
}

test_layered_transports() {
  say "layered ssh/docker transports"
  stop_daemon
  write_hosts_layered
  start_daemon

  eventually "docker-over-ssh session was not visible" \
    list_contains_all "[docker-over-ssh] docker-over-ssh-live"
  eventually "ssh-over-docker session was not visible" \
    list_contains_all "[ssh-over-docker] ssh-over-docker-live"
  eventually "docker-over-ssh session was not persisted" \
    db_session_count_is docker-over-ssh docker-over-ssh-live 1
  eventually "ssh-over-docker session was not persisted" \
    db_session_count_is ssh-over-docker ssh-over-docker-live 1
}

test_host_removal_reload() {
  say "host removal reload"
  stop_daemon
  write_hosts_fixture initial
  start_daemon

  eventually "daemon did not mirror local-b before removal" list_contains_all "[local-b] beta"
  write_hosts_fixture drop-b
  eventually "valid reload did not keep expected hosts" \
    list_contains_all "[local-a] alpha" "[ssh-c] remote"
  eventually "daemon/config reload did not drop local-b from list" \
    list_replaced "[local-a] alpha" "[local-b]"
  eventually "daemon/config reload did not clean local-b rows" db_host_rows_are_gone local-b
  eventually "daemon/config reload did not clean offline rows" db_host_rows_are_gone offline
}

test_missing_config_fallback() {
  say "missing config fallback"
  stop_daemon
  rm "$cfg_path" || fail "could not remove hosts"
  tmux new-session -d -s fallback-live || fail "cannot create fallback"
  start_daemon
  eventually "missing config did not fall back to default local host" \
    list_replaced "fallback-live" "[local-a]" "[ssh-c]" "alpha" "remote"

  # The session exists in SQLite, but this client cannot reach its server.
  say "unavailable server blocks restore"
  TMUX_TMPDIR="$tmux_dir" expect -c '
    set timeout 5
    spawn recall select fallback-live
    expect {
      "restoring archived" { exit 1 }
      "NoTmuxServer" {}
      timeout { exit 1 }
      eof { exit 1 }
    }
    if {[lindex [wait] 3] == 0} { exit 1 }
  ' || fail "session lookup did not stop at the missing server"

  write_hosts_fixture drop-b
  eventually "recreated config did not restore configured hosts" \
    list_contains_all "[local-a] alpha" "[ssh-c] remote"
  eventually "recreated config still listed the default host" \
    list_replaced "[local-a] alpha" "fallback-live"
  eventually "recreated config did not clean default host rows" db_host_rows_are_gone local
}

test_archived_restore() {
  say "archived restore"
  write_hosts_fixture drop-b
  eventually "local-a was not available before archive restore" \
    list_contains_all "[local-a] alpha"
  # Bare tmux targets also match a unique prefix.
  start_named_tmux recall-e2e-a recall-long
  start_named_tmux recall-e2e-a recall
  eventually "archived source session was not persisted" db_session_count_is local-a recall 1
  tmux -L recall-e2e-a kill-session -t '=recall' || fail 'could not archive recall'
  if tmux -L recall-e2e-a has-session -t '=recall' 2>/dev/null; then
    fail "archived session is still live"
  fi

  # Simulate an interrupted restore. Re-selecting must replace only this session.
  local partial
  partial=$(tmux -L recall-e2e-a new-session -d -s recall -e RECALL_RESTORING=1 \
    -P -F '#{session_id}') || fail "cannot create partial session"

  # A restored session must be switchable before the next snapshot.
  sqlite3 -cmd '.timeout 1000' "$db_path" \
    "DELETE FROM runtime_detach_sequence WHERE host_id='local-a' AND session_id='recall';" \
    || fail "cannot clear old detach binding"
  expect -f /etc/recall/attach.expect local-a recall-e2e-a recall || fail "restore failed"
  local restored
  restored=$(tmux -L recall-e2e-a display-message -p -t '=recall:' '#{session_id}') \
    || fail "missing restored session"
  [[ -n $restored && $restored != "$partial" ]] || fail "attached to the partial session"
  tmux -L recall-e2e-a has-session -t '=recall-long' || fail "lost similarly named session"
}

test_attach_flows() {
  say "attach flows"
  expect -f /etc/recall/attach.expect ssh-c recall-e2e-ssh remote || fail "SSH attach failed"
  expect -f /etc/recall/attach.expect local-a recall-e2e-a alpha gamma || fail "switch failed"
  expect -f /etc/recall/attach.expect local-a recall-e2e-a gamma || fail "reattach failed"
}

test_daemon_shutdown() {
  say "daemon shutdown"
  stop_daemon
  write_hosts_fixture drop-b
  start_daemon

  eventually "local host offline" db_host_online_is local-a 1
  eventually "SSH host offline" db_host_online_is ssh-c 1
  stop_daemon
  list_contains_all "[local-a] alpha" "[ssh-c] remote" || fail "lost state after shutdown"
  tmux -L recall-e2e-a has-session -t '=alpha' || fail "lost local session"
  tmux -L recall-e2e-ssh has-session -t '=remote' || fail "lost SSH session"
}

test_cli() {
  say "CLI startup and error reporting"
  write_hosts <<< '{'
  recall version || fail "version requires valid configuration"
  recall --help >/dev/null || fail "help requires valid configuration"
  recall list --help >/dev/null || fail "list help requires valid configuration"
  if recall invalid > /dev/null 2>"$base/invalid.log"; then
    fail "invalid command succeeded"
  fi
  grep --quiet "invalid command line" "$base/invalid.log" || fail "missing argument diagnostic"
  [[ ! -e $db_path ]] || fail "CLI metadata commands opened the database"
  if recall version >/dev/full 2>"$base/output.log"; then
    fail "version ignored an output failure"
  fi
  if recall list >/dev/null 2>"$base/config.log"; then
    fail "list accepted malformed configuration"
  fi
  grep --fixed-strings --quiet "$cfg_path" "$base/config.log" || fail "missing config path"
}

for tool in recall recall-daemon recall-hotkey tmux expect ssh ssh-keygen sqlite3; do
  command -v "$tool" >/dev/null || fail "missing $tool"
done
mkdir --parents "$cfg_dir" "$XDG_DATA_HOME" "$tmux_dir" || fail "cannot create test directories"
test_cli
test_empty_startup
start_ssh
start_tmux_fixtures
write_hosts_fixture initial
start_daemon

test_initial_sync
test_unreachable_reconnect_and_drop
test_session_rename
test_daemon_restart_persistence
test_invalid_reload_keeps_daemon_state
test_transport_change_same_host_id
test_layered_transports
test_host_removal_reload
test_missing_config_fallback
test_archived_restore
test_attach_flows
test_daemon_shutdown

echo "e2e ok"
