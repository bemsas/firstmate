#!/usr/bin/env bash
# Linux desktop timer: isolated homes, real lock identities, fake local transports.
# No watcher, primary harness, notification service or Herdr server is started.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if [ "$(uname)" != Linux ] || ! command -v flock >/dev/null; then
  printf '1..0 # SKIP requires Linux procfs and flock\nFM_TEST_COMPLETE\n'
  exit 0
fi

tmp=$(fm_test_tmproot fm-continuity)
fake=$(fm_fakebin "$tmp")
export HOME="$tmp" PATH="$fake:$PATH" ROOT
unset FM_WAKE_QUEUE FM_PROC_ROOT_OVERRIDE TMUX TMUX_PANE FM_TASK_INBOX FM_SUPERVISION_ACTOR
owner='' frontend=''
stop_owner() {
  local child
  for child in "$owner" "$frontend"; do
    [ -n "$child" ] || continue
    kill "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
  done
  owner='' frontend=''
}
trap 'stop_owner; fm_test_cleanup' EXIT
ln -s "$(type -P sleep)" "$fake/claude"
ln -s "$(type -P sleep)" "$fake/codex"
mkdir "$tmp/helper"
ln -s "$(type -P bash)" "$tmp/helper/claude"
cat > "$tmp/reanchor" <<'SH'
set -eu
CLAUDE_PID=$$ CLAUDE_CODE_SESSION_ID=$2 bash "$ROOT/bin/fm-lock.sh" > "$FM_HOME/acquired"
if [ -e "$FM_HOME/rekey" ]; then
  if [ -e "$FM_HOME/foreign-proof" ]; then
    # Same PIDs, but a different conversation and a previous anchor lifetime.
    awk 'NR == 1 { $0 = "foreign" } NR == 2 { $4 = 0 } 1' "$FM_HOME/state/.lock-frontend" > "$FM_HOME/stale"
    mv "$FM_HOME/stale" "$FM_HOME/state/.lock-frontend"
  fi
  cp "$FM_HOME/state/.lock-frontend" "$FM_HOME/original-proof"
  CLAUDE_PID=$$ CLAUDE_CODE_SESSION_ID=cleared bash "$ROOT/bin/fm-lock.sh" > "$FM_HOME/confirmed"
  if [ -e "$FM_HOME/retry" ] || [ -e "$FM_HOME/foreign-proof" ]; then
    cp "$FM_HOME/state/.lock-session" "$FM_HOME/first-session"
    cp "$FM_HOME/state/.lock-frontend" "$FM_HOME/first-proof"
    CLAUDE_PID=$$ CLAUDE_CODE_SESSION_ID=cleared bash "$ROOT/bin/fm-lock.sh" > "$FM_HOME/retried"
  fi
fi
touch "$FM_HOME/ready-$$"
exec "$1" 180
SH
REAL_DATE=$(type -P date)
REAL_PS=$(type -P ps)
REAL_MV=$(type -P mv)
export REAL_DATE REAL_PS REAL_MV
cat > "$fake/mv" <<'SH'
#!/usr/bin/env bash
# Fail only the first proof publication after the new session was committed.
if [ "${!#}" = "$FM_HOME/state/.lock-frontend" ] && [ -e "$FM_HOME/retry" ] \
  && [ -e "$FM_HOME/original-proof" ] && [ ! -e "$FM_HOME/write-failed" ]; then
  touch "$FM_HOME/write-failed"
  exit 1
fi
exec "$REAL_MV" "$@"
SH
cat > "$fake/date" <<'SH'
#!/usr/bin/env bash
if [ "$*" = +%s ]; then echo "$NOW"; else exec "$REAL_DATE" "$@"; fi
SH
cat > "$fake/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -o ] && [ "${2:-}" = etimes= ] && [ "${4:-}" = "${RETIRE_ON_ELAPSED_PID:-}" ] && [ -n "${RETIRE_ON_ELAPSED_PID:-}" ]; then
  kill "$RETIRE_ON_ELAPSED_PID" 2>/dev/null || true
fi
if [ "${4:-}" = tpgid= ]; then
  if [ -e "$FM_HOME/background" ]; then echo -1; else exec "$REAL_PS" -p "$2" -o pgid=; fi
else
  exec "$REAL_PS" "$@"
fi
SH
cat > "$fake/tmux" <<'SH'
#!/usr/bin/env bash
[[ "$*" == *'%77'* && "$TMUX" == "$FM_HOME/socket,1,0" ]] || exit 1
case "$1:$*" in
  display-message:*'#{pane_pid}'*) cat "$FM_HOME/pane-pid" ;;
  display-message:*'#{cursor_y}'*) echo 0 ;;
  capture-pane:*) cat "$FM_HOME/screen" ;;
  send-keys:*'-l '*) echo "$5" >> "$FM_HOME/text" ;;
  send-keys:*) echo "$4" >> "$FM_HOME/keys" ;;
  *) exit 1 ;;
esac
SH
cat > "$fake/herdr" <<'SH'
#!/usr/bin/env bash
set -eu
echo "$1 $2" >> "$FM_HOME/calls"
[[ "$*" == *"--session $EXPECTED_SESSION" ]] || exit 1
case "$1 $2" in
  'status --json')
    if [ -e "$FM_HOME/offline" ]; then echo '{"server":{"running":false}}'
    elif [ -e "$FM_HOME/no-socket" ]; then echo '{"server":{"running":true}}'
    else printf '{"server":{"running":true,"socket":"%s/.server.socket"}}\n' "$FM_HOME"; fi ;;
  'agent get')
    if [ -e "$FM_HOME/block-after-receipt" ] && compgen -G "$FM_HOME/state/operational-inbox/continuity-*.msg" >/dev/null; then
      echo blocked > "$FM_HOME/status"
    fi
    printf '{"result":{"agent":{"agent":"claude","agent_status":"%s","agent_session":{"agent":"claude","kind":"id","value":"%s"}}}}\n' \
      "$(cat "$FM_HOME/status")" "$(cat "$FM_HOME/binding")" ;;
  'pane process-info')
    pid=$(cat "$FM_HOME/pane-pid")
    group=$(ps -o pgid= -p "$pid" | tr -d ' ')
    [ ! -e "$FM_HOME/foreign" ] || group=99999999
    printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":%s,"foreground_process_group_id":%s}}}\n' "$EXPECTED_PANE" "$pid" "$group" ;;
  'pane read')
    cat "$FM_HOME/screen"
    if [ -e "$FM_HOME/switch" ]; then echo changed > "$FM_HOME/state/.lock-session"; fi
    if [ -e "$FM_HOME/unpin" ] && [ -e "$FM_HOME/state/.lock-frontend" ]; then
      mv "$FM_HOME/state/.lock-frontend" "$FM_HOME/old-proof"
    fi
    if [ -e "$FM_HOME/recover" ]; then touch "$FM_HOME/state/.last-watcher-beat"; fi
    if [ -e "$FM_HOME/away" ]; then touch "$FM_HOME/state/.afk"; fi
    if [ -e "$FM_HOME/park" ]; then echo 'mode: quiet' > "$FM_HOME/state/.afk-contract"; fi
    if [ -e "$FM_HOME/disappear" ]; then touch "$FM_HOME/offline"; fi ;;
  'pane send-text')
    [ "$3" = "$EXPECTED_PANE" ] || exit 1
    echo "$4" >> "$FM_HOME/text"
    if [ -e "$FM_HOME/replace" ]; then touch "$FM_HOME/firstmate-server-replacing"; fi
    [ ! -e "$FM_HOME/lost" ] || exit 1
    printf '❯ %s\n' "$4" > "$FM_HOME/screen" ;;
  'pane send-keys')
    echo "$4" >> "$FM_HOME/keys"
    echo working > "$FM_HOME/status"
    printf '❯ \n' > "$FM_HOME/screen" ;;
  *) echo "$*" >> "$FM_HOME/unexpected"; exit 1 ;;
esac
SH
chmod +x "$fake"/{herdr,tmux,ps,date,mv}
# shellcheck source=bin/fm-operational-input.sh
. "$ROOT/bin/fm-operational-input.sh"

fixture() {
  stop_owner
  export FM_HOME="$tmp/$1" NOW
  export EXPECTED_SESSION=${2:-desk} EXPECTED_PANE=${3:-w1:p9}
  NOW=$("$REAL_DATE" +%s)
  state=$FM_HOME/state
  log=$state/.continuity.log
  mkdir -p "$state"
  touch "$state/work.meta"
  touch -d "@$((NOW - 300))" "$state/.last-watcher-beat"
  echo main > "$FM_HOME/binding"
  echo idle > "$FM_HOME/status"
  printf '❯ \n' > "$FM_HOME/screen"
  if [ "$1" = tmux ]; then
    TMUX="$FM_HOME/socket,1,0" TMUX_PANE=%77 "$fake/codex" 180 &
  elif [[ "$1" == detached-tmux* ]]; then
    echo main > "$state/.lock-session"
    TMUX="$FM_HOME/socket,1,0" TMUX_PANE=%77 setsid "$fake/claude" 180 &
  elif [ "$1" = detached-herdr ]; then
    echo main > "$state/.lock-session"
    HERDR_ENV=1 HERDR_SESSION=desk HERDR_PANE_ID=w1:p9 setsid "$fake/claude" 180 &
  else
    echo main > "$state/.lock-session"
    if [ "$EXPECTED_SESSION" = default ]; then
      HERDR_ENV=1 HERDR_PANE_ID="$EXPECTED_PANE" "$fake/claude" 180 &
    else
      HERDR_ENV=1 HERDR_SESSION="$EXPECTED_SESSION" HERDR_PANE_ID="$EXPECTED_PANE" "$fake/claude" 180 &
    fi
  fi
  owner=$!
  # The fake front end must predate its lock by at least one kernel tick.
  if [[ "$1" == detached-* ]]; then sleep 0.05; fi
  echo "$owner" > "$state/.lock"
  echo "$owner" > "$FM_HOME/pane-pid"
}

healthy() {
  local lock=$state/.watch.lock
  mkdir -p "$lock"
  echo "$$" > "$lock/pid"
  echo "$ROOT/bin/fm-watch.sh" > "$lock/watcher-path"
  echo "$FM_HOME" > "$lock/fm-home"
  process_identity "$$" > "$lock/pid-identity"
  touch -d "@$NOW" "$state/.last-watcher-beat"
}

process_identity() {
  # Keep the wake library's home globals local to this fixture read.
  # shellcheck disable=SC2016 # The child consumes both positional arguments.
  bash -c '. "$1" && fm_pid_identity "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$1"
}

check() {
  local output
  output=$(bash "$ROOT/bin/fm-continuity-check.sh" 2>&1) || fail "check failed: $output"
  [ -z "$output" ] || fail "expected a silent check: $output"
  [ ! -e "$FM_HOME/unexpected" ] || fail "unexpected transport operation"
}

count() {
  local actual=0
  [ ! -f "$1" ] || actual=$(wc -l < "$1")
  [ "$actual" -eq "$2" ] || fail "$1 got $actual calls, expected $2"
}

test_healthy() {
  fixture healthy
  mv "$state/work.meta" "$FM_HOME/inactive"
  check
  mv "$FM_HOME/inactive" "$state/work.meta"
  healthy
  check
  check
  [ ! -e "$FM_HOME/calls" ] && [ ! -e "$log" ] || fail "healthy or idle poll was not passive"
  pass "idle and healthy homes stay silent without a pane probe or ledger write"
}

test_nudge() {
  local kind doorbell
  fixture dead
  mkdir "$state/operational-inbox"
  touch -d '10 days ago' "$state/operational-inbox/unrelated.msg"
  touch -d '10 days ago' "$state/operational-inbox/continuity-older.msg"
  check
  check
  count "$FM_HOME/text" 1
  count "$FM_HOME/keys" 1
  grep -qx enter "$FM_HOME/keys" || fail "missing submit"
  doorbell=$(cat "$FM_HOME/text")
  fm_operational_doorbell_kind "$doorbell" "$state" kind && [ "$kind" = watcher ] || fail "invalid operational record"
  [ -f "$state/operational-inbox/unrelated.msg" ] || fail "pruned another producer's input"
  [ ! -e "$state/operational-inbox/continuity-older.msg" ] || fail "failed to expire old continuity receipt"
  echo idle > "$FM_HOME/status"
  NOW=$((NOW + 599))
  check
  NOW=$((NOW + 1))
  check
  check
  NOW=$((NOW + 299))
  check
  count "$FM_HOME/text" 1
  NOW=$((NOW + 1))
  check
  count "$FM_HOME/text" 2
  pass "one verified watcher prompt and a fifteen-minute retry"
}

test_queue() {
  fixture queue
  mv "$state/work.meta" "$FM_HOME/inactive"
  healthy
  printf '%s\t1\tcheck\ta\told\n%s\t2\tsignal\tb\tnew\n' "$((NOW - 300))" "$NOW" > "$state/.wake-queue"
  check
  count "$FM_HOME/text" 0
  NOW=$((NOW + 1))
  cp "$state/.wake-queue" "$FM_HOME/original"
  check
  count "$FM_HOME/text" 1
  cmp "$state/.wake-queue" "$FM_HOME/original" || fail "mutated durable queue"
  : > "$state/.wake-queue"
  check
  NOW=$((NOW + 600))
  check
  echo idle > "$FM_HOME/status"
  cp "$FM_HOME/original" "$state/.wake-queue"
  check
  count "$FM_HOME/text" 2
  pass "oldest unhandled wake wins even with a healthy watcher, recovery clears the episode"
}

test_herdr_default() {
  fixture default-session default
  check
  count "$FM_HOME/text" 1
  count "$FM_HOME/keys" 1
  pass "a primary without HERDR_SESSION is reached on the default server"
}

test_herdr_alphanumeric() {
  fixture alphanumeric desk w1:p1AK
  echo 'done' > "$FM_HOME/status"
  check
  count "$FM_HOME/text" 1
  count "$FM_HOME/keys" 1
  pass "a done primary can receive a nudge on its exact alphanumeric pane"
}

test_refusals() {
  local fault
  for fault in draft unknown busy blocked foreign binding switch missing nonagent disappear no-socket; do
    fixture "$fault"
    case "$fault" in
      draft) printf '❯ unsent text\n' > "$FM_HOME/screen" ;;
      unknown) echo unreadable > "$FM_HOME/screen" ;;
      busy) echo working > "$FM_HOME/status" ;;
      blocked) echo blocked > "$FM_HOME/status" ;;
      foreign|switch|disappear|no-socket) touch "$FM_HOME/$fault" ;;
      binding) echo different > "$FM_HOME/binding" ;;
      missing) mv "$state/.lock" "$FM_HOME/unlocked" ;;
      nonagent) echo "$$" > "$state/.lock" ;;
    esac
    check
    count "$FM_HOME/text" 0
    count "$FM_HOME/keys" 0
    grep -q 'ERROR' "$log" || fail "no loud refusal for $fault"
  done
  pass "busy, blocked, unknown, switched, foreign, missing and disappearing targets never receive input"
}

test_blocked_after_receipt() {
  fixture block-after-receipt
  touch "$FM_HOME/block-after-receipt"
  check
  count "$FM_HOME/text" 0
  count "$FM_HOME/keys" 0
  grep -qx blocked "$FM_HOME/status" || fail "fixture never blocked after the receipt"
  grep -q ERROR "$log" || fail "no refusal after a dialog opened"
  pass "a dialog opening after the receipt prevents typing despite an empty composer"
}

test_replacement() {
  fixture replacing
  touch "$FM_HOME/firstmate-server-replacing"
  check
  count "$FM_HOME/text" 0
  count "$FM_HOME/keys" 0
  grep -q ERROR "$log" || fail "replacement went unreported"
  mv "$FM_HOME/firstmate-server-replacing" "$FM_HOME/replaced"
  check
  count "$FM_HOME/text" 1
  count "$FM_HOME/keys" 1
  fixture mid-replacement
  touch "$FM_HOME/replace"
  check
  count "$FM_HOME/text" 1
  count "$FM_HOME/keys" 0
  pass "Herdr replacement blocks both a new send and Enter after typing without starting a server"
}

start_helper() {
  local transport=$1 session=$2 i
  # An unrelated Claude process reclaims the same session through the real
  # lock writer. The pane still contains the original, live front end.
  if [ "$transport" = tmux ]; then
    TMUX="$FM_HOME/socket,1,0" TMUX_PANE=%77 "$tmp/helper/claude" "$tmp/reanchor" "$fake/claude" "$session" &
  else
    HERDR_ENV=1 HERDR_SESSION=desk HERDR_PANE_ID=w1:p9 "$tmp/helper/claude" "$tmp/reanchor" "$fake/claude" "$session" &
  fi
  owner=$!
  for ((i=0; i<200; i++)); do
    [ ! -e "$FM_HOME/ready-$owner" ] || break
    sleep 0.02
  done
  [ -e "$FM_HOME/ready-$owner" ] && [ "$(cat "$state/.lock")" = "$owner" ] && [ "$owner" != "$frontend" ] \
    || fail "fixture failed to move the session lock onto a detached model loop"
}

detached() {
  fixture "detached-$1${2:-}"
  frontend=$owner
  start_helper "$1" main
}

exit_helper() {
  kill "$owner"
  wait "$owner" 2>/dev/null || true
  [ ! -e "/proc/$owner" ] || fail "the old helper is still live"
  kill -0 "$frontend" || fail "the front end exited with the old helper"
  owner=''
}

test_detached_reclaim() {
  detached tmux -reclaim
  exit_helper
  start_helper tmux main
  check
  check
  count "$FM_HOME/text" 1
  count "$FM_HOME/keys" 1
  pass "a same-session helper reclaiming a dead owner's lock keeps the verified live front end"
}

test_younger_frontend_refused() {
  local age before
  for age in old recent; do
    before=$(date +%s.%N)
    fixture "detached-tmux-younger-$age"
    frontend=$owner
    # A process started even a fraction of a second after the old lock
    # cannot be its original front end, even with a matching session ID.
    if [ "$age" = old ]; then
      touch -d "@$((NOW - 3600))" "$state/.lock"
      check
      count "$FM_HOME/text" 0
    else
      touch -d "@$before" "$state/.lock"
    fi
    start_helper tmux main
    check
    count "$FM_HOME/text" 0
    count "$FM_HOME/keys" 0
    [ ! -e "$state/.lock-frontend" ] || fail "younger PID was recorded as a front end"
    grep -q 'ERROR unverified' "$log" || fail "missing refusal for $age lock"
  done
  pass "re-anchoring never promotes a process younger than the old lock"
}

test_detached_rekey() {
  fixture detached-tmux-rekey
  frontend=$owner
  touch "$FM_HOME/rekey"
  start_helper tmux main
  [ "$(cat "$state/.lock-session")" = cleared ] || fail "same-process session ID did not change"
  check
  check
  count "$FM_HOME/text" 1
  count "$FM_HOME/keys" 1
  [ "$(tail -1 "$state/.lock-frontend")" = "$(tail -1 "$FM_HOME/original-proof")" ] \
    || fail "a re-key changed the process proof"
  pass "a same-process /clear retains the original verified front end"
}

test_rekey_retry() {
  fixture detached-tmux-retry
  frontend=$owner
  touch "$FM_HOME/rekey" "$FM_HOME/retry"
  start_helper tmux main
  [ -e "$FM_HOME/write-failed" ] || fail "fixture did not interrupt the proof write"
  grep -qx cleared "$FM_HOME/first-session" || fail "session was not committed before retry"
  cmp "$FM_HOME/original-proof" "$FM_HOME/first-proof" || fail "failed write changed the proof"
  grep -qx cleared "$state/.lock-frontend" || fail "confirmation did not retry the failed proof update"
  check
  count "$FM_HOME/text" 1
  count "$FM_HOME/keys" 1
  pass "the next confirmation repairs a transient proof write failure after /clear"
}

test_rekey_foreign_proof() {
  fixture detached-tmux-foreign-proof
  frontend=$owner
  touch "$FM_HOME/rekey" "$FM_HOME/foreign-proof"
  start_helper tmux main
  grep -qx cleared "$FM_HOME/first-session" || fail "session did not change"
  cmp "$FM_HOME/original-proof" "$state/.lock-frontend" || fail "rekey accepted a foreign anchor"
  check
  count "$FM_HOME/text" 0
  count "$FM_HOME/keys" 0
  grep -q 'ERROR unverified' "$log" || fail "missing stale proof refusal"
  pass "repeated confirmations cannot rekey a foreign proof with a stale process stamp"
}

test_reanchor_owner_exits_during_probe() {
  local previous next i
  detached tmux -race
  previous=$owner
  RETIRE_ON_ELAPSED_PID=$previous
  export RETIRE_ON_ELAPSED_PID
  TMUX="$FM_HOME/socket,1,0" TMUX_PANE=%77 "$tmp/helper/claude" "$tmp/reanchor" "$fake/claude" main &
  next=$!
  wait "$previous" 2>/dev/null || true
  unset RETIRE_ON_ELAPSED_PID
  owner=$next
  for ((i=0; i<200; i++)); do
    [ ! -e "$FM_HOME/ready-$owner" ] || break
    sleep 0.02
  done
  [ -e "$FM_HOME/ready-$owner" ] && [ "$(cat "$state/.lock")" = "$owner" ] \
    || fail "successor did not reclaim after the confirmed helper exited"
  check
  count "$FM_HOME/text" 1
  count "$FM_HOME/keys" 1
  pass "a helper exiting during re-anchor validation carries its verified front end"
}

test_detached_reclaim_refusals() {
  local fault session
  for fault in foreign-session reused-front prior-boot; do
    detached tmux "-$fault"
    exit_helper
    session=main
    if [ "$fault" = foreign-session ]; then
      session=other
    else
      # Keep the same PIDs but invalidate one part of the real handoff.
      awk -v fault="$fault" 'NR == 2 { if (fault == "reused-front") $2 = 0; else $5 = "old-boot" } 1' \
        "$state/.lock-frontend" > "$FM_HOME/stale"
      mv "$FM_HOME/stale" "$state/.lock-frontend"
    fi
    start_helper tmux "$session"
    check
    count "$FM_HOME/text" 0
    count "$FM_HOME/keys" 0
    grep -q 'ERROR unverified' "$log" || fail "missing refusal for $fault"
  done
  pass "a stale lock never transfers the front end across sessions, boots or a reused PID"
}

test_detached_herdr() {
  detached herdr
  echo other > "$FM_HOME/binding"
  check
  count "$FM_HOME/text" 0
  echo main > "$FM_HOME/binding"
  touch "$FM_HOME/unpin"
  check
  check
  count "$FM_HOME/text" 0
  count "$FM_HOME/keys" 0
  mv "$FM_HOME/unpin" "$FM_HOME/pinned"
  mv "$FM_HOME/old-proof" "$state/.lock-frontend"
  check
  check
  count "$FM_HOME/text" 1
  count "$FM_HOME/keys" 1
  pass "a detached Claude owner can reach its verified Herdr front end only in the same session"
}

test_detached_tmux() {
  detached tmux
  echo other > "$state/.lock-session"
  check
  count "$FM_HOME/text" 0
  echo main > "$state/.lock-session"
  touch "$FM_HOME/background"
  check
  count "$FM_HOME/text" 0
  mv "$FM_HOME/background" "$FM_HOME/foreground"
  check
  check
  count "$FM_HOME/text" 1
  count "$FM_HOME/keys" 1
  pass "tmux requires the detached owner's original foreground Claude session"
}

test_away() {
  fixture away
  echo away > "$state/.afk"
  check
  NOW=$((NOW + 1000))
  echo quiet > "$state/.afk"
  check
  grep -q away "$log" || fail "away posture was not recorded"
  grep -q quiet "$log" || fail "quiet posture was not recorded"
  count "$FM_HOME/calls" 0
  mv "$state/.afk" "$FM_HOME/returned"
  check
  count "$FM_HOME/text" 1
  pass "away and quiet only log, returning permits the first nudge"
}

check_parked_record() {
  local mode=$1
  fixture "contract-$mode"
  printf 'mode: %s\n' "$mode" > "$state/.afk-contract"
  printf '%s\t1\tcheck\ta\told\n' "$((NOW - 301))" > "$state/.wake-queue"
  check
  NOW=$((NOW + 901))
  check
  count "$FM_HOME/calls" 0
  count "$FM_HOME/text" 0
  grep -q "suppressed $mode" "$log" || fail "missing $mode suppression"
  mv "$state/.afk-contract" "$FM_HOME/archived"
  check
  count "$FM_HOME/text" 1
  pass "contract-only $mode mode suppresses overdue wakes until return"
}

test_contract_away() { check_parked_record away; }
test_contract_quiet() { check_parked_record quiet; }

test_missing_beat() {
  fixture missing-beat
  mv "$state/.last-watcher-beat" "$FM_HOME/unused"
  check
  NOW=$((NOW + 299))
  check
  count "$FM_HOME/text" 0
  NOW=$((NOW + 1))
  check
  count "$FM_HOME/text" 1
  pass "a missing first beat gets a bounded startup grace"
}

test_tmux() {
  fixture tmux
  touch "$FM_HOME/background"
  check
  count "$FM_HOME/text" 0
  mv "$FM_HOME/background" "$FM_HOME/foreground"
  check
  count "$FM_HOME/text" 1
  grep -qx Enter "$FM_HOME/keys" || fail "tmux prompt was not submitted"
  [ "$(bash "$ROOT/bin/fm-operational-input.sh" kind < "$FM_HOME/text")" = watcher ] || fail "wrong tmux envelope"
  pass "tmux requires the foreground owner and carries a direct operational envelope"
}

test_races() {
  local change other
  for change in recover away park; do
    fixture "race-$change"
    touch "$FM_HOME/$change"
    check
    count "$FM_HOME/text" 0
    count "$FM_HOME/keys" 0
  done
  fixture overlap
  check &
  other=$!
  check
  wait "$other" || fail "concurrent check failed"
  count "$FM_HOME/text" 1
  count "$FM_HOME/keys" 1
  pass "recovery or away during a probe cancels delivery and simultaneous polls send once"
}

test_stop_claim() {
  fixture stop
  {
    echo "epoch=1 owner_pid=$owner outcome=arming"
    process_identity "$owner"
  } > "$state/.claude-autoarm-epoch"
  check
  count "$FM_HOME/calls" 0
  touch -d "@$((NOW - 301))" "$state/.claude-autoarm-epoch"
  check
  count "$FM_HOME/text" 1
  pass "a live Stop claim covers startup but a stale generation cannot hide a lapse"
}

test_handoff() {
  fixture handoff
  echo pending > "$state/.supervision-handoff-pending"
  printf '%s\t%s\n' "$owner" "$(process_identity "$owner")" > "$state/.supervision-handoff-owner"
  printf '%s\t1\tcheck\ta\told\n' "$((NOW - 301))" > "$state/.wake-queue"
  check
  count "$FM_HOME/calls" 0
  printf '%s\tstale\n' "$owner" > "$state/.supervision-handoff-owner"
  check
  count "$FM_HOME/text" 1
  pass "a verified handoff owns delivery, a stale handoff does not"
}

test_unconfirmed() {
  fixture lost
  touch "$FM_HOME/lost"
  check
  check
  NOW=$((NOW + 600))
  check
  count "$FM_HOME/text" 1
  count "$FM_HOME/keys" 0
  grep -q 'ERROR unconfirmed' "$log" || fail "ambiguous send was marked successful"
  pass "a transport failure after typing cannot trigger another send inside the cooldown"
}

fm_test_run test_healthy test_nudge test_queue test_refusals test_away test_missing_beat \
  test_tmux test_races test_stop_claim test_handoff test_unconfirmed \
  test_detached_herdr test_detached_tmux test_replacement test_contract_away test_contract_quiet \
  test_detached_reclaim test_reanchor_owner_exits_during_probe test_detached_reclaim_refusals \
  test_younger_frontend_refused test_detached_rekey test_rekey_retry test_rekey_foreign_proof \
  test_herdr_default test_herdr_alphanumeric test_blocked_after_receipt
