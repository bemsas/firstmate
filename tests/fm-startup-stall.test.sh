#!/usr/bin/env bash
# tests/fm-startup-stall.test.sh - regression tests for the two costs that let a
# long-lived home's session start stall at its wake-queue stage and push the
# home-summary refresh past its deadline:
#   - a secondmate whose metadata is removed or restored (kind `secondmate` <->
#     `unknown`, which fold identically) must keep its open-decision cursor, so
#     neither the drain nor the summary's cursor reuse refolds the whole log;
#   - the unread-status scan classifies every unread line without starting a
#     process per line, because a reset presentation cursor sends a whole
#     multi-megabyte log through it.
# Each case drives the real drain or the classifier library's public functions.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"
LIB="$ROOT/bin/fm-classify-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-startup-stall-tests)

make_case() {  # <name> -> case directory with an empty state/
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/state"
  printf '%s\n' "$dir"
}

append_filler() {  # <file> <count>
  local file=$1 count=$2 i=0
  while [ "$i" -lt "$count" ]; do
    printf 'working: routine filler line %04d of a long status log\n' "$i" >> "$file"
    i=$((i + 1))
  done
}

# Total bytes the read probe recorded for <status-file> across every fold call.
probe_total() {  # <probe-file> <status-file>
  grep -F "$(printf '%s\t' "$2")" "$1" 2>/dev/null | awk -F '\t' '{ sum += $2 } END { print sum + 0 }'
}

drain() {  # <state> <probe> <out>
  FM_STATE_OVERRIDE="$1" FM_OPEN_DECISIONS_READ_PROBE="$2" "$DRAIN" > "$3" 2>&1 \
    || fail "drain failed: $(cat "$3")"
}

cursor_field() {  # <cursor> <field>
  sed -n "1,3s/^$2=//p" "$1"
}

test_secondmate_metadata_churn_keeps_the_open_decision_cursor() {
  local dir state status probe out before after size
  dir=$(make_case drain-meta-churn)
  state="$dir/state"; status="$state/mate.status"; probe="$dir/probe.tsv"; out="$dir/drain.out"
  : > "$probe"
  printf 'kind=secondmate\n' > "$state/mate.meta"
  printf 'needs-decision [key=route]: pick a route\n' > "$status"
  append_filler "$status" 300
  size=$(LC_ALL=C wc -c < "$status" | tr -d '[:space:]')

  drain "$state" "$probe" "$out"
  assert_contains "$(cat "$out")" '[key=route]' "the bootstrap drain must surface the open decision"
  assert_equals "$size" "$(probe_total "$probe" "$status")" "the bootstrap drain must fold the log once"

  # Teardown removes the secondmate's metadata while its status log stays.
  rm -f "$state/mate.meta"
  before=$(probe_total "$probe" "$status")
  drain "$state" "$probe" "$out"
  after=$(probe_total "$probe" "$status")
  assert_equals "$before" "$after" "removing a secondmate's metadata must not refold its whole log"
  assert_contains "$(cat "$out")" '[key=route]' "the decision must stay open after the metadata is removed"

  # Relaunch restores the metadata; the cursor still needs no refold.
  printf 'kind=secondmate\n' > "$state/mate.meta"
  drain "$state" "$probe" "$out"
  assert_equals "$before" "$(probe_total "$probe" "$status")" \
    "restoring a secondmate's metadata must not refold its whole log"

  # A kind that folds differently still refolds: ship applies the terminal rule.
  printf 'kind=ship\n' > "$state/mate.meta"
  printf 'done: shipped\n' >> "$status"
  drain "$state" "$probe" "$out"
  assert_equals "$((before + size + 14))" "$(probe_total "$probe" "$status")" \
    "a change to a kind with another fold rule must still refold from byte 0"
  pass "secondmate metadata churn keeps the cursor, while a real fold-rule change still refolds"
}

test_summary_cursor_reuse_survives_restored_secondmate_metadata() {
  local dir state status cursor ident size whole
  dir=$(make_case summary-meta-restore)
  state="$dir/state"; status="$state/mate.status"; cursor="$state/.mate.open-decisions-cursor"
  printf 'needs-decision [key=route]: pick a route\nblocked [key=access]: waiting\n' > "$status"
  # Folded while no metadata existed, as after a teardown.
  bash -c '. "$1"; status_open_decisions_incremental "$2" >/dev/null' _ "$LIB" "$status" \
    || fail "bootstrap fold failed"
  ident=$(cursor_field "$cursor" ident); size=$(cursor_field "$cursor" offset)
  printf 'kind=secondmate\n' > "$state/mate.meta"
  whole=$(bash -c '. "$1"; status_open_decisions "$2"' _ "$LIB" "$status")
  assert_equals "$whole" \
    "$(bash -c '. "$1"; status_open_decisions_cursor_exact "$2" secondmate "$3" "$4"' _ "$LIB" "$status" "$ident" "$size")" \
    "a relaunched secondmate's summary must reuse the cursor folded while its metadata was absent"
  bash -c '. "$1"; status_open_decisions_cursor_exact "$2" ship "$3" "$4"' _ "$LIB" "$status" "$ident" "$size" >/dev/null \
    && fail "a cursor folded without the terminal rule was reused for a ship"
  pass "summary cursor reuse accepts a fold-equivalent kind and refuses a different fold rule"
}

test_unread_scan_classifies_lines_without_a_process_per_line() {
  local dir state status pids out me
  dir=$(make_case unread-no-fork)
  state="$dir/state"; status="$state/mate.status"; pids="$dir/pids"
  : > "$pids"
  printf 'note: the answer is left\n' > "$status"
  append_filler "$status" 20
  printf 'resolved [key=pending-reply-0123456789abcdef]: pending-reply-resolved: task=mate\n' >> "$status"
  printf 'resolved [key=route]: went left\n' >> "$status"
  # Record which process classifies each line, then compare with the scanner's.
  out=$(bash -c '
    . "$1"
    FM_TEST_PIDS=$3
    for fn in status_line_verb _fm_decision_key status_line_note; do
      eval "$(declare -f "$fn" | sed "1s/^$fn/_fm_test_real_$fn/")"
      eval "$fn() { printf \"%s\\n\" \"\$BASHPID\" >> \"\$FM_TEST_PIDS\"; _fm_test_real_$fn \"\$@\"; }"
    done
    printf "me=%s\n" "$BASHPID"
    scan_unread_surface_lines "$2"
  ' _ "$LIB" "$state" "$pids") || fail "the unread scan failed"
  me=$(printf '%s\n' "$out" | sed -n 's/^me=//p')
  assert_contains "$out" $'mate\tnote: the answer is left' "an unread note must surface"
  assert_contains "$out" 'pending-reply-resolved' "an unread pending-reply resolution must surface"
  case "$out" in *'went left'*) fail "an ordinary resolution must not surface as unread" ;; esac
  [ "$(wc -l < "$pids" | tr -d '[:space:]')" -ge 23 ] || fail "the classification helpers were not exercised"
  assert_equals "$me" "$(sort -u "$pids")" "every unread line must be classified in the scanning process"
  pass "the unread-status scan classifies every line without a process per line"
}

test_secondmate_metadata_churn_keeps_the_open_decision_cursor
test_summary_cursor_reuse_survives_restored_secondmate_metadata
test_unread_scan_classifies_lines_without_a_process_per_line
