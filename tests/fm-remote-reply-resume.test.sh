#!/usr/bin/env bash
# End-to-end regression for native remote-reply capture preservation, bounded
# oldest-generation resume before fresh polling, commit-boundary idempotence,
# route/capture isolation, and terminal continuity-break handling.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-remote-reply-resume)
ADAPTER="$ROOT/bin/fm-procevent-remote-reply.sh"
RUNNER="$ROOT/bin/fm-procevent.sh"
REAL_BASH=$(command -v bash)

sha256_file() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    fail "no SHA-256 tool is available"
  fi
}

file_identity() {
  (
    export FM_STATE_OVERRIDE="$TMP_ROOT"
    # shellcheck source=bin/fm-pr-lib.sh
    . "$ROOT/bin/fm-pr-lib.sh"
    fm_pr_file_identity "$1"
  )
}

count_and_claim_clear() { # <pattern> <counts-file> <expected-count> <claim-path>
  [ "$(count_matches "$1" "$2")" -eq "$3" ] && [ ! -e "$4" ]
}

file_and_claim_clear() { # <file> <claim-path>
  [ -f "$1" ] && [ ! -e "$2" ]
}

two_files_and_claim_clear() { # <file1> <file2> <claim-path>
  [ -f "$1" ] && [ -f "$2" ] && [ ! -e "$3" ]
}

wait_for_condition() { # <iterations> <description> <command...>
  local tries=$1 desc=$2 i=0
  shift 2
  while [ "$i" -lt "$tries" ]; do
    if "$@"; then
      return 0
    fi
    sleep 0.05
    i=$((i + 1))
  done
  fail "timed out waiting for: $desc"
}

count_matches() { # <pattern> <file>
  [ -f "$2" ] || { printf '0\n'; return 0; }
  grep -c "$1" "$2" 2>/dev/null || true
}

build_world() { # <name> <route>...
  local name=$1 world id remote n hash
  shift
  world="$TMP_ROOT/$name"
  mkdir -p "$world/main/data" "$world/main/state/procevent-inbox" \
    "$world/main/state/remote-replies" "$world/claims" "$world/tmp"
  chmod 700 "$world/main/state" "$world/main/state/procevent-inbox" \
    "$world/main/state/remote-replies" "$world/claims"
  fm_test_track_procevent_home "$world/main" "$world/claims"

  cat > "$world/ssh" <<SH
#!$REAL_BASH
set -euo pipefail
while [ "\${1-}" = -o ]; do shift 2; done
[ "\${1-}" = -- ] && [ "\${2-}" = synthetic-vm ] && [ "\${3-}" = fm-remote-entrypoint.sh ] && [ "\${4-}" = 1 ]
home=\$(printf '%s' "\$6" | base64 -d)
route=\${home##*/}
[ -d "\$LAB_WORLD/\$route" ] || exit 91
mapfile -d '' -t argv < <(printf '%s' "\$7" | base64 -d)
case "\${argv[0]}" in
  fm-remote-delta-read.sh)
    printf '%s poll\n' "\$route" >> "\$LAB_WORLD/counts"
    rc=0
    FM_HOME="\$home" "\$LAB_REAL/bin/\${argv[0]}" "\${argv[@]:1}" || rc=\$?
    [ "\$rc" -ne 75 ] || rc=70
    exit "\$rc"
    ;;
  fm-remote-file.sh)
    [ "\${argv[1]}" = get ]
    printf '%s get\n' "\$route" >> "\$LAB_WORLD/counts"
    if [ -f "\$LAB_WORLD/fail-get-255-\$route" ]; then
      printf 'synthetic transport reset on %s\n' "\${argv[2]}" >&2
      exit 255
    fi
    if [ -f "\$LAB_WORLD/fail-get-refuse-\$route" ]; then
      printf 'error: remote document not found: %s\n' "\${argv[2]}" >&2
      exit 1
    fi
    FM_HOME="\$home" exec "\$LAB_REAL/bin/\${argv[0]}" "\${argv[@]:1}"
    ;;
  *)
    exit 92
    ;;
esac
SH
  chmod +x "$world/ssh"

  for id in "$@"; do
    remote="$world/$id"
    mkdir -p "$remote/state" "$remote/data/reply"
    printf -- '- %s - test route (host: synthetic-vm; root: %s; home: %s; scope: tests; projects: lab; added 2026-11-26)\n' \
      "$id" "$ROOT" "$remote" >> "$world/main/data/secondmates.md"
    printf 'working: existing prefix for %s\n' "$id" > "$remote/state/parent-replies.status"
    printf 'working: existing prefix for %s\n' "$id" > "$world/main/state/$id.status"
    n=$(LC_ALL=C wc -c < "$remote/state/parent-replies.status" | tr -d ' ')
    hash=$(sha256_file "$remote/state/parent-replies.status")
    printf 'schema=fm-remote-reply-cursor.v1\noffset=%s\nprefix_sha256=%s\n' "$n" "$hash" \
      > "$world/main/state/remote-replies/$id.cursor"
    printf '# Synthetic report for %s\n' "$id" > "$remote/data/reply/offered.md"
    world_env "$world" "$ADAPTER" arm "$id" >/dev/null
  done
  printf '%s\n' "$world"
}

world_env() { # <world> <cmd...>
  local world=$1
  shift
  FM_HOME="$world/main" \
  FM_STATE_OVERRIDE="$world/main/state" \
  FM_DATA_OVERRIDE="$world/main/data" \
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_PROCEVENT_CLAIM_ROOT="$world/claims" \
  FM_SSH_BIN="$world/ssh" \
  LAB_WORLD="$world" \
  LAB_REAL="$ROOT" \
  TMPDIR="$world/tmp" \
  FM_REMOTE_REPLY_WAIT_SECONDS=1 \
  FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=1 \
  "$@"
}

wait_claim_released() { # <world> <sid>
  local world=$1 sid=$2
  wait_for_condition 120 "claim release for $sid" test ! -e "$world/claims/$sid.claim"
}

make_delta_capture() { # <world> <route> <seq> <from_offset> <from_hash> <to_offset> <to_hash> <payload_file>
  local world=$1 route=$2 seq=$3 from=$4 from_hash=$5 to=$6 to_hash=$7 payload_file=$8
  local sid="remote-reply-$route" inbox="$world/main/state/procevent-inbox"
  local bytes phash result="$inbox/$sid.$seq.result"
  bytes=$(LC_ALL=C wc -c < "$payload_file" | tr -d ' ')
  phash=$(sha256_file "$payload_file")
  {
    printf 'schema=fm-remote-delta.v1\n'
    printf 'status=delta\n'
    printf 'path=state/parent-replies.status\n'
    printf 'from_offset=%s\n' "$from"
    printf 'to_offset=%s\n' "$to"
    printf 'from_prefix_sha256=%s\n' "$from_hash"
    printf 'to_prefix_sha256=%s\n' "$to_hash"
    printf 'payload_sha256=%s\n' "$phash"
    printf 'payload_bytes=%s\n' "$bytes"
    printf 'reason=ok\n\n'
    cat "$payload_file"
  } > "$result"
  chmod 600 "$result"
  printf 'remote-reply\n' > "$inbox/$sid.$seq.adapter"
  chmod 600 "$inbox/$sid.$seq.adapter"
  printf '%s\n' "$result"
}

test_ssh255_preserves_registration_bounded_retry_heals_and_healthy_control() {
  local world state inbox sid result report digest polls_before calls reg_id_before reg_id_after
  world=$(build_world ssh255 affected healthy)
  state="$world/main/state"
  inbox="$state/procevent-inbox"
  sid='remote-reply-affected'
  result="$inbox/$sid.1.result"
  report=data/reply/offered.md

  cp "$state/affected.status" "$world/status-before"
  cp "$state/remote-replies/affected.cursor" "$world/cursor-before"
  printf 'done: synthetic delivery report=%s\n' "$report" >> "$world/affected/state/parent-replies.status"
  printf 'done: healthy delivery report=%s\n' "$report" >> "$world/healthy/state/parent-replies.status"
  : > "$world/fail-get-255-affected"

  world_env "$world" "$RUNNER" start "$sid" > "$world/fail.out" 2>&1
  assert_contains "$(cat "$world/fail.out")" "not-autohandled: $sid" \
    "initial SSH 255 failure did not report not-autohandled"
  assert_present "$state/procevent/$sid.source" \
    "recoverable SSH 255 retired the remote-reply registration"
  assert_present "$result" "recoverable SSH 255 lost the captured result"
  [ "$(cat "${result%.result}.adapter")" = remote-reply ] \
    || fail "captured result lost its native adapter sidecar"
  cmp -s "$world/status-before" "$state/affected.status" \
    || fail "failed SSH 255 fetch modified parent status"
  cmp -s "$world/cursor-before" "$state/remote-replies/affected.cursor" \
    || fail "failed SSH 255 fetch advanced cursor"
  assert_absent "${result%.result}.handled" "failed SSH 255 fetch marked capture handled"
  assert_absent "$state/remote-replies/affected.1.ingested" "failed SSH 255 fetch wrote ingestion receipt"
  assert_absent "$world/main/data/remote-secondmates/affected/$report" "failed SSH 255 fetch left cached document"
  assert_present "$state/remote-replies/affected.last-failure" \
    "failed SSH 255 fetch did not write bounded failure projection"
  grep -Fqx 'kind=transport' "$state/remote-replies/affected.last-failure" \
    || fail "failure projection did not classify SSH 255 as transport"
  grep -Fqx 'sequence=1' "$state/remote-replies/affected.last-failure" \
    || fail "failure projection did not record sequence 1"
  assert_no_grep 'offered.md' "$state/remote-replies/affected.last-failure" \
    "failure projection leaked a report path"
  assert_no_grep 'synthetic transport reset' "$state/remote-replies/affected.last-failure" \
    "failure projection leaked stderr body"

  digest=$(sha256_file "$result")

  # Healthy same-host control succeeds with zero check wakes.
  world_env "$world" "$RUNNER" start remote-reply-healthy > "$world/healthy.out" 2>&1
  assert_contains "$(cat "$world/healthy.out")" "autohandled: remote-reply-healthy" \
    "healthy same-host control did not autohandle"
  assert_present "$inbox/remote-reply-healthy.1.handled" \
    "healthy same-host control was not acknowledged"
  cmp -s "$world/healthy/$report" "$world/main/data/remote-secondmates/healthy/$report" \
    || fail "healthy control report cache mismatch"
  assert_grep 'report=data/remote-secondmates/healthy/data/reply/offered.md' "$state/healthy.status" \
    "healthy control did not rewrite offered report pointer"
  if [ -f "$state/.wake-queue" ] && grep -qF 'procevent:remote-reply-healthy:1' "$state/.wake-queue"; then
    fail "healthy self-announcing control published an unexpected check wake"
  fi
  wait_claim_released "$world" remote-reply-healthy

  # Persistent fault: reconcile performs one bounded retry, zero new polls or captures.
  polls_before=$(count_matches '^affected poll$' "$world/counts")
  world_env "$world" "$RUNNER" reconcile >/dev/null
  wait_for_condition 120 "second affected get attempt" \
    count_and_claim_clear '^affected get$' "$world/counts" 2 "$world/claims/$sid.claim"
  [ "$(count_matches '^affected poll$' "$world/counts")" -eq "$polls_before" ] \
    || fail "persistent failure polled fresh bytes past pending generation 1"
  assert_absent "$inbox/$sid.2.result" \
    "persistent failure created a duplicate generation 2 capture"
  assert_absent "${result%.result}.handled" \
    "persistent failure acknowledged generation 1"
  cmp -s "$world/cursor-before" "$state/remote-replies/affected.cursor" \
    || fail "persistent failure moved cursor"
  grep -Fqx 'attempts=2' "$state/remote-replies/affected.last-failure" \
    || fail "bounded failure projection did not count the second attempt"

  # Heal fault: next reconcile applies and acknowledges exact original generation 1.
  rm -f "$world/fail-get-255-affected"
  world_env "$world" "$RUNNER" reconcile >/dev/null
  wait_for_condition 120 "generation 1 handled after fault heals" test -f "${result%.result}.handled"
  wait_claim_released "$world" "$sid"

  [ "$(sha256_file "$result")" = "$digest" ] \
    || fail "original captured result bytes changed during recovery"
  assert_absent "$inbox/$sid.2.result" \
    "recovery created an unnecessary duplicate generation 2 capture"
  grep -Fqx "result_sha256=$digest" "$state/remote-replies/affected.1.ingested" \
    || fail "ingestion receipt digest did not match exact original generation 1"
  assert_absent "$state/remote-replies/affected.last-failure" \
    "successful recovery did not clear failure projection"
  cmp -s "$world/affected/$report" "$world/main/data/remote-secondmates/affected/$report" \
    || fail "recovered report cache bytes differ from remote report"
  head -n 1 "$state/affected.status" > "$world/status-prefix-after"
  cmp -s "$world/status-before" "$world/status-prefix-after" \
    || fail "recovery altered pre-existing parent status prefix"
  [ "$(wc -l < "$state/affected.status" | tr -d ' ')" -eq 2 ] \
    || fail "recovery did not append exactly one new status line"
  grep -Fqx 'done: synthetic delivery report=data/remote-secondmates/affected/data/reply/offered.md' \
    "$state/affected.status" \
    || fail "recovery did not rewrite the offered report pointer"
  expected_offset=$(LC_ALL=C wc -c < "$world/affected/state/parent-replies.status" | tr -d ' ')
  expected_hash=$(sha256_file "$world/affected/state/parent-replies.status")
  grep -Fqx "offset=$expected_offset" "$state/remote-replies/affected.cursor" \
    || fail "recovery did not commit expected cursor offset"
  grep -Fqx "prefix_sha256=$expected_hash" "$state/remote-replies/affected.cursor" \
    || fail "recovery did not commit expected cursor prefix digest"

  # Subsequent genuine remote append advances to generation 2.
  printf 'working: genuine post-recovery delta\n' >> "$world/affected/state/parent-replies.status"
  world_env "$world" "$RUNNER" reconcile >/dev/null
  wait_for_condition 120 "generation 2 handled" test -f "$inbox/$sid.2.handled"
  wait_claim_released "$world" "$sid"
  grep -Fqx 'working: genuine post-recovery delta' "$state/affected.status" \
    || fail "subsequent remote append was not mirrored after recovery"

  # Duplicate replay of generation 1 after cursor moved leaves fetches, status, cursor, and registration untouched.
  cp "$state/affected.status" "$world/status-after-g2"
  cp "$state/remote-replies/affected.cursor" "$world/cursor-after-g2"
  reg_id_before=$(file_identity "$state/procevent/$sid.source")
  calls=$(count_matches '^affected get$' "$world/counts")
  replay_out=$(world_env "$world" "$ADAPTER" handle affected 1 "$result")
  assert_contains "$replay_out" 'ingested: affected appended=0' \
    "duplicate replay did not report zero appended lines"
  assert_contains "$replay_out" "already-handled: $sid 1" \
    "duplicate replay did not report already-handled"
  [ "$(count_matches '^affected get$' "$world/counts")" -eq "$calls" ] \
    || fail "duplicate replay re-fetched the offered document"
  cmp -s "$world/status-after-g2" "$state/affected.status" \
    || fail "duplicate replay modified parent status"
  cmp -s "$world/cursor-after-g2" "$state/remote-replies/affected.cursor" \
    || fail "duplicate replay modified later cursor"
  reg_id_after=$(file_identity "$state/procevent/$sid.source")
  [ "$reg_id_before" = "$reg_id_after" ] \
    || fail "duplicate replay unnecessarily replaced the live registration"

  pass "SSH 255 preserves registration, bounds retries, heals exact generation, and leaves healthy control unaffected"
}

test_preexisting_pending_and_registered_retries_oldest_before_poll() {
  local world state inbox sid remote o0 h0 o1 h1 o2 h2 p1 p2
  world=$(build_world multi-pending affected)
  state="$world/main/state"
  inbox="$state/procevent-inbox"
  sid='remote-reply-affected'
  remote="$world/affected"

  o0=$(LC_ALL=C wc -c < "$remote/state/parent-replies.status" | tr -d ' ')
  h0=$(sha256_file "$remote/state/parent-replies.status")

  p1="$world/p1.txt"
  printf 'working: pre-existing gen 1\n' > "$p1"
  cat "$p1" >> "$remote/state/parent-replies.status"
  o1=$(LC_ALL=C wc -c < "$remote/state/parent-replies.status" | tr -d ' ')
  h1=$(sha256_file "$remote/state/parent-replies.status")

  p2="$world/p2.txt"
  printf 'working: pre-existing gen 2\n' > "$p2"
  cat "$p2" >> "$remote/state/parent-replies.status"
  o2=$(LC_ALL=C wc -c < "$remote/state/parent-replies.status" | tr -d ' ')
  h2=$(sha256_file "$remote/state/parent-replies.status")

  # Also append fresh uncaptured bytes beyond gen 2.
  printf 'working: fresh gen 3\n' >> "$remote/state/parent-replies.status"

  make_delta_capture "$world" affected 1 "$o0" "$h0" "$o1" "$h1" "$p1" >/dev/null
  make_delta_capture "$world" affected 2 "$o1" "$h1" "$o2" "$h2" "$p2" >/dev/null

  # With per-dispatch budget 1, first reconcile handles ONLY oldest gen 1 and does not poll past gen 2.
  FM_PROCEVENT_RESUME_MAX_PER_DISPATCH=1 world_env "$world" "$RUNNER" reconcile >/dev/null
  wait_for_condition 120 "gen 1 handled under budget 1" test -f "$inbox/$sid.1.handled"
  wait_claim_released "$world" "$sid"
  assert_absent "$inbox/$sid.2.handled" "budget 1 handled more than one pending capture"
  assert_absent "$inbox/$sid.3.result" "budget 1 polled fresh bytes past pending gen 2"
  grep -Fqx "offset=$o1" "$state/remote-replies/affected.cursor" \
    || fail "gen 1 did not commit exact intermediate cursor"

  # Second reconcile handles gen 2, drains pending queue, and collects fresh gen 3.
  FM_PROCEVENT_RESUME_MAX_PER_DISPATCH=1 world_env "$world" "$RUNNER" reconcile >/dev/null
  wait_for_condition 120 "gen 2 and fresh gen 3 handled" \
    two_files_and_claim_clear "$inbox/$sid.2.handled" "$inbox/$sid.3.handled" "$world/claims/$sid.claim"
  grep -Fqx 'working: pre-existing gen 1' "$state/affected.status" || fail "missing gen 1 line"
  grep -Fqx 'working: pre-existing gen 2' "$state/affected.status" || fail "missing gen 2 line"
  grep -Fqx 'working: fresh gen 3' "$state/affected.status" || fail "missing fresh gen 3 line"

  pass "pre-existing pending captures retry strictly oldest-first under per-dispatch budget before polling fresh bytes"
}

test_interrupted_commit_and_replay_boundaries() {
  local world state inbox sid remote o0 h0 o1 h1 o2 h2 p1 p2 r1 r2 d1 calls rc
  world=$(build_world commit-boundaries affected)
  state="$world/main/state"
  inbox="$state/procevent-inbox"
  sid='remote-reply-affected'
  remote="$world/affected"

  o0=$(LC_ALL=C wc -c < "$remote/state/parent-replies.status" | tr -d ' ')
  h0=$(sha256_file "$remote/state/parent-replies.status")

  p1="$world/p1.txt"
  printf 'done: interrupted commit report=data/reply/offered.md\n' > "$p1"
  cat "$p1" >> "$remote/state/parent-replies.status"
  o1=$(LC_ALL=C wc -c < "$remote/state/parent-replies.status" | tr -d ' ')
  h1=$(sha256_file "$remote/state/parent-replies.status")

  r1=$(make_delta_capture "$world" affected 1 "$o0" "$h0" "$o1" "$h1" "$p1")
  d1=$(sha256_file "$r1")

  # Simulate crash AFTER status/receipt commit, BEFORE cursor write:
  # status line + mirror identity + .1.ingested exist, cursor is still at o0/h0.
  printf 'done: interrupted commit report=data/remote-secondmates/affected/data/reply/offered.md\n' \
    >> "$state/affected.status"
  printf 'done: interrupted commit report=data/reply/offered.md\n' \
    >> "$state/.remote-reply-mirrored-affected"
  chmod 600 "$state/.remote-reply-mirrored-affected"
  printf 'result_sha256=%s\n' "$d1" > "$state/remote-replies/affected.1.ingested"
  chmod 600 "$state/remote-replies/affected.1.ingested"

  # Rig get to fail if called: receipt reconciliation must NOT re-fetch!
  : > "$world/fail-get-255-affected"
  cp "$state/affected.status" "$world/status-before-resume"
  calls=$(count_matches '^affected get$' "$world/counts")

  world_env "$world" "$RUNNER" reconcile >/dev/null
  wait_for_condition 120 "interrupted commit finished via reconcile" \
    file_and_claim_clear "${r1%.result}.handled" "$world/claims/$sid.claim"

  [ "$(count_matches '^affected get$' "$world/counts")" -eq "$calls" ] \
    || fail "interrupted commit recovery re-fetched the document"
  cmp -s "$world/status-before-resume" "$state/affected.status" \
    || fail "interrupted commit recovery duplicated status lines"
  grep -Fqx "offset=$o1" "$state/remote-replies/affected.cursor" \
    || fail "interrupted commit recovery did not advance cursor from 'from' to 'to'"
  grep -Fqx "prefix_sha256=$h1" "$state/remote-replies/affected.cursor" \
    || fail "interrupted commit recovery wrote wrong cursor prefix digest"

  # Retire the registration and replay already-handled gen 1: must NOT resurrect registration.
  rm -f "$state/procevent/$sid.source"
  replay_out=$(world_env "$world" "$ADAPTER" handle affected 1 "$r1")
  assert_contains "$replay_out" "already-handled: $sid 1" \
    "retired replay of handled gen 1 did not report already-handled"
  assert_absent "$state/procevent/$sid.source" \
    "manual replay of an already-handled capture resurrected a retired registration"

  # Matching receipt at 'to' with unhandled capture and absent registration (legacy recovery):
  # manual handle re-arms and acknowledges without re-fetching.
  rm -f "${r1%.result}.handled"
  manual_out=$(world_env "$world" "$ADAPTER" handle affected 1 "$r1")
  assert_contains "$manual_out" "handled: $sid 1" \
    "manual recovery at 'to' did not acknowledge generation 1"
  assert_present "$state/procevent/$sid.source" \
    "manual recovery of unhandled capture at 'to' did not re-arm legacy absent source"
  [ "$(count_matches '^affected get$' "$world/counts")" -eq "$calls" ] \
    || fail "manual recovery at 'to' re-fetched document"

  # Later cursor with NO matching exact receipt must fail closed.
  p2="$world/p2.txt"
  printf 'working: newer committed line\n' > "$p2"
  cat "$p2" >> "$remote/state/parent-replies.status"
  o2=$(LC_ALL=C wc -c < "$remote/state/parent-replies.status" | tr -d ' ')
  h2=$(sha256_file "$remote/state/parent-replies.status")
  r2=$(make_delta_capture "$world" affected 2 "$o1" "$h1" "$o2" "$h2" "$p2")
  # Advance cursor manually to o2/h2, then try to handle gen 1 with NO receipt!
  rm -f "$state/remote-replies/affected.1.ingested" "${r1%.result}.handled"
  # A later cursor may accept a delta without its generation receipt only when
  # every payload line is already represented by the mirrored-source record.
  # Remove that independent deduplication evidence so this case exercises the
  # fail-closed path the assertion describes.
  : > "$state/.remote-reply-mirrored-affected"
  printf 'schema=fm-remote-reply-cursor.v1\noffset=%s\nprefix_sha256=%s\n' "$o2" "$h2" \
    > "$state/remote-replies/affected.cursor"
  rc=0
  world_env "$world" "$ADAPTER" handle affected 1 "$r1" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "later cursor without matching exact receipt did not fail closed"
  assert_absent "${r1%.result}.handled" \
    "failed later-cursor check still acknowledged generation 1"

  # Matching receipt with mismatched cursor hash must fail closed.
  printf 'result_sha256=%s\n' "$d1" > "$state/remote-replies/affected.1.ingested"
  printf 'schema=fm-remote-reply-cursor.v1\noffset=%s\nprefix_sha256=%064d\n' "$o0" 0 \
    > "$state/remote-replies/affected.cursor"
  rc=0
  world_env "$world" "$ADAPTER" handle affected 1 "$r1" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "mismatched cursor hash with receipt did not fail closed"
  assert_absent "${r1%.result}.handled" \
    "mismatched cursor hash acknowledged generation 1"

  # Clean up unused r2 variable reference check.
  assert_present "$r2" "synthetic gen 2 fixture missing"
  pass "interrupted commit finishes cursor commit without refetch, and replay/mismatch boundaries hold"
}

test_security_boundaries_cross_route_symlinks_retired_and_unrelated() {
  local world state inbox o0 h0 o1 h1 p1 r_b rc custom_root
  world=$(build_world security routeA routeB)
  state="$world/main/state"
  inbox="$state/procevent-inbox"

  o0=$(LC_ALL=C wc -c < "$world/routeB/state/parent-replies.status" | tr -d ' ')
  h0=$(sha256_file "$world/routeB/state/parent-replies.status")
  p1="$world/pb.txt"
  printf 'working: routeB payload\n' > "$p1"
  cat "$p1" >> "$world/routeB/state/parent-replies.status"
  o1=$(LC_ALL=C wc -c < "$world/routeB/state/parent-replies.status" | tr -d ' ')
  h1=$(sha256_file "$world/routeB/state/parent-replies.status")
  r_b=$(make_delta_capture "$world" routeB 1 "$o0" "$h0" "$o1" "$h1" "$p1")

  # Cross-route capture rejected by both handle and autohandle.
  rc=0
  world_env "$world" "$ADAPTER" handle routeA 1 "$r_b" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "manual handle accepted a cross-route capture"
  rc=0
  world_env "$world" "$ADAPTER" autohandle remote-reply-routeA 1 "$r_b" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "autohandle accepted a cross-route capture"

  # Symlink capture in inbox rejected.
  ln -s "$r_b" "$inbox/remote-reply-routeA.1.result"
  printf 'remote-reply\n' > "$inbox/remote-reply-routeA.1.adapter"
  rc=0
  world_env "$world" "$ADAPTER" autohandle remote-reply-routeA 1 "$inbox/remote-reply-routeA.1.result" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "autohandle accepted a symlink result"
  rm -f "$inbox/remote-reply-routeA.1.result" "$inbox/remote-reply-routeA.1.adapter"

  # Retired registration must not be resurrected or processed by autohandle.
  rm -f "$state/procevent/remote-reply-routeB.source"
  rc=0
  world_env "$world" "$ADAPTER" autohandle remote-reply-routeB 1 "$r_b" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "autohandle processed a capture whose registration was retired"
  assert_absent "$state/procevent/remote-reply-routeB.source" \
    "autohandle resurrected a retired registration"
  assert_absent "${r_b%.result}.handled" \
    "autohandle acknowledged a capture whose registration was retired"

  # Unrelated built-in adapter without resume-capture keeps normal poll behavior.
  custom_root="$world/custom-root"
  mkdir -p "$custom_root/bin"
  ln -s "$ROOT/bin/"* "$custom_root/bin/"
  cat > "$custom_root/bin/fm-procevent-plain.sh" <<SH
#!$REAL_BASH
case "\${1-}" in
  classify) printf 'ok\n' ;;
  autohandle) printf 'autohandled\n' >> "$world/plain-autohandle"; exit 0 ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$custom_root/bin/fm-procevent-plain.sh"
  FM_HOME="$world/main" FM_STATE_OVERRIDE="$state" FM_ROOT_OVERRIDE="$custom_root" \
    FM_PROCEVENT_CLAIM_ROOT="$world/claims" FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=1 \
    "$custom_root/bin/fm-procevent.sh" register plain plain-src -- \
    "$REAL_BASH" -c 'printf "fresh-plain-poll\n"' >/dev/null
  printf 'old-pending\n' > "$inbox/plain-src.1.result"
  printf 'plain\n' > "$inbox/plain-src.1.adapter"
  FM_HOME="$world/main" FM_STATE_OVERRIDE="$state" FM_ROOT_OVERRIDE="$custom_root" \
    FM_PROCEVENT_CLAIM_ROOT="$world/claims" FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=1 \
    "$custom_root/bin/fm-procevent.sh" start plain-src >/dev/null 2>&1
  assert_present "$inbox/plain-src.2.result" \
    "unrelated adapter without resume-capture failed to poll fresh bytes"
  assert_absent "$inbox/plain-src.1.handled" \
    "unrelated adapter without resume-capture unexpectedly pre-retried pending gen 1"

  pass "cross-route captures, symlinks, retired autohandle, and unrelated adapter isolation hold"
}

test_reader_refusal_local_staging_and_continuity_break() {
  local world state inbox sid remote dest decoy
  world=$(build_world paths-and-continuity affected)
  state="$world/main/state"
  inbox="$state/procevent-inbox"
  sid='remote-reply-affected'
  remote="$world/affected"

  # 1. Normal remote reader refusal (exit 1) fails open, appends note once, advances cursor.
  : > "$world/fail-get-refuse-affected"
  printf 'done: refused offer report=data/reply/offered.md\n' >> "$remote/state/parent-replies.status"
  world_env "$world" "$RUNNER" start "$sid" >/dev/null 2>&1
  assert_present "$inbox/$sid.1.handled" "reader refusal did not acknowledge capture"
  assert_present "$state/procevent/$sid.source" "reader refusal retired the registration"
  grep -Fqx 'done: refused offer report=data/reply/offered.md' "$state/affected.status" \
    || fail "reader refusal did not preserve original offered pointer"
  assert_grep 'remote document did not transfer for affected: data/reply/offered.md - remote document not found' \
    "$state/affected.status" "reader refusal did not append bounded unkeyed note"
  assert_grep 'note [at=' "$state/affected.status" \
    "reader refusal note did not carry a stamped unkeyed note prefix"
  rm -f "$world/fail-get-refuse-affected"

  # 2. Local staging failure (symlink destination) stays retryable and auto-recovers via reconcile.
  printf '# second report\n' > "$remote/data/reply/staged.md"
  printf 'done: staging retry report=data/reply/staged.md\n' >> "$remote/state/parent-replies.status"
  dest="$world/main/data/remote-secondmates/affected/data/reply/staged.md"
  decoy="$world/decoy.md"
  printf 'decoy\n' > "$decoy"
  mkdir -p "$(dirname "$dest")"
  ln -s "$decoy" "$dest"

  world_env "$world" "$RUNNER" start "$sid" >/dev/null 2>&1
  assert_present "$inbox/$sid.2.result" "local staging failure lost generation 2"
  assert_absent "$inbox/$sid.2.handled" "local staging failure acknowledged generation 2"
  assert_present "$state/procevent/$sid.source" "local staging failure retired the registration"
  grep -Fqx 'kind=local-staging' "$state/remote-replies/affected.last-failure" \
    || fail "failure projection did not classify symlink destination as local-staging"
  assert_no_grep 'data/reply/staged.md' "$state/affected.status" \
    "local staging failure was wrongly treated as a reader refusal"

  # Check terminal predicate directly: delta is nonterminal.
  if world_env "$world" "$ADAPTER" terminal "$inbox/$sid.2.result"; then
    fail "remote-reply terminal predicate classified a retryable delta as terminal"
  fi

  rm -f "$dest"
  world_env "$world" "$RUNNER" reconcile >/dev/null
  wait_for_condition 120 "local staging gen 2 healed via reconcile" \
    file_and_claim_clear "$inbox/$sid.2.handled" "$world/claims/$sid.claim"
  cmp -s "$remote/data/reply/staged.md" "$dest" \
    || fail "recovered staged report bytes mismatch"
  assert_grep 'report=data/remote-secondmates/affected/data/reply/staged.md' "$state/affected.status" \
    "recovered staged report pointer was not rewritten"

  # 3. Genuine continuity break stays terminal: escalates once, preserves cursor, retires registration.
  cp "$state/remote-replies/affected.cursor" "$world/cursor-before-break"
  printf 'truncated\n' > "$remote/state/parent-replies.status"
  world_env "$world" "$RUNNER" start "$sid" > "$world/break.out" 2>&1
  assert_present "$inbox/$sid.3.result" "continuity break did not capture result"
  world_env "$world" "$ADAPTER" terminal "$inbox/$sid.3.result" \
    || fail "remote-reply terminal predicate did not classify continuity-broken as terminal"
  assert_present "$inbox/$sid.3.handled" "continuity break was not acknowledged after escalation"
  assert_absent "$state/procevent/$sid.source" "continuity break did not retire registration"
  cmp -s "$world/cursor-before-break" "$state/remote-replies/affected.cursor" \
    || fail "continuity break moved the cursor"
  [ "$(grep -cF 'blocked [key=remote-reply-continuity-affected]' "$state/affected.status")" -eq 1 ] \
    || fail "continuity break did not append exactly one escalation"
  reconcile_out=$(world_env "$world" "$RUNNER" reconcile)
  assert_contains "$reconcile_out" 'started=0' \
    "reconcile restarted a retired continuity-broken route"

  pass "reader refusal, local-staging auto-recovery, and terminal continuity-break semantics hold"
}

fm_test_run \
  test_ssh255_preserves_registration_bounded_retry_heals_and_healthy_control \
  test_preexisting_pending_and_registered_retries_oldest_before_poll \
  test_interrupted_commit_and_replay_boundaries \
  test_security_boundaries_cross_route_symlinks_retired_and_unrelated \
  test_reader_refusal_local_staging_and_continuity_break
