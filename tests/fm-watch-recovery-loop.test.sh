#!/usr/bin/env bash
# Pin the Pi/OpenCode recovery-loop fix: one announcement per generation, and a
# handling successor that keeps supervising instead of going blind.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-recovery-loop)
export NODE_NO_WARNINGS=1

install_pi_watch_extension_fixture() {
  local repo=$1
  mkdir -p \
    "$repo/.pi/extensions/lib" \
    "$repo/node_modules/@earendil-works/pi-coding-agent" \
    "$repo/node_modules/@earendil-works/pi-tui" \
    "$repo/node_modules/typebox" \
    "$repo/bin"
  cp "$ROOT/.pi/extensions/fm-primary-pi-watch.ts" "$repo/.pi/extensions/fm-primary-pi-watch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-branch-dispatch.ts" "$repo/.pi/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-native-contract.ts" "$repo/.pi/extensions/lib/fm-native-contract.ts"
  cp "$ROOT/.pi/extensions/lib/fm-async-exec.ts" "$repo/.pi/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.pi/extensions/lib/fm-calm-visibility.ts" "$repo/.pi/extensions/lib/fm-calm-visibility.ts"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$repo/.pi/extensions/lib/fm-operational-input.ts"
  cp "$ROOT/bin/fm-operational-input.sh" "$repo/bin/fm-operational-input.sh"
  chmod +x "$repo/bin/fm-operational-input.sh"
  cat > "$repo/node_modules/@earendil-works/pi-coding-agent/package.json" <<'JSON'
{"name":"@earendil-works/pi-coding-agent","type":"module","exports":"./index.js"}
JSON
  cat > "$repo/node_modules/@earendil-works/pi-coding-agent/index.js" <<'JS'
export function getMarkdownTheme() { return {}; }
export class UserMessageComponent {
  render() { return []; }
  invalidate() {}
}
JS
  cat > "$repo/node_modules/@earendil-works/pi-tui/package.json" <<'JSON'
{"name":"@earendil-works/pi-tui","type":"module","exports":"./index.js"}
JSON
  cat > "$repo/node_modules/@earendil-works/pi-tui/index.js" <<'JS'
export class Box {
  addChild() {}
  clear() {}
  setBgFn() {}
}
export class Container {}
export class Text {}
JS
  cat > "$repo/node_modules/typebox/package.json" <<'JSON'
{"name":"typebox","type":"module","exports":"./index.js"}
JSON
  cat > "$repo/node_modules/typebox/index.js" <<'JS'
export const Type = {
  Object(properties) {
    return { type: "object", properties, additionalProperties: false };
  },
};
JS
}

# T1: a lost --handling-delivered handshake must not re-announce forever.
# The real Pi extension drives the real arm/watcher, with only the handshake
# RPC forced to fail. After the first recovery follow-up, wait past the old
# ~52s loop period so a regression would emit a second follow-up.
test_unacknowledged_recovery_is_announced_once_per_generation() {
  local repo home plugin fakebin out status lock_pid messages
  repo="$TMP_ROOT/t1-root"
  home="$TMP_ROOT/t1-home"
  fakebin="$TMP_ROOT/t1-fakebin"
  mkdir -p "$repo/bin" "$home/state" "$home/config" "$fakebin"
  install_pi_watch_extension_fixture "$repo"
  plugin="$repo/.pi/extensions/fm-primary-pi-watch.ts"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/tmux"
  cat > "$repo/bin/fm-watch-arm.sh" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = --handling-delivered ]; then
  exit 1
fi
export FM_ROOT_OVERRIDE="$ROOT"
export PATH="$fakebin:\$PATH"
exec "$ROOT/bin/fm-watch-arm.sh" "\$@"
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  : > "$home/state/seed.meta"
  printf 'pending:downtime:seed.1.aaa\n' > "$home/state/.watcher-down"
  chmod 600 "$home/state/.watcher-down"
  printf '%s\t1\tcheck\tseed\tcheck: seed recovery\n' "$(date +%s)" > "$home/state/.wake-queue"
  out=$(
    PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" \
      FM_STATE_OVERRIDE="$home/state" PATH="$fakebin:$PATH" \
      FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
      node --input-type=module 2>&1 <<'EOF'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
const prompts = [];
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "fm_watch_arm_pi") tool = candidate;
  },
  sendUserMessage: async (message) => {
    prompts.push(String(message));
  },
};
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
if (!tool) throw new Error("Pi watch tool was not registered");
await tool.execute("tool-call-t1", {}, undefined, undefined, {});
const deadline = Date.now() + 75000;
let firstAt = 0;
while (Date.now() < deadline) {
  const rearm = prompts.filter((message) => message.includes("check: rearm-resurface"));
  if (rearm.length > 1) {
    throw new Error(`unbounded recovery loop: ${rearm.length} rearm-resurface follow-ups`);
  }
  if (rearm.length === 1 && firstAt === 0) firstAt = Date.now();
  if (firstAt && Date.now() - firstAt >= 55000) break;
  await new Promise((resolve) => setTimeout(resolve, 200));
}
const rearm = prompts.filter((message) => message.includes("check: rearm-resurface"));
if (rearm.length !== 1) {
  throw new Error(`expected exactly one recovery follow-up, got ${rearm.length}: ${prompts.join(" || ")}`);
}
const lockPid = existsSync(`${process.env.FM_HOME}/state/.watch.lock/pid`)
  ? readFileSync(`${process.env.FM_HOME}/state/.watch.lock/pid`, "utf8").trim()
  : "";
if (!/^[0-9]+$/.test(lockPid)) throw new Error("successor watcher lock pid missing");
try {
  process.kill(Number(lockPid), 0);
} catch {
  throw new Error(`successor watcher ${lockPid} is not alive`);
}
const marker = readFileSync(`${process.env.FM_HOME}/state/.watcher-down`, "utf8").trim();
if (!marker.startsWith("announced:") && !marker.startsWith("pending:")) {
  throw new Error(`successor did not keep a live recovery episode: ${marker}`);
}
console.log(`T1_MESSAGES=${rearm.length}`);
console.log(`T1_LOCK_PID=${lockPid}`);
console.log(`T1_MARKER=${marker}`);
process.exit(0);
EOF
  )
  status=$?
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf '%s\n' "$out"
  fi
  lock_pid=$(sed -n 's/^T1_LOCK_PID=//p' <<<"$out" | tail -1)
  messages=$(sed -n 's/^T1_MESSAGES=//p' <<<"$out" | tail -1)
  if [ -n "$lock_pid" ]; then
    kill -TERM "$lock_pid" 2>/dev/null || true
  fi
  expect_code 0 "$status" "an unacknowledged recovery must be announced at most once per generation: $out"
  [ "$messages" = 1 ] || fail "T1 did not report a single recovery follow-up: $out"
  pass "unacknowledged recovery is announced at most once per generation and the successor stays alive"
}

# T2: a handling successor must enter its poll loop and surface a real crew
# event within a bounded startup-and-poll budget instead of sitting in a
# pre-loop wait that refreshes the liveness beacon and then exits with a
# synthetic rearm-resurface.
test_handling_successor_does_not_go_blind() {
  local dir home state fakebin child event_start now out
  dir=$(make_case recovery-gap-successor)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  mkdir -p "$home/data"
  : > "$state/crew.meta"
  printf 'pending:downtime:gap.1.aaa\n' > "$state/.watcher-down"
  chmod 600 "$state/.watcher-down"
  out="$dir/watch.out"
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 \
    FM_WATCH_HANDLING_SUCCESSOR=1 "$WATCH" > "$out" 2>&1 &
  child=$!
  now=0
  while [ "$now" -lt 40 ]; do
    [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$child" ] && break
    sleep 0.1
    now=$((now + 1))
  done
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$child" ] \
    || { kill -TERM "$child" 2>/dev/null || true; fail "handling successor did not take the watcher lock"; }
  sleep 0.4
  printf 'done: crew finished its task\n' >> "$state/crew.status"
  event_start=$(date +%s)
  now=0
  while [ "$now" -lt 20 ]; do
    if grep -q '^signal:' "$out" 2>/dev/null; then
      break
    fi
    sleep 0.5
    now=$((now + 1))
  done
  if ! grep -q '^signal:' "$out" 2>/dev/null; then
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    fail "handling successor did not surface the crew event within the bounded startup-and-poll budget (waited $(( $(date +%s) - event_start ))s): $(cat "$out")"
  fi
  grep -F 'crew.status' "$out" >/dev/null \
    || { kill -TERM "$child" 2>/dev/null || true; fail "handling successor did not name the crew status file: $(cat "$out")"; }
  grep "$(printf '\tsignal\tcrew.status\t')" "$state/.wake-queue" >/dev/null \
    || { kill -TERM "$child" 2>/dev/null || true; fail "handling successor did not enqueue a durable row for the crew event"; }
  ! grep -F 'check: rearm-resurface' "$out" >/dev/null \
    || { kill -TERM "$child" 2>/dev/null || true; fail "handling successor emitted synthetic recovery instead of supervising: $(cat "$out")"; }
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf 'T2_WATCH_OUTPUT=%s\n' "$(tr '\n' ' ' < "$out")"
    printf 'T2_QUEUE_ROW=%s\n' "$(grep "$(printf '\tsignal\tcrew.status\t')" "$state/.wake-queue" | tail -1)"
  fi
  kill -TERM "$child" 2>/dev/null || true
  wait "$child" 2>/dev/null || true
  pass "a resurfacing handling successor stays alive and supervises instead of going blind"
}

# Block the first beacon after the startup arm-check. The prior turn can now
# take over the episode before the successor scans an already seen decision.
test_handling_successor_rechecks_startup_episode() {
  local phase=$1 dir state child now out
  dir=$(make_case "recovery-startup-$phase")
  state="$dir/state"
  out="$dir/watch.out"
  mkdir -p "$dir/home/data"
  printf 'needs-decision [key=old]: still open\n' > "$state/old.status"
  # shellcheck disable=SC2016 # The fixture shell receives the library and state as arguments.
  fx_env "$dir" bash -c '
    . "$1"
    fm_wake_status_mark_current "$2" "$2/old.status"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" || fail "could not mark the prior decision seen"
  printf 'pending:downtime:startup.1\n' > "$state/.watcher-down"
  cat > "$dir/fakebin/touch" <<'SH'
#!/usr/bin/env bash
if [ "$1" = "$FM_STATE_OVERRIDE/.last-watcher-beat" ]; then
  : > "$FM_STATE_OVERRIDE/ready"
  while [ ! -e "$FM_STATE_OVERRIDE/resume" ] && [ "$SECONDS" -lt 30 ]; do sleep 0.05; done
fi
exec "$REAL_TOUCH" "$@"
SH
  chmod +x "$dir/fakebin/touch"
  REAL_TOUCH=$(command -v touch) PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 \
    FM_WATCH_HANDLING_SUCCESSOR=1 "$WATCH" > "$out" 2>&1 &
  child=$!
  now=0
  while [ ! -e "$state/ready" ] && [ "$now" -lt 120 ] && kill -0 "$child" 2>/dev/null; do
    sleep 0.1
    now=$((now + 1))
  done
  assert_present "$state/ready" "successor never reached its first beacon"
  assert_grep 'announced:downtime:startup.1' "$state/.watcher-down" "startup did not consume the pending marker"
  # shellcheck disable=SC2016 # The fixture shell advances the marker under its lock.
  fx_env "$dir" bash -c '
    . "$1"
    fm_recovery_marker_begin_handling "$2" startup.1 || exit 1
    [ "$3" = handling ] || fm_recovery_marker_ack "$2" startup.1
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state/.watcher-down" "$phase" || fail "could not advance the episode"
  printf 'done: new event\n' > "$state/crew.status"
  : > "$state/resume"
  now=0
  while [ "$now" -lt 120 ] && kill -0 "$child" 2>/dev/null; do
    sleep 0.1
    now=$((now + 1))
  done
  if kill -0 "$child" 2>/dev/null; then
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    fail "successor missed the new event after $phase: $(cat "$out")"
  fi
  wait "$child" || fail "successor failed after $phase: $(cat "$out")"
  assert_no_grep 'check: rearm-resurface' "$out" "the $phase episode resurfaced for an old open decision"
  assert_grep 'crew.status' "$out" "successor missed the later event"
  assert_grep "$(printf '\tsignal\tcrew.status\t')" "$state/.wake-queue" "new event was not durable"
  pass "a successor skips the $phase startup episode and delivers the next event"
}

# A handling successor must surface a pending episode consumed at startup.
test_handling_successor_surfaces_startup_pending_episode() {
  local dir state child now out
  dir=$(make_case recovery-startup-pending)
  state="$dir/state"
  mkdir -p "$dir/home/data"
  printf 'pending:downtime:startup.1.aaa\n' > "$state/.watcher-down"
  chmod 600 "$state/.watcher-down"
  printf '%s\t1\tcheck\tinbox:n1\tcheck: waiting row\n' "$(date +%s)" > "$state/.wake-queue"
  out="$dir/watch.out"
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 \
    FM_WATCH_HANDLING_SUCCESSOR=1 "$WATCH" > "$out" 2>&1 &
  child=$!
  now=0
  while [ "$now" -lt 40 ] && kill -0 "$child" 2>/dev/null; do
    sleep 0.25
    now=$((now + 1))
  done
  if kill -0 "$child" 2>/dev/null; then
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    fail "handling successor lost its startup recovery: $(cat "$out")"
  fi
  wait "$child" 2>/dev/null || true
  [ "$(grep -c '^check: rearm-resurface$' "$out")" -eq 1 ] \
    || fail "expected one startup recovery wake: $(cat "$out")"
  grep "$(printf '\tcheck\tinbox:n1\t')" "$state/.wake-queue" >/dev/null \
    || fail "startup recovery lost the waiting row"
  pass "handling successor surfaces a pending episode consumed at startup"
}

# T3: a row appended after the predecessor closes but before its handling
# successor can inspect the queue must survive the handoff and reach main.
test_handling_successor_resurfaces_a_row_appended_during_startup() {
  local dir home state fakebin child blocker now out
  dir=$(make_case recovery-startup-append)
  home="$dir/home"
  state="$dir/state"
  fakebin="$dir/fakebin"
  mkdir -p "$home/data"
  printf 'pending:downtime:later.1.aaa\n' > "$state/.watcher-down"
  chmod 600 "$state/.watcher-down"
  printf '%s\t1\tstale\tfm-demo\tstale: fm-demo (the delivered wake)\n' "$(date +%s)" > "$state/.wake-queue"
  printf '1\n' > "$state/.wake-queue.seq"
  out="$dir/watch.out"

  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    : > "$2/queue-held"
    while [ ! -e "$2/append-now" ]; do sleep 0.02; done
    fm_wake_append_locked check inbox:n1 "check: captain inbox note n1 - from Basecamp" || exit 1
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" &
  blocker=$!
  now=0
  while [ "$now" -lt 100 ] && [ ! -e "$state/queue-held" ]; do
    sleep 0.02
    now=$((now + 1))
  done
  [ -e "$state/queue-held" ] || { kill "$blocker" 2>/dev/null || true; fail "fixture: queue lock was not held"; }

  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 \
    FM_WATCH_HANDLING_SUCCESSOR=1 "$WATCH" > "$out" 2>&1 &
  child=$!
  now=0
  while [ "$now" -lt 40 ]; do
    [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$child" ] && break
    sleep 0.1
    now=$((now + 1))
  done
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$child" ] \
    || { kill -TERM "$child" "$blocker" 2>/dev/null || true; fail "handling successor did not take the watcher lock"; }
  : > "$state/append-now"
  wait "$blocker" || { kill -TERM "$child" 2>/dev/null || true; fail "fixture: startup append failed"; }
  now=0
  while [ "$now" -lt 40 ] && [ ! -e "$state/.last-watcher-beat" ]; do
    sleep 0.1
    now=$((now + 1))
  done
  [ -e "$state/.last-watcher-beat" ] \
    || { kill -TERM "$child" 2>/dev/null || true; fail "fixture: handling successor never finished startup"; }
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_recovery_marker_begin_handling "$2/.watcher-down" later.1.aaa || exit 1
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    awk -F "\t" "\$2 != 1" "$FM_WAKE_QUEUE" > "$FM_WAKE_QUEUE.tmp" \
      && mv -f "$FM_WAKE_QUEUE.tmp" "$FM_WAKE_QUEUE" || exit 1
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    fm_recovery_marker_handling_settled "$2/.watcher-down"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" \
    || { kill -TERM "$child" 2>/dev/null || true; fail "fixture: handled-turn settlement failed"; }

  now=0
  while [ "$now" -lt 40 ] && kill -0 "$child" 2>/dev/null; do
    sleep 0.25
    now=$((now + 1))
  done
  if kill -0 "$child" 2>/dev/null; then
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    fail "handling successor never resurfaced the startup-window row: $(cat "$out"; cat "$state/.watcher-down")"
  fi
  wait "$child" 2>/dev/null || true
  [ "$(grep -c '^check: rearm-resurface$' "$out")" -eq 1 ] \
    || fail "handling successor did not close once with the recovery wake: $(cat "$out")"
  grep "$(printf '\tcheck\tinbox:n1\t')" "$state/.wake-queue" >/dev/null \
    || fail "the resurfaced inbox row must stay queued for main"
  grep -E '^(pending|announced):downtime:' "$state/.watcher-down" >/dev/null \
    || fail "the resurfaced close must leave a deliverable downtime episode: $(cat "$state/.watcher-down")"
  pass "a handling successor resurfaces a row appended during startup"
}

# T4: a remote-reply capture whose ingest never committed, and whose bytes a
# later capture then committed, must not hold the recovery episode open. A real
# row that arrives while main handles the wake still opens a newer episode.
fx_sha256() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

fx_delta() { # <from-log> <to-log> <result-file>
  local from to
  from=$(wc -c < "$1" | tr -d ' ')
  to=$(wc -c < "$2" | tr -d ' ')
  tail -c +"$((from + 1))" "$2" > "$3.payload"
  {
    printf 'schema=fm-remote-delta.v1\nstatus=delta\npath=state/parent-replies.status\n'
    printf 'from_offset=%s\nto_offset=%s\n' "$from" "$to"
    printf 'from_prefix_sha256=%s\nto_prefix_sha256=%s\n' "$(fx_sha256 "$1")" "$(fx_sha256 "$2")"
    printf 'payload_sha256=%s\npayload_bytes=%s\nreason=\n\n' "$(fx_sha256 "$3.payload")" "$((to - from))"
    cat "$3.payload"
  } > "$3"
}

fx_env() { # <dir> <command> [argv...]
  local dir=$1
  shift
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/state" \
    FM_PROCEVENT_CLAIM_ROOT="$dir/claims" "$@"
}

fx_capture() { # <dir> <delta-file>
  # shellcheck disable=SC2016 # The inner shell owns these expansions.
  fx_env "$1" bash -c '
    . "$1/bin/fm-pr-lib.sh"
    . "$1/bin/fm-wake-lib.sh"
    . "$1/bin/fm-procevent-lib.sh"
    fm_procevent_capture "$2" remote-reply-ios remote-reply "$3"
  ' _ "$ROOT" "$1/state" "$2" >/dev/null || fail "fixture: capture failed"
}

# Run one ordinary (non-successor) watcher cycle until it closes on a wake.
fx_watch_until_wake() { # <dir> <expected-text>
  local dir=$1 child now=0
  PATH="$dir/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$dir/home" \
    FM_STATE_OVERRIDE="$dir/state" FM_PROCEVENT_CLAIM_ROOT="$dir/claims" \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 \
    "$WATCH" > "$dir/watch.out" 2>&1 &
  child=$!
  while [ "$now" -lt 120 ] && kill -0 "$child" 2>/dev/null; do
    sleep 0.25
    now=$((now + 1))
  done
  if kill -0 "$child" 2>/dev/null; then
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    fail "watcher did not close on '$2': $(cat "$dir/watch.out")"
  fi
  wait "$child" 2>/dev/null || true
  grep -F -- "$2" "$dir/watch.out" >/dev/null \
    || fail "watcher closed without '$2': $(cat "$dir/watch.out")"
}

# Drain, then leave the presented generation in FX_GENERATION.
fx_drain() { # <dir>
  fx_env "$1" "$ROOT/bin/fm-wake-drain.sh" > "$1/drain.out" 2> "$1/drain.err" \
    || fail "drain failed: $(cat "$1/drain.err")"
  FX_GENERATION=$(sed -n 's/.*--recovery-generation \([A-Za-z0-9._-]*\).*/\1/p' "$1/drain.err" | tail -1)
  [ -n "$FX_GENERATION" ] || fail "drain named no recovery generation: $(cat "$1/drain.err")"
}

fx_ack() { # <dir> <cutoff>
  fx_env "$1" "$ROOT/bin/fm-wake-drain.sh" --ack-through "$2" \
    --recovery-generation "$FX_GENERATION" > "$1/ack.out" 2>&1 \
    || fail "acknowledgement failed: $(cat "$1/ack.out")"
}

test_superseded_remote_capture_does_not_hold_recovery_open() {
  local dir state out
  dir=$(make_case recovery-superseded-capture)
  state="$dir/state"
  mkdir -p "$dir/home/data"
  : > "$dir/log0"
  printf 'done: first reply\n' > "$dir/log1"
  { cat "$dir/log1"; printf 'working: second reply\n'; } > "$dir/log2"
  fx_delta "$dir/log0" "$dir/log1" "$dir/delta1"
  fx_delta "$dir/log0" "$dir/log2" "$dir/delta2"

  # Capture 1 is announced while still retryable. Capture 2 then re-reads the
  # same offset and commits, leaving capture 1 behind the cursor.
  fx_capture "$dir" "$dir/delta1"
  fx_env "$dir" "$ROOT/bin/fm-procevent.sh" reconcile >/dev/null || fail "first publication failed"
  fx_watch_until_wake "$dir" 'procevent:remote-reply-ios:1'
  fx_capture "$dir" "$dir/delta2"
  fx_env "$dir" "$ROOT/bin/fm-procevent-remote-reply.sh" ingest ios \
    "$state/procevent-inbox/remote-reply-ios.2.result" >/dev/null \
    || fail "the superseding capture did not ingest"
  fx_env "$dir" "$ROOT/bin/fm-procevent.sh" handled remote-reply-ios 2 >/dev/null \
    || fail "capture 2 was not acknowledged"

  # Main handles the queued wake. A watcher restarts and a real row arrives:
  # that newer episode must survive the older acknowledgement.
  fx_drain "$dir"
  fx_watch_until_wake "$dir" 'check: rearm-resurface'
  out=$(fx_env "$dir" "$ROOT/bin/fm-procevent.sh" reconcile) || fail "reconcile during handling failed"
  assert_contains "$out" 'published=0' "the superseded capture was published again"
  assert_present "$state/procevent-inbox/remote-reply-ios.1.handled" "the superseded capture stayed unhandled"
  append_wake "$state" check inbox:n1 'check: captain inbox note n1'
  fx_ack "$dir" 1
  assert_grep 'a newer recovery episode is pending' "$dir/ack.out" \
    "a real newer recovery episode was retired by an older acknowledgement"
  assert_grep "$(printf '\tcheck\tinbox:n1\t')" "$state/.wake-queue" "the real row was consumed unseen"

  fx_watch_until_wake "$dir" 'check: rearm-resurface'
  fx_drain "$dir"
  fx_ack "$dir" "$(awk -F '\t' '$2 ~ /^[0-9]+$/ && $2 > max { max=$2 } END { print max+0 }' "$dir/drain.out")"
  assert_no_grep 'newer recovery episode' "$dir/ack.out" "the settled acknowledgement reported another episode"
  fx_env "$dir" "$ROOT/bin/fm-procevent.sh" reconcile >/dev/null || fail "settled reconcile failed"
  [ ! -s "$state/.wake-queue" ] || fail "rows returned after the settled acknowledgement: $(cat "$state/.wake-queue")"
  grep -E '^acked:' "$state/.watcher-down" >/dev/null \
    || fail "the recovery episode did not settle: $(cat "$state/.watcher-down")"
  # The mirrored reply bytes are the one remaining legitimate wake.
  fx_watch_until_wake "$dir" 'ios.status'
  assert_no_grep 'rearm-resurface' "$dir/watch.out" "the settled home announced recovery again"
  fx_drain "$dir"
  fx_ack "$dir" "$(awk -F '\t' '$2 ~ /^[0-9]+$/ && $2 > max { max=$2 } END { print max+0 }' "$dir/drain.out")"
  # A real downtime with a waiting row is still announced after the fix.
  append_wake "$state" check inbox:n2 'check: captain inbox note n2'
  fx_watch_until_wake "$dir" 'check: rearm-resurface'
  assert_grep "$(printf '\tcheck\tinbox:n2\t')" "$state/.wake-queue" "the later waiting row was lost"
  pass "a superseded remote capture settles recovery while a real newer episode survives"
}

test_handling_successor_rechecks_startup_episode acked
test_handling_successor_rechecks_startup_episode handling
test_handling_successor_surfaces_startup_pending_episode
test_handling_successor_does_not_go_blind
test_handling_successor_resurfaces_a_row_appended_during_startup
test_superseded_remote_capture_does_not_hold_recovery_open
test_unacknowledged_recovery_is_announced_once_per_generation
