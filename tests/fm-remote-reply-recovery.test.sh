#!/usr/bin/env bash
# Recovery regressions through the native process-event runner and reply adapter.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-remote-job-lib.sh
. "$ROOT/bin/fm-remote-job-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-remote-reply-recovery)
FAKEBIN=$(fm_fakebin "$TMP_ROOT/fake")
ADAPTER="$ROOT/bin/fm-procevent-remote-reply.sh"
RUNNER="$ROOT/bin/fm-procevent.sh"

cleanup() {
  if [ -f "$TMP_ROOT/remote-jobs/worker.pid" ]; then
    local worker_pid
    worker_pid=$(cat "$TMP_ROOT/remote-jobs/worker.pid")
    fm_remote_job_stop_worker_tree "$worker_pid" || true
  fi
  fm_test_cleanup
}
trap cleanup EXIT

write_route() { # <parent> <remote>
  printf -- '- ios - iOS delivery (host: remote-mac; root: %s; home: %s; scope: iOS work; projects: alpha; added 2026-08-02)\n' \
    "$ROOT" "$2" > "$1/data/secondmates.md"
}

cat > "$FAKEBIN/fake-ssh" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    --) shift; break ;;
    *) exit 90 ;;
  esac
done
if [ -n "${FM_REMOTE_REPLY_POLL_LOG:-}" ]; then
  printf 'x\n' >> "$FM_REMOTE_REPLY_POLL_LOG"
fi
host=$1
entry=$2
shift 2
[ "$host" = remote-mac ] || exit 91
[ "$entry" = fm-remote-entrypoint.sh ] || exit 92
exec "$FM_FAKE_REMOTE_ENTRYPOINT" "$@"
SH
chmod +x "$FAKEBIN/fake-ssh"

remote_env() {
  FM_HOME="$PARENT" \
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_PROCEVENT_CLAIM_ROOT="$CLAIMS" \
  FM_SSH_BIN="$FAKEBIN/fake-ssh" \
  FM_FAKE_REMOTE_ENTRYPOINT="$ROOT/bin/fm-remote-entrypoint.sh" \
  FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux \
  FM_REMOTE_JOB_STATE_ROOT="$TMP_ROOT/remote-jobs" \
  FM_REMOTE_REPLY_WAIT_SECONDS="${FM_REMOTE_REPLY_WAIT_SECONDS:-10}" \
  "$@"
}

wait_for() {
  local path=$1 attempts=${2:-100} i
  for i in $(seq 1 "$attempts"); do
    [ -e "$path" ] && return 0
    sleep 0.05
  done
  return 1
}

stop_reply_listener() {
  local pid _
  pid=$(sed -n '2p' "$CLAIMS/$SID.claim" 2>/dev/null || true)
  case "$pid" in ''|*[!0-9]*) return 0 ;; esac
  kill -TERM -- -"$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
  for _ in $(seq 1 80); do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.05
  done
  return 1
}

sha256_file() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

write_result() { # <status> <payload-file> <destination>
  local empty to to_hash bytes
  empty=$(sha256_file /dev/null)
  bytes=$(LC_ALL=C wc -c < "$2" | tr -d ' ')
  to=$bytes
  to_hash=$(sha256_file "$2")
  [ "$1" = delta ] || { to=0; to_hash=$empty; }
  {
    printf 'schema=fm-remote-delta.v1\nstatus=%s\npath=state/parent-replies.status\n' "$1"
    printf 'from_offset=0\nto_offset=%s\nfrom_prefix_sha256=%s\nto_prefix_sha256=%s\n' "$to" "$empty" "$to_hash"
    printf 'payload_sha256=%s\npayload_bytes=%s\nreason=leak-check\n\n' "$(sha256_file "$2")" "$bytes"
    cat "$2"
  } > "$3"
}

test_superseded_capture_on_configured_route() (
  # A delta is superseded only when the cursor is strictly past it and every line
  # it carries already reached the parent stream. Anything else stays refused.
  SUPER_HOME="$TMP_ROOT/superseded-home"
  mkdir -p "$SUPER_HOME/data" "$SUPER_HOME/state/remote-replies" "$SUPER_HOME/state/procevent-inbox"
  write_route "$SUPER_HOME" "$TMP_ROOT/superseded-remote"
  printf 'done: mirrored reply\n' > "$SUPER_HOME/payload"
  SUPER_RESULT="$SUPER_HOME/state/procevent-inbox/remote-reply-ios.1.result"
  write_result delta "$SUPER_HOME/payload" "$SUPER_RESULT"
  SUPER_END=$(LC_ALL=C wc -c < "$SUPER_HOME/payload" | tr -d ' ')
  super_env() {
    FM_HOME="$SUPER_HOME" FM_ROOT_OVERRIDE="$ROOT" "$@"
  }
  super_cursor() { # <offset>
    printf 'schema=fm-remote-reply-cursor.v1\noffset=%s\nprefix_sha256=%064d\n' "$1" 0 \
      > "$SUPER_HOME/state/remote-replies/ios.cursor"
  }
  super_silent() {
    super_env "$ADAPTER" silent "$SUPER_RESULT" >/dev/null 2>&1
  }
  super_refused() { # <label>
    ! super_silent || fail "$1 was classified superseded"
    if super_env "$ADAPTER" ingest ios "$SUPER_RESULT" > "$SUPER_HOME/ingest.out" 2>&1; then
      fail "$1 was ingested"
    fi
    assert_grep 'does not continue the current cursor' "$SUPER_HOME/ingest.out" "$1 failed for another reason"
  }
  super_cursor "$((SUPER_END + 5))"
  : > "$SUPER_HOME/state/.remote-reply-mirrored-ios"
  super_refused "a delta with an unmirrored line"
  cp "$SUPER_HOME/payload" "$SUPER_HOME/state/.remote-reply-mirrored-ios"
  super_silent || fail "a superseded delta was not classified silent"
  out=$(super_env "$ADAPTER" ingest ios "$SUPER_RESULT") || fail "a superseded delta was refused"
  assert_contains "$out" "superseded: ios appended=0 offset=$((SUPER_END + 5))" \
    "a superseded delta did not report the unchanged cursor"
  assert_grep "offset=$((SUPER_END + 5))" "$SUPER_HOME/state/remote-replies/ios.cursor" \
    "a superseded delta moved the cursor"
  [ ! -s "$SUPER_HOME/state/ios.status" ] || fail "a superseded delta appended to the parent stream"
  # Silent and ingest must both reject incomplete headers and impossible ranges.
  for corruption in header range; do
    write_result delta "$SUPER_HOME/payload" "$SUPER_RESULT"
    if [ "$corruption" = header ]; then
      sed 's/^from_offset=.*/from_offset=CORRUPT/' "$SUPER_RESULT" > "$SUPER_HOME/corrupt"
    else
      sed 's/^from_offset=.*/from_offset=500/' "$SUPER_RESULT" > "$SUPER_HOME/corrupt"
    fi
    mv "$SUPER_HOME/corrupt" "$SUPER_RESULT"
    ! super_silent || fail "$corruption capture was silently superseded"
    ! super_env "$ADAPTER" ingest ios "$SUPER_RESULT" > "$SUPER_HOME/ingest.out" 2>&1 || fail "$corruption capture was ingested"
  done
  write_result delta "$SUPER_HOME/payload" "$SUPER_RESULT"
  # A superseded capture must not recreate a source retired by a later event.
  printf "remote-reply\n" > "$SUPER_HOME/state/procevent-inbox/remote-reply-ios.1.adapter"
  out=$(super_env "$ADAPTER" handle ios 1 "$SUPER_RESULT") || fail "superseded handle failed"
  [ ! -e "$SUPER_HOME/state/procevent/remote-reply-ios.source" ] || fail "superseded handle rearmed a retired source"
  assert_present "$SUPER_HOME/state/procevent-inbox/remote-reply-ios.1.handled" "superseded capture not handled"
  cp "$SUPER_RESULT" "$SUPER_HOME/state/procevent-inbox/remote-reply-ios.2.result"
  printf "remote-reply\n" > "$SUPER_HOME/state/procevent-inbox/remote-reply-ios.2.adapter"
  printf 'result_sha256=%s\n' "$(sha256_file "$SUPER_RESULT")" > "$SUPER_HOME/state/remote-replies/ios.2.ingested"
  super_env "$ADAPTER" handle ios 2 "$SUPER_HOME/state/procevent-inbox/remote-reply-ios.2.result" >/dev/null || fail "receipted superseded handle failed"
  [ ! -e "$SUPER_HOME/state/procevent/remote-reply-ios.source" ] || fail "receipted superseded handle rearmed a retired source"
  assert_present "$SUPER_HOME/state/procevent-inbox/remote-reply-ios.2.handled" "receipted superseded capture not handled"

  super_cursor "$((SUPER_END - 1))"
  super_refused "a delta that overlaps the cursor"
  super_cursor "$SUPER_END"
  ! super_silent || fail "a delta ending at the cursor was silenced before its re-arm"
  super_cursor "$((SUPER_END + 5))"
  printf 'x' >> "$SUPER_RESULT"
  ! super_silent || fail "a delta that fails its payload digest was silenced"
  write_result delta "$SUPER_HOME/payload" "$SUPER_RESULT"
  mv "$SUPER_HOME/state/remote-replies/ios.cursor" "$SUPER_HOME/retired.cursor"
  ! super_silent || fail "a delta with no cursor was silenced"
  pass "only a fully mirrored delta behind the cursor is superseded"
)

test_ingest_staging_failure() (
  local_home="$TMP_ROOT/ingest-staging-home"
  inbox="$local_home/state/procevent-inbox"
  mkdir -p "$local_home/data" "$local_home/state/remote-replies" "$inbox"
  write_route "$local_home" "$TMP_ROOT/ingest-staging-remote"
  result="$inbox/remote-reply-ios.1.result"
  printf 'working: staging failure fixture\n' > "$local_home/payload"
  write_result delta "$local_home/payload" "$result"
  printf 'remote-reply\n' > "${result%.result}.adapter"
  real_mktemp=$(command -v mktemp)
  cat > "$FAKEBIN/mktemp" <<SH
#!/usr/bin/env bash
case "\${*: -1}" in */fm-remote-reply-ingest.*) exit 1 ;; esac
exec "$real_mktemp" "\$@"
SH
  chmod +x "$FAKEBIN/mktemp"
  if PATH="$FAKEBIN:$PATH" FM_HOME="$local_home" FM_ROOT_OVERRIDE="$ROOT" \
    "$ADAPTER" handle ios 1 "$result" >/dev/null 2>&1; then
    fail "ingest succeeded without a staging directory"
  fi
  grep -Fxq 'kind=local-staging' "$local_home/state/remote-replies/ios.last-failure" \
    || fail "mktemp ingest failure was not classified as local-staging"
  assert_absent "${result%.result}.handled" "failed staging acknowledged the capture"
  printf 'invalid payload\n' >> "$result"
  if FM_HOME="$local_home" FM_ROOT_OVERRIDE="$ROOT" "$ADAPTER" handle ios 1 "$result" >/dev/null 2>&1; then
    fail "corrupt payload was accepted"
  fi
  grep -Fxq 'kind=malformed' "$local_home/state/remote-replies/ios.last-failure" \
    || fail "invalid payload was not classified as malformed"
  write_result delta "$local_home/payload" "$result"
  mkdir "$local_home/state/ios.status"
  if FM_HOME="$local_home" FM_ROOT_OVERRIDE="$ROOT" \
    "$ADAPTER" handle ios 1 "$result" >/dev/null 2>&1; then
    fail "ingest succeeded with a directory in place of the status log"
  fi
  grep -Fxq 'kind=local-staging' "$local_home/state/remote-replies/ios.last-failure" \
    || fail "unsafe local status log was not classified as local-staging"
  assert_absent "${result%.result}.handled" "unsafe local status log acknowledged the capture"
  pass "ingest distinguishes local storage failures from malformed payload"
)

test_unconfigured_route_requires_local_supersession_proof() (
  home="$TMP_ROOT/unconfigured-route"
  inbox="$home/state/procevent-inbox"
  cursor="$home/state/remote-replies/ios.cursor"
  record="$home/state/.remote-reply-mirrored-ios"
  sid=remote-reply-ios
  result="$inbox/$sid.1.result"
  mkdir -p "$home/data" "$home/state/remote-replies" "$inbox"
  printf 'working: already mirrored fixture\n' > "$home/payload"
  write_result delta "$home/payload" "$result"
  printf 'remote-reply\n' > "${result%.result}.adapter"
  printf 'result_sha256=%s\n' "$(sha256_file "$result")" > "$home/state/remote-replies/ios.1.ingested"
  end=$(LC_ALL=C wc -c < "$home/payload" | tr -d ' ')
  printf 'schema=fm-remote-reply-cursor.v1\noffset=%s\nprefix_sha256=%064d\n' "$((end + 1))" 0 > "$cursor"
  cp "$cursor" "$home/before-cursor"

  reply() { FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$ADAPTER" "$@"; }

  if reply handle ios 1 "$result" > "$home/refusal" 2>&1; then
    fail "manual handling accepted an unconfigured capture without mirrored lines"
  fi
  assert_grep 'ios is not a configured remote route' "$home/refusal" "unproven capture did not hit the route check"
  assert_absent "${result%.result}.handled" "refused capture was acknowledged"
  cp "$home/payload" "$record"
  if reply autohandle "$sid" 1 "$result" > "$home/refusal" 2>&1; then
    fail "automatic handling accepted an unconfigured route"
  fi
  assert_grep 'ios is not a configured remote route' "$home/refusal" "automatic handling did not hit the route check"
  assert_absent "${result%.result}.handled" "automatic handling acknowledged the capture"
  reply handle ios 1 "$result" > "$home/manual" || fail "manual handling refused a proven superseded capture"
  assert_present "${result%.result}.handled" "proven superseded capture was not acknowledged"
  assert_absent "$home/state/procevent/$sid.source" "acknowledgement re-armed the unconfigured route"
  assert_absent "$home/state/ios.status" "acknowledgement wrote to the status stream"
  cmp -s "$cursor" "$home/before-cursor" || fail "acknowledgement changed the cursor"
  cmp -s "$record" "$home/payload" || fail "acknowledgement changed the mirrored-source record"
  pass "manual acknowledgement requires local supersession proof when the route is unconfigured"
)
resume_fixture() {
  local root="$TMP_ROOT/$1"
  PARENT="$root/parent"
  REMOTE="$root/remote"
  CLAIMS="$root/claims"
  SID=remote-reply-ios
  mkdir -p "$PARENT/data" "$PARENT/state/procevent-inbox" "$REMOTE/state" "$CLAIMS"
  chmod 700 "$PARENT/state/procevent-inbox" "$CLAIMS"
  write_route "$PARENT" "$REMOTE"
  export FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=1 FM_REMOTE_REPLY_WAIT_SECONDS=1
  fm_test_track_procevent_home "$PARENT" "$CLAIMS"
  remote_env "$ADAPTER" arm ios >/dev/null || fail "could not arm resume fixture"
}

test_clipped_capture_repoll() (
  resume_fixture clipped
  inbox="$PARENT/state/procevent-inbox"
  printf 'working: clipped capture eventually mirrors\n' > "$REMOTE/state/parent-replies.status"
  FM_PROCEVENT_MAX_OUTPUT_BYTES=256 remote_env "$RUNNER" start "$SID" \
    > "$PARENT/first.out" 2>&1 || fail "clipped dispatch failed"
  assert_grep "truncated: $SID" "$PARENT/first.out" "fixture did not clip the capture"
  assert_present "$inbox/$SID.1.result" "clipped capture was lost"
  assert_absent "$inbox/$SID.1.handled" "clipped capture was acknowledged"
  remote_env "$RUNNER" start "$SID" > "$PARENT/retry.out" 2>&1 &
  if ! wait_for "$inbox/$SID.2.handled" 300; then
    cat "$PARENT/retry.out" >&2
    fail "clipped capture blocked the poll after the limit was restored"
  fi
  assert_grep 'working: clipped capture eventually mirrors' "$PARENT/state/ios.status" \
    "new polling did not resume from the committed cursor"
  assert_present "$inbox/$SID.1.result" "new polling removed the incomplete capture"
  pass "clipped captures remain available for diagnosis while polling resumes"
)

test_reconcile_resume_wake_order() (
  resume_fixture resume-wake
  inbox="$PARENT/state/procevent-inbox"
  queue="$PARENT/state/.wake-queue"
  printf 'working: captured before automatic handling\n' > "$REMOTE/state/parent-replies.status"
  remote_env "$ADAPTER" source ios > "$inbox/$SID.1.result" || fail "could not stage interrupted capture"
  printf 'remote-reply\n' > "$inbox/$SID.1.adapter"
  remote_env "$RUNNER" reconcile >/dev/null || fail "recovery dispatch did not start"
  wait_for "$inbox/$SID.1.handled" 300 || fail "reconcile did not recover the saved capture"
  if [ -f "$queue" ]; then
    assert_no_grep "procevent remote-reply $SID 1" "$queue" "reconcile woke the handler before successful native recovery"
  fi
  stop_reply_listener || fail "could not close the recovered listener"
  printf 'working: resume still fails\n' >> "$REMOTE/state/parent-replies.status"
  remote_env "$ADAPTER" source ios > "$inbox/$SID.2.result" || fail "could not stage failing capture"
  printf 'remote-reply\n' > "$inbox/$SID.2.adapter"
  mv "$PARENT/state/ios.status" "$PARENT/ios.before"
  mkdir "$PARENT/state/ios.status"
  remote_env "$RUNNER" reconcile >/dev/null || fail "failing retry dispatch did not start"
  for _ in $(seq 1 300); do
    grep -Fq "procevent remote-reply $SID 2" "$queue" 2>/dev/null && break
    sleep 0.05
  done
  assert_grep "procevent remote-reply $SID 2" "$queue" "failed native recovery lost the fallback wake"
  assert_absent "$inbox/$SID.2.handled" "failed native recovery acknowledged the capture"
  pass "reconcile tries native recovery before publishing its fallback wake"
)

test_reconcile_wakes_without_a_dispatch() (
  resume_fixture resume-no-dispatch
  inbox="$PARENT/state/procevent-inbox"
  printf 'working: runner claim cannot be recovered\n' > "$REMOTE/state/parent-replies.status"
  remote_env "$ADAPTER" source ios > "$inbox/$SID.1.result" || fail "could not stage deferred capture"
  printf 'remote-reply\n' > "$inbox/$SID.1.adapter"
  mkdir "$CLAIMS/$SID.claim" || fail "could not create the unreadable claim fixture"
  out=$(remote_env "$RUNNER" reconcile) || fail "reconcile failed on the unreadable claim"
  assert_contains "$out" "published=1 started=0 stopped=0 uncertain=1" "blocked dispatch did not publish its fallback"
  assert_grep "procevent remote-reply $SID 1" "$PARENT/state/.wake-queue" "blocked dispatch lost the fallback wake"
  assert_absent "$inbox/$SID.1.handled" "blocked dispatch handled the capture"
  pass "reconcile publishes a fallback wake when a claim prevents dispatch"
)

test_terminal_retirement_after_manual_ack() (
  resume_fixture "manual-terminal-$1"
  inbox="$PARENT/state/procevent-inbox"
  registration="$PARENT/state/procevent/$SID.source"
  printf 'working: initial committed line\n' > "$REMOTE/state/parent-replies.status"
  remote_env "$ADAPTER" source ios > "$inbox/$SID.1.result" || fail "could not stage initial delta"
  printf 'remote-reply\n' > "$inbox/$SID.1.adapter"
  remote_env "$ADAPTER" handle ios 1 "$inbox/$SID.1.result" >/dev/null || fail "could not commit initial delta"
  mv "$PARENT/state/ios.status" "$PARENT/ios.before"
  mkdir "$PARENT/state/ios.status"
  printf 'short log\n' > "$REMOTE/state/parent-replies.status"
  remote_env "$RUNNER" start "$SID" >/dev/null 2>&1 || fail "failed escalation dispatch failed"
  result="$inbox/$SID.2.result"
  assert_present "$result" "failed escalation lost the terminal capture"
  assert_absent "${result%.result}.handled" "failed escalation acknowledged the terminal capture"
  assert_present "$registration" "failed escalation retired the registration"
  rmdir "$PARENT/state/ios.status"
  mv "$PARENT/ios.before" "$PARENT/state/ios.status"
  rc=0
  remote_env "$ADAPTER" handle ios 2 "$result" >/dev/null || rc=$?
  [ "$rc" -eq 3 ] || fail "manual terminal escalation returned $rc"
  assert_present "${result%.result}.handled" "manual escalation did not acknowledge the terminal capture"
  if [ "$1" = replacement ]; then
    mv "$registration" "$PARENT/old-source"
    remote_env "$ADAPTER" arm ios >/dev/null || fail "could not replace terminal registration"
    printf 'working: initial committed line\nworking: replacement poll\n' > "$REMOTE/state/parent-replies.status"
    remote_env "$RUNNER" start "$SID" > "$PARENT/retry.out" 2>&1 &
    if ! wait_for "$inbox/$SID.3.handled" 300; then
      cat "$PARENT/retry.out" >&2
      fail "old terminal capture blocked the replacement poll"
    fi
    assert_present "$registration" "old terminal capture retired the replacement"
    assert_grep 'working: replacement poll' "$PARENT/state/ios.status" "replacement did not mirror"
  else
    FM_REMOTE_REPLY_POLL_LOG="$PARENT/polls" \
      remote_env "$RUNNER" start "$SID" > "$PARENT/retry.out" 2>&1 || fail "retirement dispatch failed"
    assert_absent "$PARENT/polls" "acknowledged terminal capture polled again before retirement"
    assert_absent "$registration" "acknowledged terminal capture left the original source registered"
  fi
  [ "$(grep -cF 'blocked [key=remote-reply-continuity-ios]' "$PARENT/state/ios.status")" -eq 1 ] \
    || fail "terminal recovery duplicated the escalation"
  pass "terminal retirement after manual acknowledgement protects the $1 registration"
)

test_receipted_unsafe_acknowledgement() (
  resume_fixture unsafe-ack
  inbox="$PARENT/state/procevent-inbox"
  printf 'working: committed line\n' > "$REMOTE/state/parent-replies.status"
  remote_env "$ADAPTER" source ios > "$inbox/$SID.1.result" || fail "could not stage initial delta"
  printf 'remote-reply\n' > "$inbox/$SID.1.adapter"
  remote_env "$ADAPTER" handle ios 1 "$inbox/$SID.1.result" >/dev/null || fail "could not commit initial delta"
  rm -f "$inbox/$SID.1.handled"
  ln -s "$PARENT/missing" "$inbox/$SID.1.handled"
  printf 'working: second line\n' >> "$REMOTE/state/parent-replies.status"
  remote_env "$RUNNER" start "$SID" > "$PARENT/retry.out" 2>&1 &
  wait_for "$inbox/$SID.2.handled" 300 || fail "unsafe acknowledgement prevented the next poll"
  assert_grep "procevent remote-reply $SID 1" "$PARENT/state/.wake-queue" \
    "unsafe acknowledgement lost the fallback wake while fresh polling continued"
  pass "unsafe acknowledgement preserves fallback and allows the next poll"
)

test_terminal_retirement_original() {
  test_terminal_retirement_after_manual_ack original
}

test_terminal_retirement_replacement() {
  test_terminal_retirement_after_manual_ack replacement
}

fm_test_run \
  test_superseded_capture_on_configured_route \
  test_ingest_staging_failure \
  test_unconfigured_route_requires_local_supersession_proof \
  test_clipped_capture_repoll \
  test_reconcile_resume_wake_order \
  test_reconcile_wakes_without_a_dispatch \
  test_terminal_retirement_original \
  test_terminal_retirement_replacement \
  test_receipted_unsafe_acknowledgement
