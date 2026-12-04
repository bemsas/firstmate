#!/usr/bin/env bash
# tests/fm-wake-drain-presentation-nowait.test.sh - executable regression that
# the wake drain never waits for a status-presentation lock another live
# process holds: it skips status presentation at once, keeps the wake row and
# its acknowledgement request, and the next drain presents the skipped status.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"
TMP_ROOT=$(fm_test_tmproot fm-wake-drain-presentation-nowait-tests)

# Keep the supervision-host BRANCH OUTCOMES section out of these drains on
# every primary instead of reading the code root's config.
mkdir -p "$TMP_ROOT/config"
: > "$TMP_ROOT/config/supervision-host-off"
export FM_CONFIG_OVERRIDE="$TMP_ROOT/config"
# A long deadline makes any wait on the held lock dwarf ordinary drain cost,
# so the timing check compares against an uncontended baseline drain instead
# of an absolute bound that a slow or loaded host could exceed.
LOCK_DEADLINE=30
export FM_STATUS_PRESENTATION_LOCK_TIMEOUT=$LOCK_DEADLINE

HOLDER=

stop_holder() {
  [ -n "$HOLDER" ] || return 0
  kill "$HOLDER" 2>/dev/null || true
  wait "$HOLDER" 2>/dev/null || true
  HOLDER=
}

trap 'stop_holder; fm_test_cleanup' EXIT

hold_lock() {  # <state> <lockdir> <ready-file>
  FM_STATE_OVERRIDE="$1" bash -c '
    . "$1"
    fm_lock_acquire_wait "$2"
    printf "ready\n" > "$3"
    exec sleep 60
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$2" "$3" &
  HOLDER=$!
  local i=0
  while [ "$i" -lt 100 ] && [ ! -s "$3" ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$3" ] || fail "lock holder never acquired $2"
}

elapsed_ms_since() {  # <start-ms>
  printf '%s\n' $(( $(fm_test_now_ms) - $1 ))
}

fm_test_now_ms() {
  local now
  now=${EPOCHREALTIME:-}
  if [ -n "$now" ]; then
    printf '%s\n' $(( ${now%.*} * 1000 + 10#$(printf '%.3s' "${now#*.}") ))
  else
    printf '%s\n' $(( $(date +%s) * 1000 ))
  fi
}

seed_case() {  # <name> -> case dir with one queued status wake
  local dir
  dir=$(make_case "$1")
  printf 'needs-decision [key=fixture]: presentation stays retriable\n' > "$dir/state/task.status"
  append_wake "$dir/state" signal task.status "signal: $dir/state/task.status" \
    || fail "could not seed the wake for $1"
  printf '%s\n' "$dir"
}

test_held_presentation_lock_skips_without_waiting() {
  local dir state out err start elapsed baseline count base
  base=$(seed_case uncontended-baseline)
  start=$(fm_test_now_ms)
  FM_STATE_OVERRIDE="$base/state" "$DRAIN" > "$base/drain.out" 2> "$base/drain.err" \
    || fail "uncontended baseline drain failed: $(cat "$base/drain.err")"
  baseline=$(elapsed_ms_since "$start")

  dir=$(seed_case held-presentation-lock)
  state="$dir/state"
  out="$dir/drain.out"
  err="$dir/drain.err"
  hold_lock "$state" "$state/.status-presentation-lock" "$dir/holder.ready"

  start=$(fm_test_now_ms)
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$err" \
    || fail "drain failed while the presentation lock was held: $(cat "$err")"
  elapsed=$(elapsed_ms_since "$start")
  # An uncontended drain does strictly more work (it presents the status), so
  # a contended drain that skips at once stays near the baseline, while any
  # wait on the held lock adds the whole ${LOCK_DEADLINE}s deadline.
  [ "$elapsed" -lt $((baseline + LOCK_DEADLINE * 1000 / 2)) ] \
    || fail "held presentation lock delayed the drain: ${elapsed}ms against an uncontended ${baseline}ms"

  count=$(grep -Fc "STATUS PRESENTATION SKIPPED: lock remains held by live pid $HOLDER; retry on the next drain." "$out" || true)
  [ "$count" -eq 1 ] || fail "drain did not print exactly one skip line naming the holder: $(cat "$out")"
  grep "$(printf '\tsignal\t')" "$out" >/dev/null \
    || fail "skipped presentation dropped the durable wake row"
  grep -F 'WAKE_ACK_REQUIRED:' "$err" >/dev/null \
    || fail "skipped presentation dropped the acknowledgement request"
  if grep -F 'presentation stays retriable' "$out" >/dev/null; then
    fail "drain presented status content without holding the presentation lock"
  fi
  grep "$(printf '\tsignal\t')" "$state/.wake-queue" >/dev/null \
    || fail "skipped presentation changed the durable wake queue"

  stop_holder
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/retry.out" 2> "$dir/retry.err" \
    || fail "retry drain failed"
  grep -F 'presentation stays retriable' "$dir/retry.out" >/dev/null \
    || fail "the next drain did not present the skipped status: $(cat "$dir/retry.out")"
  pass "held presentation lock skips status presentation at once and stays retriable"
}

fm_test_run test_held_presentation_lock_skips_without_waiting
