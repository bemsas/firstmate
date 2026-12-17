#!/usr/bin/env bash
# Behavior tests for supervision gaps that no wake would otherwise report.
#
# Away mode (state/.afk) hands the watcher to the away daemon, so the Claude
# Stop auto-arm (bin/fm-claude-stop-autoarm.sh, header "AFK") never arms for
# an event there. A daemon that stops while state/.afk is still recorded leaves
# the home with no watcher and an idle primary: these cases pin that the
# newest Stop-owned follower reports it once, and stays silent otherwise.
#
# The hook runs hermetically as a child of a fake harness (a bash symlink named
# "claude") whose pid is the fixture home's session lock; a `sleep` stands in
# for the daemon in state/.supervise-daemon.lock. The arm wrapper is a fixture
# that only records an invocation, so no real watcher or fleet state is used.
# shellcheck disable=SC2016 # single quotes are deliberate: $FM_HOME expands inside the fake harness child
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-supervision-gap)
fm_git_identity fmtest fmtest@example.invalid

FAKEBIN=$(fm_fakebin "$TMP_ROOT/fakebin")
ln -s /bin/bash "$FAKEBIN/claude"
FAKE_CLAUDE="$FAKEBIN/claude"

DAEMON_PIDS=()
cleanup_daemons() {
  local pid
  for pid in ${DAEMON_PIDS[@]+"${DAEMON_PIDS[@]}"}; do
    kill "$pid" 2>/dev/null || true
  done
  fm_test_cleanup
}
trap cleanup_daemons EXIT

# A primary checkout in away mode with one task in flight.
make_away_home() {
  local dir=$1
  mkdir -p "$dir/state" "$dir/config"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  : > "$dir/config/supervision-host-off"
  cp -R "$ROOT/bin" "$dir/bin"
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
echo "$$" >> "$FM_HOME/state/arm-ran"
exit 1
SH
  chmod +x "$dir/bin/fm-watch-arm.sh"
  : > "$dir/state/task.meta"
  printf 'away\n' > "$dir/state/.afk"
  printf '%s\n' "$dir"
}

# Record a live stand-in daemon in the home's singleton daemon lock.
start_daemon() {  # <dir>
  local dir=$1 pid identity lockdir="$1/state/.supervise-daemon.lock"
  sleep 600 &
  pid=$!
  DAEMON_PIDS+=("$pid")
  identity=$(FM_STATE_OVERRIDE="$dir/state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$dir/bin/fm-wake-lib.sh" "$pid")
  rm -rf "$lockdir"
  mkdir -p "$lockdir"
  printf '%s\n' "$pid" > "$lockdir/pid"
  printf '%s\n' "$identity" > "$lockdir/pid-identity"
  DAEMON_PID=$pid
}

# Run one Stop of the hook in the background under the fake harness, which
# holds the session lock for as long as the hook runs.
HOOK_PID=
run_stop_bg() {  # <dir> <out>
  local dir=$1 out=$2
  printf '%s\n' '{"session_id":"sess-gap","stop_hook_active":false}' \
    | FM_HOME="$dir" FM_CLAUDE_AFK_FOLLOW_POLL=1 FM_CLAUDE_AFK_FOLLOW_GRACE=2 \
      "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' > "$out" 2>&1 &
  HOOK_PID=$!
}

# Wait for a background hook to exit; HOOK_STATUS is its status, or "running"
# on timeout. Not a $(...) call: only this shell can wait on its children.
HOOK_STATUS=
hook_status() {  # <pid> <seconds>
  local pid=$1 limit=$2 start=$SECONDS
  HOOK_STATUS=running
  while kill -0 "$pid" 2>/dev/null; do
    [ $((SECONDS - start)) -lt "$limit" ] || return 0
    sleep 0.2
  done
  HOOK_STATUS=0
  wait "$pid" || HOOK_STATUS=$?
}

# The Dec 2026 outage: away mode stayed recorded for days after its daemon
# stopped, with nothing reporting that supervision was off.
test_daemon_death_under_away_record_wakes_the_primary_once() {
  local dir older newer older_pid newer_pid status
  dir=$(make_away_home "$TMP_ROOT/death")
  older="$dir/older.out"
  newer="$dir/newer.out"
  start_daemon "$dir"
  run_stop_bg "$dir" "$older"
  older_pid=$HOOK_PID
  sleep 1.5
  hook_status "$older_pid" 0; [ "$HOOK_STATUS" = running ] || fail "a Stop under a live away daemon did not follow it: $(cat "$older")"
  run_stop_bg "$dir" "$newer"
  newer_pid=$HOOK_PID
  sleep 1.5
  hook_status "$older_pid" 5; [ "$HOOK_STATUS" = 0 ] || fail "the superseded follower did not stand down"
  [ ! -s "$older" ] || fail "the superseded follower printed: $(cat "$older")"
  kill "$DAEMON_PID"
  hook_status "$newer_pid" 20; status=$HOOK_STATUS
  [ "$status" = 2 ] || fail "the follower did not wake the primary after the daemon stopped (status $status): $(cat "$newer")"
  assert_contains "$(cat "$newer")" "away-mode supervision is OFF" "the wake did not say supervision is off"
  assert_contains "$(cat "$newer")" "load /afk and ensure the daemon is running" "the wake did not carry the away repair line"
  [ ! -e "$dir/state/arm-ran" ] || fail "the hook armed a watcher under the away record"
  [ ! -e "$dir/state/.claude-afk-follow" ] || fail "the reporting follower left its follow record"
  pass "supervision-gap: a daemon that stops under the away record wakes the primary once"
}

test_return_from_away_ends_the_follow_quietly() {
  local dir out pid status
  dir=$(make_away_home "$TMP_ROOT/return")
  out="$dir/hook.out"
  start_daemon "$dir"
  run_stop_bg "$dir" "$out"
  pid=$HOOK_PID
  sleep 1.5
  rm -f "$dir/state/.afk"
  hook_status "$pid" 10; status=$HOOK_STATUS
  [ "$status" = 0 ] || fail "the follow did not end quietly on return (status $status): $(cat "$out")"
  [ ! -s "$out" ] || fail "the follow printed on return: $(cat "$out")"
  kill "$DAEMON_PID" 2>/dev/null || true
  pass "supervision-gap: leaving away mode ends the daemon follow quietly"
}

test_daemon_restart_within_grace_is_quiet() {
  local dir out pid status
  dir=$(make_away_home "$TMP_ROOT/restart")
  out="$dir/hook.out"
  start_daemon "$dir"
  run_stop_bg "$dir" "$out"
  pid=$HOOK_PID
  sleep 1.5
  kill "$DAEMON_PID"
  start_daemon "$dir"
  sleep 4
  hook_status "$pid" 0; [ "$HOOK_STATUS" = running ] || fail "a daemon restart inside the grace ended the follow: $(cat "$out")"
  rm -f "$dir/state/.afk"
  hook_status "$pid" 10; status=$HOOK_STATUS
  [ "$status" = 0 ] || fail "the follow did not end quietly after the restart (status $status): $(cat "$out")"
  [ ! -s "$out" ] || fail "a daemon restart inside the grace was reported: $(cat "$out")"
  kill "$DAEMON_PID" 2>/dev/null || true
  pass "supervision-gap: a daemon restart inside the grace is not reported"
}

# A daemon already gone at the Stop is the turn-end guard's to block; the hook
# neither arms nor follows.
test_no_daemon_at_stop_stays_inert() {
  local dir out pid status
  dir=$(make_away_home "$TMP_ROOT/no-daemon")
  out="$dir/hook.out"
  run_stop_bg "$dir" "$out"
  pid=$HOOK_PID
  hook_status "$pid" 10; status=$HOOK_STATUS
  [ "$status" = 0 ] || fail "a Stop with no away daemon did not exit at once (status $status): $(cat "$out")"
  [ ! -s "$out" ] || fail "a Stop with no away daemon printed: $(cat "$out")"
  [ ! -e "$dir/state/arm-ran" ] || fail "the hook armed a watcher under the away record"
  pass "supervision-gap: a Stop with no away daemon stays inert for the guard"
}

test_daemon_death_under_away_record_wakes_the_primary_once
test_return_from_away_ends_the_follow_quietly
test_daemon_restart_within_grace_is_quiet
test_no_daemon_at_stop_stays_inert
