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
make_away_home() {  # <dir> [away|quiet]
  local dir=$1 mode=${2:-away}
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
  printf '%s\n' "$mode" > "$dir/state/.afk"
  printf '%s\n' "$dir"
}

# Record a live stand-in daemon in the home's singleton daemon lock.
start_daemon() {  # <dir>
  local dir=$1 pid identity lockdir="$1/state/.supervise-daemon.lock"
  sleep 600 &
  pid=$!
  DAEMON_PIDS+=("$pid")
  identity=$(FM_STATE_OVERRIDE="$dir/state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$pid")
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
    | FM_HOME="$dir" FM_CLAUDE_AFK_FOLLOW_POLL=1 FM_CLAUDE_AFK_FOLLOW_GRACE="${GAP_GRACE:-2}" \
      FM_CLAUDE_AFK_FOLLOW_MAX="${GAP_MAX:-}" \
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

# An /afk entry would replace a quiet record with an away one, so the wake for
# a stopped quiet daemon must send the session to /quiet.
test_quiet_daemon_death_keeps_quiet_mode() {
  local dir out pid status
  dir=$(make_away_home "$TMP_ROOT/quiet-death" quiet)
  out="$dir/hook.out"
  start_daemon "$dir"
  run_stop_bg "$dir" "$out"
  pid=$HOOK_PID
  sleep 1.5
  kill "$DAEMON_PID"
  hook_status "$pid" 20; status=$HOOK_STATUS
  [ "$status" = 2 ] || fail "the follower did not wake the primary after the quiet daemon stopped (status $status): $(cat "$out")"
  assert_contains "$(cat "$out")" "quiet-mode supervision is OFF" "the wake did not name quiet mode"
  assert_contains "$(cat "$out")" "load /quiet and ensure the daemon is running" "the wake did not send the session to /quiet"
  assert_not_contains "$(cat "$out")" "/afk" "the wake sent a quiet session to /afk"
  pass "supervision-gap: a stopped quiet daemon's wake keeps quiet mode"
}

# The follow ends at its cap while the away record stands, so it must not end
# silently: a live daemon gets one renewal wake for the next turn end to
# follow again.
test_follow_cap_renews_while_the_daemon_supervises() {
  local dir out pid status
  dir=$(make_away_home "$TMP_ROOT/cap-renew")
  out="$dir/hook.out"
  start_daemon "$dir"
  GAP_MAX=3 run_stop_bg "$dir" "$out"
  pid=$HOOK_PID
  hook_status "$pid" 20; status=$HOOK_STATUS
  [ "$status" = 2 ] || fail "the follow ended at its cap without a renewal wake (status $status): $(cat "$out")"
  assert_contains "$(cat "$out")" "follow reached its bound with the daemon still supervising" "the cap wake did not say the follow renews"
  assert_not_contains "$(cat "$out")" "supervision is OFF" "the cap wake reported a live daemon as off"
  kill "$DAEMON_PID" 2>/dev/null || true
  pass "supervision-gap: the follow cap renews with one wake while the daemon supervises"
}

# A daemon that stops in the last grace period before the cap is reported at
# the cap instead of being dropped.
test_follow_cap_reports_a_daemon_stopped_inside_the_grace() {
  local dir out pid status
  dir=$(make_away_home "$TMP_ROOT/cap-stopped")
  out="$dir/hook.out"
  start_daemon "$dir"
  GAP_MAX=4 GAP_GRACE=60 run_stop_bg "$dir" "$out"
  pid=$HOOK_PID
  sleep 1.5
  kill "$DAEMON_PID"
  hook_status "$pid" 20; status=$HOOK_STATUS
  [ "$status" = 2 ] || fail "a daemon stopped inside the grace was dropped at the cap (status $status): $(cat "$out")"
  assert_contains "$(cat "$out")" "away-mode supervision is OFF" "the cap did not report the stopped daemon"
  pass "supervision-gap: the follow cap reports a daemon that stopped inside the grace"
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

# Session start reads only, so its digest is the first place a closed home
# shows the gap: a session that ran the daemon closed, the daemon shut down
# with it, and the away record stayed with nothing running for days.
SESSION_START="$ROOT/bin/fm-session-start.sh"
run_session_start() {  # <home> <root> [primary-harness]
  env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    FM_HOME="$1" FM_ROOT_OVERRIDE="$2" PATH="$FAKEBIN:/usr/bin:/bin" \
    FM_TEST_HARNESS="${3:-claude}" "$SESSION_START" 2>&1
}

# A home that opts out of the supervision host launches the away daemon, as
# the live plain-arm home does; pass "host" to keep the host on.
make_session_world() {  # <name> [host]; echoes <home>|<root>
  local w="$TMP_ROOT/$1"
  mkdir -p "$w/home/state" "$w/home/data" "$w/home/config"
  [ "${2:-}" = host ] || : > "$w/home/config/supervision-host-off"
  git init -q -b main "$w/root"
  git -C "$w/root" commit -q --allow-empty -m init
  FM_HOME="$w/home" "$ROOT/bin/fm-afk-contract.sh" enter >/dev/null 2>&1 || fail "could not record the away posture"
  printf 'away\n' > "$w/home/state/.afk"
  printf '%s|%s\n' "$w/home" "$w/root"
}

test_session_start_reports_away_record_with_no_daemon() {
  local rec home root out
  rec=$(make_session_world start-no-daemon)
  IFS='|' read -r home root <<<"$rec"
  printf '[2026-12-15T00:43:16+0000] daemon shutting down\n' > "$home/state/.supervise-daemon.log"
  out=$(run_session_start "$home" "$root")
  assert_contains "$out" "present - away posture recorded at" "the digest did not date the away record"
  assert_contains "$out" "NO away daemon is running, so supervision is OFF" "the digest did not say supervision is off"
  assert_contains "$out" "last daemon log line: [2026-12-15T00:43:16+0000] daemon shutting down" "the digest did not date the daemon's stop"
  assert_not_contains "$out" "the away daemon owns the watcher" "the digest still claimed a daemon owns the watcher"
  pass "supervision-gap: session start says plainly that away is recorded with no daemon, and since when"
}

test_session_start_keeps_the_daemon_line_while_it_runs() {
  local rec home root out
  rec=$(make_session_world start-live-daemon)
  IFS='|' read -r home root <<<"$rec"
  start_daemon "$home"
  out=$(run_session_start "$home" "$root")
  assert_contains "$out" "the away daemon owns the watcher" "the digest lost the live daemon line"
  assert_not_contains "$out" "supervision is OFF" "the digest reported a live daemon as off"
  kill "$DAEMON_PID" 2>/dev/null || true
  pass "supervision-gap: session start keeps the daemon line while the daemon runs"
}

# Pi, and away mode on a home that runs the supervision host, never launch the
# daemon (bin/fm-afk-launch.sh refuses), so a flag there is stale, not a
# daemon to restart.
test_session_start_never_asks_to_restart_a_refused_daemon() {
  local rec home root out harness
  for harness in pi claude; do
    rec=$(make_session_world "start-refused-$harness" host)
    IFS='|' read -r home root <<<"$rec"
    out=$(run_session_start "$home" "$root" "$harness")
    assert_contains "$out" "this home never launches the away daemon" "$harness: the digest did not call the flag stale"
    assert_not_contains "$out" "restart the daemon" "$harness: the digest told the session to restart a refused daemon"
  done
  pass "supervision-gap: session start never asks Pi or supervision-host homes to restart a refused daemon"
}

test_daemon_death_under_away_record_wakes_the_primary_once
test_quiet_daemon_death_keeps_quiet_mode
test_follow_cap_renews_while_the_daemon_supervises
test_follow_cap_reports_a_daemon_stopped_inside_the_grace
test_return_from_away_ends_the_follow_quietly
test_daemon_restart_within_grace_is_quiet
test_no_daemon_at_stop_stays_inert
test_session_start_reports_away_record_with_no_daemon
test_session_start_keeps_the_daemon_line_while_it_runs
test_session_start_never_asks_to_restart_a_refused_daemon
