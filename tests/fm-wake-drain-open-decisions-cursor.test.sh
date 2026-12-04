#!/usr/bin/env bash
# tests/fm-wake-drain-open-decisions-cursor.test.sh - end-to-end behavior tests
# for the incremental, cursor-backed OPEN DECISIONS scan
# (fm-classify-lib.sh's status_open_decisions_incremental /
# scan_open_decisions_incremental, wired into bin/fm-wake-drain.sh). These drive
# the REAL drain script across MANY successive invocations over a status log
# that keeps growing, and assert both the printed output and a bounded-cost
# property, not the fold's own source text. tests/fm-wake-drain-open-decisions.test.sh
# already covers the fold's single-drain correctness; this file covers the
# cursor's cross-drain persistence and cost bound.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"

TMP_ROOT=$(fm_test_tmproot fm-wake-drain-open-decisions-cursor-tests)

# Append <count> harmless filler lines (routine working: notes, never a
# needs-decision/blocked/resolved verb) to <file> and print the exact number of
# bytes appended, so a test can assert the read-probe's byte count against a
# known ground truth rather than an approximation.
append_filler() {  # <file> <count>
  local file=$1 count=$2 i=0 before after
  before=$(LC_ALL=C wc -c < "$file" 2>/dev/null | tr -d '[:space:]')
  [ -n "$before" ] || before=0
  while [ "$i" -lt "$count" ]; do
    printf 'working: routine filler padding line %04d of growing status log\n' "$i" >> "$file"
    i=$((i + 1))
  done
  after=$(LC_ALL=C wc -c < "$file" 2>/dev/null | tr -d '[:space:]')
  printf '%s\n' "$((after - before))"
}

# The byte count the read-probe recorded for <file> on its MOST RECENT
# incremental fold call (last matching line in the probe log).
last_probe_bytes() {  # <probe-file> <status-file>
  grep -F "$(printf '%s\t' "$2")" "$1" 2>/dev/null | tail -1 | cut -f2
}

test_buried_decision_survives_many_growing_drains_and_resolution_clears_it() {
  local dir state out probe status bootstrap_bytes total_size round increment_bytes probe_bytes
  dir=$(make_case cursor-lifecycle)
  state="$dir/state"
  out="$dir/drain.out"
  probe="$dir/probe.tsv"
  status="$state/task1.status"
  : > "$probe"

  # Open a keyed decision, buried under an initial filler round big enough to
  # make a full-file rescan cost visibly more than a small incremental one.
  printf 'needs-decision [key=api-shape]: pick REST or RPC\n' > "$status"
  append_filler "$status" 400 >/dev/null

  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "first drain over a large buried decision failed"
  grep -F 'task1' "$out" | grep -F '[key=api-shape]' | grep -F 'pick REST or RPC' >/dev/null \
    || fail "the buried decision did not surface on the bootstrap drain"
  bootstrap_bytes=$(last_probe_bytes "$probe" "$status")
  [ -n "$bootstrap_bytes" ] && [ "$bootstrap_bytes" -gt 0 ] \
    || fail "the bootstrap drain recorded no incremental read at all"

  # Many further drains, each appending only a SMALL increment while the total
  # log keeps growing large. The buried decision must resurface on EVERY one of
  # them (never dropped just because it is old or buried under more appends),
  # and each drain's read-probe byte count must match ONLY that round's small
  # increment - never the ever-growing total file size - proving the read cost
  # is bounded by new appends, not by total log size.
  for round in 1 2 3 4 5; do
    increment_bytes=$(append_filler "$status" 20)
    FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
      || fail "drain $round over a growing log failed"
    grep -F 'task1' "$out" | grep -F '[key=api-shape]' | grep -F 'pick REST or RPC' >/dev/null \
      || fail "the buried decision was dropped on growth round $round"
    probe_bytes=$(last_probe_bytes "$probe" "$status")
    [ "$probe_bytes" = "$increment_bytes" ] \
      || fail "round $round read $probe_bytes bytes, expected exactly this round's $increment_bytes-byte increment (cost is not bounded)"
  done
  total_size=$(LC_ALL=C wc -c < "$status" | tr -d '[:space:]')
  [ "$total_size" -gt "$bootstrap_bytes" ] \
    || fail "test setup error: the log never grew past its bootstrap size"

  # Now resolve it. The very next drain's own read (a small increment) must
  # clear it - not by rescanning the whole now-large file, but by folding the
  # small resolved line into the still-persisted open set.
  increment_bytes=$(printf 'resolved [key=api-shape]: went with REST\n' | tee -a "$status" | LC_ALL=C wc -c | tr -d '[:space:]')
  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "resolution drain failed"
  if grep -F 'OPEN DECISIONS' "$out" >/dev/null; then
    fail "the resolved decision still printed as open right after resolution: $(cat "$out")"
  fi
  probe_bytes=$(last_probe_bytes "$probe" "$status")
  [ "$probe_bytes" = "$increment_bytes" ] \
    || fail "the resolution drain read $probe_bytes bytes, expected exactly the $increment_bytes-byte resolved line (cost is not bounded)"

  # Grow the log again after resolution: the decision must stay cleared (a
  # closed decision is not resurrected by unrelated later growth), and the read
  # cost for this final round must still be bounded to that round's increment.
  increment_bytes=$(append_filler "$status" 20)
  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "post-resolution growth drain failed"
  if grep -F 'OPEN DECISIONS' "$out" >/dev/null; then
    fail "a resolved decision reappeared after later unrelated growth: $(cat "$out")"
  fi
  probe_bytes=$(last_probe_bytes "$probe" "$status")
  [ "$probe_bytes" = "$increment_bytes" ] \
    || fail "the post-resolution drain read $probe_bytes bytes, expected exactly the $increment_bytes-byte increment (cost is not bounded)"

  pass "a buried decision survives many growing drains with bounded read cost, and resolution durably clears it at bounded cost too"
}

test_truncated_log_falls_back_to_a_full_refold_not_a_dropped_decision() {
  local dir state out probe status rewritten_bytes probe_bytes
  dir=$(make_case cursor-truncation)
  state="$dir/state"
  out="$dir/drain.out"
  probe="$dir/probe.tsv"
  status="$state/task2.status"
  : > "$probe"

  printf 'needs-decision [key=migration]: pick the rollout plan\n' > "$status"
  append_filler "$status" 100 >/dev/null
  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "initial drain before truncation failed"
  grep -F 'task2' "$out" | grep -F '[key=migration]' >/dev/null \
    || fail "the decision did not surface before truncation"

  # Simulate a rewritten/truncated log (shrunk below the persisted cursor
  # offset): the decision is re-opened by a fresh needs-decision line in the
  # rewritten content, and the incremental scan must fall back to a full
  # re-fold of the new, smaller file rather than trusting a now-invalid cursor.
  printf 'needs-decision [key=migration]: rewritten after truncation\n' > "$status"
  rewritten_bytes=$(LC_ALL=C wc -c < "$status" | tr -d '[:space:]')
  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "post-truncation drain failed"
  grep -F 'task2' "$out" | grep -F '[key=migration]' | grep -F 'rewritten after truncation' >/dev/null \
    || fail "the rewritten decision after truncation did not surface"
  probe_bytes=$(last_probe_bytes "$probe" "$status")
  [ "$probe_bytes" = "$rewritten_bytes" ] \
    || fail "post-truncation drain read $probe_bytes bytes, expected a full re-fold of the $rewritten_bytes-byte rewritten file"

  pass "a truncated/rewritten log falls back to a full re-fold instead of dropping or misreading the decision"
}

test_same_size_rewrite_is_detected_via_inode_identity() {
  local dir state out probe status new_bytes probe_bytes
  dir=$(make_case cursor-rotation)
  state="$dir/state"
  out="$dir/drain.out"
  probe="$dir/probe.tsv"
  status="$state/task3.status"
  : > "$probe"

  printf 'needs-decision [key=migration]: pick the rollout plan\n' > "$status"
  append_filler "$status" 100 >/dev/null
  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "initial drain before rotation failed"
  grep -F 'task3' "$out" | grep -F '[key=migration]' >/dev/null \
    || fail "the decision did not surface before rotation"

  # Replace the file at the same path with a DIFFERENT file of the SAME byte
  # size (mv gives the destination path a new inode) - a same-size rewrite,
  # which a plain offset>size shrink check alone would NOT catch. The buried
  # decision must still surface: the device+inode identity check must detect
  # this as a rotation/recreation and fall back to a full re-fold.
  new_bytes=$(LC_ALL=C wc -c < "$status" | tr -d '[:space:]')
  printf 'needs-decision [key=migration]: rewritten via rotation\n' > "$dir/replacement"
  padded=$(LC_ALL=C wc -c < "$dir/replacement" | tr -d '[:space:]')
  pad=$((new_bytes - padded))
  [ "$pad" -gt 0 ] && head -c "$pad" /dev/zero | tr '\0' 'x' >> "$dir/replacement"
  mv "$dir/replacement" "$status"
  [ "$(LC_ALL=C wc -c < "$status" | tr -d '[:space:]')" = "$new_bytes" ] \
    || fail "test setup error: the rotated replacement is not the same size as the original"

  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "post-rotation drain failed"
  grep -F 'task3' "$out" | grep -F '[key=migration]' | grep -F 'rewritten via rotation' >/dev/null \
    || fail "the same-size rotated file's decision did not surface (inode-identity check did not fire)"
  probe_bytes=$(last_probe_bytes "$probe" "$status")
  [ "$probe_bytes" = "$new_bytes" ] \
    || fail "post-rotation drain read $probe_bytes bytes, expected a full re-fold of the $new_bytes-byte replacement"

  pass "a same-size file rotation (new inode) is detected and falls back to a full re-fold"
}

test_read_failure_preserves_state_for_retry() {
  local dir state reader statusfile cursor out before_cursor after_cursor
  dir=$(make_case cursor-read-failure)
  state="$dir/state"
  reader="$dir/fail-reader"
  statusfile="$state/task4.status"
  cursor="$state/.task4.open-decisions-cursor"
  out="$dir/drain.out"

  printf 'needs-decision [key=x]: something important\n' > "$statusfile"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" \
    || fail "bootstrap drain before the injected read failure failed"
  grep -F 'task4' "$out" | grep -F '[key=x]' | grep -F 'something important' >/dev/null \
    || fail "the decision did not surface on the bootstrap drain"
  [ -s "$cursor" ] || fail "no cursor was persisted after the bootstrap drain"
  before_cursor=$(LC_ALL=C cksum "$cursor")

  printf 'working: more routine content\n' >> "$statusfile"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$reader"
  chmod +x "$reader"

  FM_STATE_OVERRIDE="$state" FM_STATUS_SPAN_READER="$reader" "$DRAIN" > "$out" \
    || fail "wake drain failed instead of preserving state after the injected read failure"
  [ ! -s "$out" ] \
    || fail "the failed presentation read emitted a partial status presentation: $(command cat "$out")"
  after_cursor=$(LC_ALL=C cksum "$cursor")
  [ "$after_cursor" = "$before_cursor" ] \
    || fail "the failed read advanced or rewrote the persisted cursor"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" \
    || fail "wake drain did not recover after the injected read failure"
  grep -F 'task4' "$out" | grep -F '[key=x]' | grep -F 'something important' >/dev/null \
    || fail "the open decision disappeared when presentation reads recovered: $(command cat "$out")"

  pass "a failed presentation read preserves status state for retry"
}

test_cursor_cache_read_failure_refolds_without_replaying_unread_status() {
  local dir state fakebin statusfile cursor out probe real_cat status_bytes probe_bytes
  dir=$(make_case cursor-cache-read-failure)
  state="$dir/state"
  fakebin="$dir/failbin"
  mkdir -p "$fakebin"
  statusfile="$state/task5.status"
  cursor="$state/.task5.open-decisions-cursor"
  out="$dir/drain.out"
  probe="$dir/probe.tsv"
  real_cat=$(command -v cat)

  {
    printf 'needs-decision [key=cache]: recover from authoritative status\n'
    printf 'note: already handled informational status\n'
  } > "$statusfile"
  append_filler "$statusfile" 40 >/dev/null
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" \
    || fail "bootstrap drain before the cursor-cache read failure failed"
  grep -F 'task5' "$out" | grep -F '[key=cache]' | grep -F 'authoritative status' >/dev/null \
    || fail "the decision did not surface before the cursor-cache read failure"
  grep -F 'task5 note: already handled informational status' "$out" >/dev/null \
    || fail "the bootstrap drain did not surface the informational status"
  [ -s "$cursor" ] || fail "no cursor was persisted before the cursor-cache read failure"

  printf 'working: appended before cache failure\n' >> "$statusfile"
  status_bytes=$(LC_ALL=C wc -c < "$statusfile" | tr -d '[:space:]')
  : > "$probe"
  cat > "$fakebin/cat" <<SH
#!/usr/bin/env bash
if [ "\$#" -eq 1 ] && [ "\$1" = "$cursor" ]; then
  exit 1
fi
exec "$real_cat" "\$@"
SH
  chmod +x "$fakebin/cat"

  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" PATH="$fakebin:$PATH" "$DRAIN" > "$out" \
    || fail "wake drain failed instead of refolding after the cursor-cache read failure"
  grep -F 'task5' "$out" | grep -F '[key=cache]' | grep -F 'authoritative status' >/dev/null \
    || fail "the cursor-cache read failure hid the recurring open decision: $(command cat "$out")"
  if grep -F 'UNREAD STATUS' "$out" >/dev/null \
    || grep -F 'already handled informational status' "$out" >/dev/null; then
    fail "the cursor-cache read failure replayed handled informational status as new: $(command cat "$out")"
  fi
  probe_bytes=$(last_probe_bytes "$probe" "$statusfile")
  [ "$probe_bytes" = "$status_bytes" ] \
    || fail "the cursor-cache read failure read $probe_bytes bytes, expected a full $status_bytes-byte authoritative refold"

  pass "a cursor-cache read failure refolds decisions without replaying handled unread status"
}

test_pre_fix_cursor_refolds_corr_tagged_decision() {
  local dir state status cursor out probe status_bytes ident probe_bytes
  dir=$(make_case cursor-corr-tag-migration)
  state="$dir/state"
  status="$state/task7.status"
  cursor="$state/.task7.open-decisions-cursor"
  out="$dir/drain.out"
  probe="$dir/probe.tsv"

  printf 'needs-decision [corr=d448ea86afa4bf67] [key=loan-installment-cadence-amount]: pick the cadence\n' > "$status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" \
    || fail "bootstrap drain for the corr-tag cursor migration failed"
  ident=$(sed -n 's/^ident=//p' "$cursor")
  [ -n "$ident" ] || fail "bootstrap drain did not persist a file identity"
  status_bytes=$(LC_ALL=C wc -c < "$status" | tr -d '[:space:]')
  {
    printf 'version=3\n'
    printf 'offset=%s\n' "$status_bytes"
    printf 'ident=%s\n' "$ident"
  } > "$cursor"
  : > "$probe"

  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "drain failed while migrating the pre-fix corr-tag cursor"
  grep -F 'task7 [key=loan-installment-cadence-amount] needs-decision: pick the cadence' "$out" >/dev/null \
    || fail "the pre-fix cursor hid the corr-tagged decision after migration: $(cat "$out")"
  probe_bytes=$(last_probe_bytes "$probe" "$status")
  [ "$probe_bytes" = "$status_bytes" ] \
    || fail "the pre-fix cursor read $probe_bytes bytes instead of refolding all $status_bytes authoritative bytes"

  pass "a pre-fix cursor is rebuilt so a previously skipped corr-tagged decision surfaces"
}

test_previous_fold_cache_is_refolded_under_current_semantics() {
  local dir state status cursor out probe status_bytes ident appended_bytes probe_bytes
  dir=$(make_case cursor-fold-version)
  state="$dir/state"
  status="$state/task6.status"
  cursor="$state/.task6.open-decisions-cursor"
  out="$dir/drain.out"
  probe="$dir/probe.tsv"

  printf 'blocked [key=pending-reply-abcdef0123456789]: forged decision\n' > "$status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" \
    || fail "bootstrap drain for the fold-version migration failed"
  [ ! -s "$out" ] || fail "the current whole-file semantics accepted the foreign reserved-key decision: $(cat "$out")"
  ident=$(sed -n 's/^ident=//p' "$cursor")
  status_bytes=$(LC_ALL=C wc -c < "$status" | tr -d '[:space:]')
  {
    printf 'offset=%s\n' "$status_bytes"
    printf 'ident=%s\n' "$ident"
    printf 'pending-reply-abcdef0123456789\tblocked\tforged decision'
  } > "$cursor"
  : > "$probe"

  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "drain failed while upgrading the previous fold cache"
  [ ! -s "$out" ] || fail "the previous fold cache kept surfacing a foreign reserved-key decision: $(cat "$out")"
  probe_bytes=$(last_probe_bytes "$probe" "$status")
  [ "$probe_bytes" = "$status_bytes" ] \
    || fail "the previous fold cache read $probe_bytes bytes instead of refolding all $status_bytes authoritative bytes"

  appended_bytes=$(printf 'needs-decision [key=current]: choose the current path\n' | tee -a "$status" | LC_ALL=C wc -c | tr -d '[:space:]')
  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "same-version incremental drain failed after cache migration"
  grep -F 'task6 [key=current] needs-decision: choose the current path' "$out" >/dev/null \
    || fail "the same-version append did not fold into the migrated open set"
  probe_bytes=$(last_probe_bytes "$probe" "$status")
  [ "$probe_bytes" = "$appended_bytes" ] \
    || fail "the same-version fold read $probe_bytes bytes instead of only the $appended_bytes-byte append"

  pass "an old fold cache is rebuilt once before same-version incremental reads resume"
}

test_terminal_supersession_reaches_cached_drains() {
  local dir state status cursor out kind terminal expected closing ident size span pass_number
  for kind in scout ship secondmate; do
    for terminal in 'done' failed; do
      dir=$(make_case "terminal-$kind-$terminal")
      state="$dir/state"; status="$state/task.status"; cursor="$state/.task.open-decisions-cursor"; out="$dir/drain.out"
      printf 'kind=%s\n' "$kind" > "$state/task.meta"
      printf 'blocked [key=access]: waiting\n' > "$status"
      FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$dir/drain.err" || fail "initial blocked drain failed"
      assert_contains "$(cat "$out")" 'task [key=access] blocked: waiting' "initial blocker must surface"
      printf '%s: report saved\nnote: cleanup complete\n' "$terminal" >> "$status"
      expected=''; closing=$terminal
      if [ "$kind" = secondmate ]; then expected=$'access\tblocked\twaiting'; closing=blocked; fi
      for pass_number in 1 2; do
        if [ "$pass_number" = 2 ]; then
          ident=$(sed -n 's/^ident=//p' "$cursor")
          size=$(LC_ALL=C wc -c < "$status" | tr -d '[:space:]')
          printf 'version=5\noffset=%s\nident=%s\naccess\tblocked\twaiting' "$size" "$ident" > "$cursor"
        fi
        FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$dir/drain.err" || fail "$kind terminal drain failed"
        if [ "$kind" = secondmate ]; then
          assert_contains "$(cat "$out")" 'task [key=access] blocked: waiting' "secondmate blocker must survive $terminal and cache migration"
        else
          assert_not_contains "$(cat "$out")" 'OPEN DECISIONS' "$kind pre-terminal blocker resurfaced after $terminal or cache migration"
        fi
        bash -c '. "$1"; [ "$(status_open_decisions "$2")" = "$3" ] && [ "$(status_open_decisions_incremental "$2")" = "$3" ] && [ "$(status_key_closing_verb "$2" access)" = "$4" ]' \
          _ "$ROOT/bin/fm-classify-lib.sh" "$status" "$expected" "$closing" \
          || fail "$kind whole-file, incremental, and key-history reads disagree with terminal supersession"
      done
      span=$(bash -c '. "$1"; status_span_first_actionable "$2" 0' _ "$ROOT/bin/fm-classify-lib.sh" "$status")
      if [ "$kind" = secondmate ]; then
        assert_contains "$span" 'blocked [key=access]: waiting' "secondmate opening must remain actionable"
      else
        assert_not_contains "$span" 'waiting' "$kind superseded opening remained actionable in a captured span"
      fi
      printf 'blocked [key=access]: reopened\nneeds-decision [key=new]: a new decision\nnote: more cleanup\n' >> "$status"
      FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$dir/drain.err" || fail "reopened drain failed"
      assert_contains "$(cat "$out")" 'task [key=access] blocked: reopened' "post-terminal reopening must surface"
      assert_contains "$(cat "$out")" 'task [key=new] needs-decision: a new decision' "post-terminal new key must surface"
      printf 'resolved [key=access]: answered\nresolved [key=new]: answered\nnote: final cleanup\n' >> "$status"
      FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$dir/drain.err" || fail "resolved drain failed"
      assert_not_contains "$(cat "$out")" 'OPEN DECISIONS' "matching resolutions must close reopened decisions"
    done
  done
  pass "terminal supersession reaches whole-file reads, incremental drains, old caches, and captured spans"
}

test_kind_changes_invalidate_folded_decisions() {
  local dir state status kind expected
  dir=$(make_case cursor-kind-change); state="$dir/state"; status="$state/task.status"
  printf 'blocked [key=access]: waiting\ndone: report saved\nnote: cleanup complete\n' > "$status"
  for kind in unknown ship secondmate scout; do
    [ "$kind" = unknown ] || printf 'kind=%s\n' "$kind" >> "$state/task.meta"
    case "$kind" in unknown|secondmate) expected=$'access\tblocked\twaiting' ;; *) expected='' ;; esac
    bash -c '. "$1"; [ "$(status_open_decisions_incremental "$2")" = "$3" ] && [ "$(status_open_decisions "$2")" = "$3" ]' \
      _ "$ROOT/bin/fm-classify-lib.sh" "$status" "$expected" \
      || fail "cached decisions did not follow the current $kind metadata without a status append"
  done
  pass "folded decisions are rebuilt when task-kind evidence changes"
}

# The persisted open-decision cursor's first three lines are its version,
# offset and identity; print one of them.
cursor_field() {  # <cursor> <field>
  sed -n "1,3s/^$2=//p" "$1"
}

# Run one classifier function in a fresh process, with optional leading
# VAR=value assignments before the function name.
classify() {  # [VAR=value...] <function> [args...]
  local -a assigns=()
  while case "${1:-}" in *=*) true ;; *) false ;; esac; do
    assigns+=("$1")
    shift
  done
  # shellcheck disable=SC2016 # Expanded by the fresh shell.
  env ${assigns[@]+"${assigns[@]}"} bash -c '. "$1"; shift; "$@"' _ "$ROOT/bin/fm-classify-lib.sh" "$@"
}

assert_folds_agree() {  # <message> <status-file> [VAR=value...]
  local message=$1 f=$2
  shift 2
  assert_equals "$(classify "$@" status_open_decisions "$f")" \
    "$(classify "$@" status_open_decisions_incremental "$f")" "$message"
}

test_partial_append_is_reported_but_never_persisted() {
  local dir state status cursor complete
  dir=$(make_case cursor-partial-append)
  state="$dir/state"; status="$state/task8.status"; cursor="$state/.task8.open-decisions-cursor"
  printf 'kind=secondmate\n' > "$state/task8.meta"
  printf 'needs-decision [key=first]: choose the first path\n' > "$status"
  complete=$(LC_ALL=C wc -c < "$status" | tr -d '[:space:]')
  printf 'needs-decision [key=later]: half' >> "$status"
  assert_folds_agree "a trailing fragment must fold like the whole file" "$status"
  assert_equals "$complete" "$(cursor_field "$cursor" offset)" "the cursor must end at the last complete record"
  assert_not_contains "$(cat "$cursor")" later "an unterminated record must never be persisted"

  printf ' of the choice\n' >> "$status"
  assert_contains "$(classify status_open_decisions_incremental "$status")" \
    $'later\tneeds-decision\thalf of the choice' "the completed record must fold whole"
  assert_equals "$(LC_ALL=C wc -c < "$status" | tr -d '[:space:]')" "$(cursor_field "$cursor" offset)" \
    "a completed record must advance the cursor"

  # A resolution split across two appends must still close its key.
  printf 'resol' >> "$status"
  assert_folds_agree "a resolution fragment must fold like the whole file" "$status"
  assert_contains "$(cat "$cursor")" first "an unterminated resolution must not be persisted as a close"
  printf 'ved [key=first]: done\n' >> "$status"
  assert_folds_agree "a resolution split across appends must fold like the whole file" "$status"
  assert_not_contains "$(cat "$cursor")" first "the completed resolution must close its key"

  # A fragment alone, with no complete record, leaves the cursor at byte 0.
  status="$state/task9.status"; cursor="$state/.task9.open-decisions-cursor"
  printf 'blocked [key=only]: no newline yet' > "$status"
  assert_folds_agree "a fragment-only log must fold like the whole file" "$status"
  assert_equals 0 "$(cursor_field "$cursor" offset)" "a fragment-only log must leave the cursor at byte 0"
  pass "a partial append is reported like the whole-file fold but never persisted, so its completion folds whole"
}

# A cold timed fold of a long log can be stopped before its final cursor write
# (a watcher cycle is evicted once it stalls). It must still persist the folded
# prefix at each checkpoint, at a byte offset that counts multibyte text in
# bytes, so the next call folds only the remainder and its full timed rows match
# an uninterrupted fold. The plain cursor never checkpoints mid-fold: before a
# presentation baseline exists its offset is where status presentation starts.
# Run <function> with the classifier library, stopping the process with exit 9
# when the fold reaches the line "working: third routine note".
interrupted_classify() {  # [VAR=value...] <function> [args...]
  local -a assigns=()
  while case "${1:-}" in *=*) true ;; *) false ;; esac; do
    assigns+=("$1")
    shift
  done
  # shellcheck disable=SC2016 # Expanded by the fresh shell.
  env ${assigns[@]+"${assigns[@]}"} bash -c '
    . "$1"
    shift
    eval "$(declare -f _fm_decision_line_effect | sed "1s/_fm_decision_line_effect/_fm_test_real_effect/")"
    _fm_decision_line_effect() {
      [ "$1" != "working: third routine note" ] || exit 9
      _fm_test_real_effect "$@"
    }
    "$@"
  ' _ "$ROOT/bin/fm-classify-lib.sh" "$@"
}

test_interrupted_cold_fold_resumes_from_its_checkpoint() {
  local dir state status cursor probe checkpoint_bytes total rc reference resumed
  dir=$(make_case cursor-interrupted-fold)
  state="$dir/state"; status="$state/task10.status"; cursor="$state/.task10.open-decisions-cursor"
  probe="$dir/probe.tsv"
  : > "$probe"
  printf 'kind=secondmate\n' > "$state/task10.meta"
  {
    printf 'needs-decision [key=alpha]: choose the café layout\n'
    printf 'needs-decision [key=keep] [at=1796000000]: keep the earlier stamp\n'
    printf 'blocked [key=beta]: waiting on the naïve owner\n'
    printf 'resolved [key=alpha]: layout chosen\n'
    printf 'working: routine note with a multibyte dash \342\200\224 and more\n'
    printf 'needs-decision [key=gamma]: approve the résumé copy\n'
    printf 'working: third routine note\n'
    printf 'needs-decision [key=keep] [at=1796009999]: keep the earlier stamp\n'
    printf 'resolved [key=beta]: owner answered\n'
    printf 'needs-decision [key=delta] [at=1796001234]: final call until 2030-01-02T00:00Z\n'
  } > "$status"
  checkpoint_bytes=$(head -n 6 "$status" | LC_ALL=C wc -c | tr -d '[:space:]')
  total=$(LC_ALL=C wc -c < "$status" | tr -d '[:space:]')

  # The uninterrupted reference, folded cold from a separate copy.
  mkdir -p "$dir/reference"
  cp "$status" "$state/task10.meta" "$dir/reference/"
  reference=$(classify status_open_decisions_incremental "$dir/reference/task10.status" '' timed)

  interrupted_classify FM_OPEN_DECISIONS_CHECKPOINT_LINES=3 status_open_decisions_incremental "$status" '' timed >/dev/null
  rc=$?
  assert_equals 9 "$rc" "the timed fold must have been stopped mid-log"
  assert_equals "$checkpoint_bytes" "$(cursor_field "$cursor.timed" offset)" \
    "an interrupted timed fold must leave its last checkpoint, counted in bytes"
  assert_contains "$(cat "$cursor.timed")" gamma "the checkpoint must hold the prefix's open set"
  assert_not_contains "$(cat "$cursor.timed")" alpha "the checkpoint must hold the prefix's closes"

  resumed=$(classify FM_OPEN_DECISIONS_READ_PROBE="$probe" status_open_decisions_incremental "$status" '' timed)
  assert_equals "$((total - checkpoint_bytes))" "$(last_probe_bytes "$probe" "$status")" \
    "the next call must fold only what follows the checkpoint"
  assert_equals "$total" "$(cursor_field "$cursor.timed" offset)" "the resumed fold must reach the end"
  assert_equals "$reference" "$resumed" "every timed column must match an uninterrupted fold"
  assert_contains "$resumed" $'keep\tneeds-decision\t1796000000\t' \
    "a republish after the checkpoint must keep the earlier epoch"

  # The plain view never checkpoints mid-fold.
  interrupted_classify FM_OPEN_DECISIONS_CHECKPOINT_LINES=3 status_open_decisions_incremental "$status" >/dev/null
  rc=$?
  assert_equals 9 "$rc" "the plain fold must have been stopped mid-log"
  [ ! -e "$cursor" ] || fail "an interrupted plain fold must not persist a checkpoint the presentation fallback could read"
  assert_folds_agree "an uninterrupted plain fold must agree with the whole-file fold" "$status" \
    FM_OPEN_DECISIONS_CHECKPOINT_LINES=2
  pass "an interrupted cold timed fold resumes from its byte-exact checkpoint with full timed rows, and the plain cursor never checkpoints"
}

# Put a stat on PATH that sources $FM_TEST_RACE/before-<n> ahead of its nth real
# call and $FM_TEST_RACE/after-<n> behind it. GNU stat only: the Darwin reader
# names /usr/bin/stat absolutely.
make_racing_stat() {  # <shim-dir>
  local real
  real=$(command -v stat)
  mkdir -p "$1"
  cat > "$1/stat" <<SH
#!/usr/bin/env bash
n=\$(( \$(cat "\$FM_TEST_RACE/calls" 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "\$n" > "\$FM_TEST_RACE/calls"
[ ! -f "\$FM_TEST_RACE/before-\$n" ] || . "\$FM_TEST_RACE/before-\$n"
out=\$("$real" "\$@"); rc=\$?
[ ! -f "\$FM_TEST_RACE/after-\$n" ] || . "\$FM_TEST_RACE/after-\$n"
printf '%s\n' "\$out"
exit "\$rc"
SH
  chmod +x "$1/stat"
}

test_cursor_never_certifies_bytes_from_another_file() {
  local dir state status cursor race shim out case_name before swap
  [ "$(uname -s)" = Linux ] || { pass "SKIP: racing the path identity read needs GNU stat on PATH"; return 0; }
  for case_name in rotated-before-open restored-after-open truncated-before-open inode-reused; do
    dir=$(make_case "cursor-race-$case_name")
    state="$dir/state"; status="$state/task.status"; cursor="$state/.task.open-decisions-cursor"
    race="$dir/race"; shim="$dir/shim"
    mkdir -p "$race"
    make_racing_stat "$shim"
    printf 'needs-decision [key=old]: from the identified file\n' > "$status"
    classify status_open_decisions_incremental "$status" >/dev/null || fail "$case_name: bootstrap fold failed"
    printf 'needs-decision [key=appended]: still from the identified file\n' >> "$status"
    {
      cat "$status"
      printf 'needs-decision [key=foreign]: from another file entirely\n'
    } > "$dir/foreign"
    before=$(cat "$cursor")
    swap="mv '$status' '$dir/aside'; mv '$dir/foreign' '$status'"
    # Call 1 reads the identity the cursor would persist; call 2 re-checks it.
    case "$case_name" in
      rotated-before-open) printf '%s\n' "$swap" > "$race/after-1" ;;
      restored-after-open)
        # The path names the identified file again when it is re-checked, so
        # only the held descriptor can tell that the bytes are foreign.
        printf '%s\n' "$swap" > "$race/after-1"
        printf '%s\n' "mv '$status' '$dir/foreign'; mv '$dir/aside' '$status'" > "$race/before-2"
        ;;
      truncated-before-open) printf '%s\n' ": > '$status'" > "$race/after-1" ;;
      # A new file on the freed inode differs only in its birth time.
      inode-reused) printf '%s\n' 'out+=9' > "$race/after-2" ;;
    esac
    out=$(classify "FM_TEST_RACE=$race" "PATH=$shim:$PATH" status_open_decisions_incremental "$status") \
      || fail "$case_name: a refused read must stay survivable"
    [ "$(cat "$race/calls")" -ge 2 ] || fail "$case_name: the identity re-check never ran"
    assert_not_contains "$out" foreign "$case_name: foreign rows must not be reported under the identified file"
    assert_not_contains "$out" appended "$case_name: an uncertified read must not be folded"
    assert_contains "$out" old "$case_name: the already trusted set must survive a refused read"
    assert_equals "$before" "$(cat "$cursor")" "$case_name: a refused read must not move the cursor"
    assert_folds_agree "$case_name: the next call must converge on the path's current file" "$status"
  done
  pass "a replaced, restored or truncated log never lends its identity to another file's bytes"
}

test_exact_cursor_reuse_refuses_every_mismatch() {
  local dir state status cursor ident size
  dir=$(make_case cursor-exact)
  state="$dir/state"; status="$state/task.status"; cursor="$state/.task.open-decisions-cursor"
  printf 'kind=ship\n' > "$state/task.meta"
  printf 'needs-decision [key=route]: pick a route\nblocked [key=access]: waiting\n' > "$status"
  classify status_open_decisions_incremental "$status" >/dev/null || fail "bootstrap fold failed"
  ident=$(cursor_field "$cursor" ident); size=$(cursor_field "$cursor" offset)
  exact() {  # [VAR=value...] <kind> <ident> <size>
    local -a assigns=()
    while case "${1:-}" in *=*) true ;; *) false ;; esac; do assigns+=("$1"); shift; done
    classify ${assigns[@]+"${assigns[@]}"} status_open_decisions_cursor_exact "$status" "$@"
  }
  assert_equals "$(classify status_open_decisions "$status")" "$(exact ship "$ident" "$size")" \
    "an exact cursor must equal the whole-file fold"
  exact ship "$ident" "$size" >/dev/null || fail "an exact cursor was refused"
  exact secondmate "$ident" "$size" >/dev/null && fail "a cursor folded for another kind was reused"
  exact ship "$ident-other" "$size" >/dev/null && fail "a cursor for another file was reused"
  exact ship '' "$size" >/dev/null && fail "a cursor was reused without an identity"
  exact ship "$ident" "$((size - 1))" >/dev/null && fail "a cursor past the captured extent was reused"
  exact ship "$ident" "$((size + 1))" >/dev/null && fail "a cursor short of the captured extent was reused"
  exact ship "$ident" '' >/dev/null && fail "a cursor was reused without an extent"
  exact FM_CLASSIFY_RESOLVE_VERB=answered ship "$ident" "$size" >/dev/null \
    && fail "a default cursor was reused under a classification override"
  cp "$cursor" "$cursor.real"
  sed '1s/=.*:/=10:/' "$cursor.real" > "$cursor"
  exact ship "$ident" "$size" >/dev/null && fail "a cursor from the previous fold version was reused"
  ln -sf "$cursor.real" "$cursor"
  exact ship "$ident" "$size" >/dev/null && fail "a symlinked cursor was reused"
  mv "$cursor" "$cursor.link"
  exact ship "$ident" "$size" >/dev/null && fail "a missing cursor was reused"
  [ ! -e "$cursor" ] || fail "the read-only reuse wrote a cursor"
  pass "exact cursor reuse equals the whole-file fold and refuses every mismatch without writing"
}

test_cursor_resume_equals_whole_fold_and_refuses_every_mismatch() {
  local dir state status cursor before whole
  dir=$(make_case cursor-resume)
  state="$dir/state"; status="$state/task.status"; cursor="$state/.task.open-decisions-cursor"
  printf 'kind=secondmate\n' > "$state/task.meta"
  printf 'needs-decision [key=route]: pick a route\nneeds-decision [key=cost]: approve the cost\nblocked [key=access]: waiting\n' > "$status"
  classify status_open_decisions_incremental "$status" >/dev/null || fail "bootstrap fold failed"
  before=$(cat "$cursor")
  resume() {  # [VAR=value...]
    classify "$@" status_open_decisions_cursor_resume "$status"
  }
  assert_equals "$(classify status_open_decisions "$status")" "$(resume)" \
    "a resume at the cursor's own extent must equal the whole-file fold"
  # Appends after the cursor: a resolution, a new decision, and a trailing
  # fragment the whole-file fold also reads.
  printf 'resolved [key=route]: went left\nworking: routine note\nneeds-decision [key=scope]: pick a scope\nblocked [key=late]: unterminated' >> "$status"
  whole=$(classify status_open_decisions "$status")
  assert_equals "$whole" "$(resume)" "a resume across appends must equal the whole-file fold"
  assert_equals $'cost\tneeds-decision\naccess\tblocked\nscope\tneeds-decision\nlate\tblocked' \
    "$(resume | cut -f1,2)" "the fixture transitions must leave exactly cost, access, scope, and late open"
  assert_not_contains "$whole" route "the fixture's resolution did not close its decision"
  assert_contains "$whole" late "the fixture's trailing fragment was not folded"
  assert_equals "$before" "$(cat "$cursor")" "a resume must never write the cursor"
  resume FM_CLASSIFY_RESOLVE_VERB=answered >/dev/null && fail "a default cursor was resumed under a classification override"
  printf 'kind=ship\n' > "$state/task.meta"
  resume >/dev/null && fail "a cursor folded for another kind was resumed"
  printf 'kind=secondmate\n' > "$state/task.meta"
  cp "$cursor" "$cursor.real"
  sed '1s/=.*:/=10:/' "$cursor.real" > "$cursor"
  resume >/dev/null && fail "a cursor from the previous fold version was resumed"
  sed '2s/=.*/=999999/' "$cursor.real" > "$cursor"
  resume >/dev/null && fail "a cursor past the log's end was resumed"
  ln -sf "$cursor.real" "$cursor"
  resume >/dev/null && fail "a symlinked cursor was resumed"
  rm -f "$cursor"
  resume >/dev/null && fail "a missing cursor was resumed"
  cp "$cursor.real" "$cursor"
  cp "$status" "$status.copy" && mv -f "$status.copy" "$status"
  resume >/dev/null && fail "a cursor for a replaced file was resumed"
  pass "a cursor resume equals the whole-file fold, never writes the cursor, and refuses every mismatch"
}

test_classification_override_owns_its_own_cursor() {
  local dir state status size
  dir=$(make_case cursor-override)
  state="$dir/state"; status="$state/task.status"
  printf 'needs-decision [key=route]: pick a route\nanswered [key=route]: went left\n' > "$status"
  size=$(LC_ALL=C wc -c < "$status" | tr -d '[:space:]')
  assert_folds_agree "the override bootstrap must match its whole-file fold" "$status" FM_CLASSIFY_RESOLVE_VERB=answered
  # The writer and the offset reader must name the same version.
  assert_equals "$size" "$(classify FM_CLASSIFY_RESOLVE_VERB=answered status_open_decisions_cursor_offset "$status")" \
    "an override cursor must stay readable under the same override"
  assert_equals 0 "$(classify status_open_decisions_cursor_offset "$status")" \
    "an override cursor must not be trusted without that override"
  assert_folds_agree "a default fold must not trust an override cursor" "$status"
  assert_equals 0 "$(classify FM_CLASSIFY_RESOLVE_VERB=answered status_open_decisions_cursor_offset "$status")" \
    "a default cursor must not be trusted under an override"
  assert_folds_agree "an override fold must not trust a default cursor" "$status" FM_CLASSIFY_RESOLVE_VERB=answered
  pass "a cursor folded under a classification override is trusted only under that same override"
}

test_terminal_supersession_reaches_cached_drains
test_kind_changes_invalidate_folded_decisions
test_truncated_log_falls_back_to_a_full_refold_not_a_dropped_decision
test_same_size_rewrite_is_detected_via_inode_identity
test_read_failure_preserves_state_for_retry
test_cursor_cache_read_failure_refolds_without_replaying_unread_status
test_pre_fix_cursor_refolds_corr_tagged_decision
test_previous_fold_cache_is_refolded_under_current_semantics
test_buried_decision_survives_many_growing_drains_and_resolution_clears_it
test_partial_append_is_reported_but_never_persisted
test_cursor_never_certifies_bytes_from_another_file
test_exact_cursor_reuse_refuses_every_mismatch
test_cursor_resume_equals_whole_fold_and_refuses_every_mismatch
test_classification_override_owns_its_own_cursor
test_interrupted_cold_fold_resumes_from_its_checkpoint
