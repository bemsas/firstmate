#!/usr/bin/env bash
# Tests for bin/fm-review-queue-preview.py, the dry-run review queue preview.
#
# Matrix:
#   (a) each disposition - closed, superseded, reviewed, duplicate, pending,
#       unknown - from pending refute dispatch records, one forge read per PR
#   (b) the preview is read-only: the home's bytes are unchanged and the forge
#       sees only GraphQL queries
#   (c) selected-home boundary: override variables naming another home, a
#       journal or ticket linked in from another home, and a recorded project
#       or task record pointing into another home's repository are never used
#   (d) ambient $HOME tasks-axi configuration is never read
#   (e) the forge host is pinned to the URL's host, and an Enterprise host is
#       allowed only by the selected home's own config/github-hosts
#   (f) review receipts must meet the journal contract; foreign rows never
#       suppress an exact local answer; a missing live head stays unknown
#   (g) case variants share a pull request identity across queue and receipts
#   (h) an unusable home fails without printing its path

set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PREVIEW="$ROOT/bin/fm-review-queue-preview.py"
TMP_ROOT=$(fm_test_tmproot fm-review-queue-preview-tests)

H_PEND=1111111111111111111111111111111111111111
H_OLD=2222222222222222222222222222222222222222
H_NEW=3333333333333333333333333333333333333333
H_DONE=4444444444444444444444444444444444444444
EVENT=5555555555555555555555555555555555555555555555555555555555555555
URL=https://github.com/acme/widget/pull

# setup <case>: a selected home, a second home, a fake gh-axi, and the forge
# fixture. Sets T, HOME_DIR, MATE, FORGE, LOG and PATH_FAKE.
setup() {
  T="$TMP_ROOT/$1"
  HOME_DIR="$T/home"
  MATE="$T/mate"
  FORGE="$T/forge"
  LOG="$T/forge.log"
  mkdir -p "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/data" "$MATE/state" "$MATE/config" "$FORGE" "$T/ambient"
  local fakebin
  fakebin=$(fm_fakebin "$T")
  cat > "$fakebin/gh-axi" <<SH
#!/usr/bin/env bash
owner='' name='' number='' query=''
for arg in "\$@"; do
  case "\$arg" in
    number=*) number=\${arg#number=} ;;
    query=*) query=\${arg#query=} ;;
  esac
done
owner=\$(printf '%s' "\$query" | sed -n 's/.*repository(owner:"\([^"]*\)",name:"\([^"]*\)").*/\1/p')
name=\$(printf '%s' "\$query" | sed -n 's/.*repository(owner:"\([^"]*\)",name:"\([^"]*\)").*/\2/p')
printf 'GH_HOST=%s %s %s/%s/%s %s\n' "\${GH_HOST:-}" "\$1 \$2" "\$owner" "\$name" "\$number" "\$query" >> '$LOG'
fixture='$FORGE'/"\${GH_HOST:-}_\${owner}_\${name}_\${number}"
[ -f "\$fixture" ] || exit 1
read -r state head < "\$fixture"
printf 'api_response:\n  body: fm-review-pr state=%s head=%s\n  truncated: false\n' "\$state" "\$head"
SH
  chmod +x "$fakebin/gh-axi"
  PATH_FAKE="$fakebin:$PATH"
  : > "$LOG"
}

# forge <host> <number> <state> <head>
forge() {
  local head=$4
  [ "$head" != null ] || head=''
  printf '%s %s\n' "$3" "$head" > "$FORGE/$1_acme_widget_$2"
}

# candidate <pr-url> <head> [task]: the candidate a dispatch record pins.
candidate() {
  printf '{"task":"%s","pr":"%s","head":"%s","base":"%s","project":"%s"}' \
    "${3:-ship}" "$1" "$2" "${4:-$H_OLD}" "$MATE/projects/widget"
}

# ticket <state-dir> <reviewer> <pr-url> <head> [task]
ticket() {
  (umask 077; printf '{"candidate":%s,"reviewer":"%s","brief":"%s","checks":{}}\n' \
    "$(candidate "$3" "$4" "${5:-ship}" "${6:-$H_OLD}")" "$2" "$EVENT" > "$1/$2.refute.json")
}

# native <pr-url> <head> [task] [extra refute fields]: a complete native refute
# receipt row for that candidate, as acceptance writes it.
native() {
  printf '{"pr":"%s","head":"%s","reviewer":"rv","verdict":"merge","refute":{"candidate":%s,"model":"gpt-5","harness":"codex","generation":"1","ticket":"%s","report":"%s","event":"%s"%s}}' \
    "$1" "$2" "$(candidate "$1" "$2" "${3:-ship}")" "$EVENT" "$EVENT" "$EVENT" "${4:-}"
}

# receipt <state-dir> <json-row>
receipt() {
  (umask 077; printf '%s\n' "$2" >> "$1/review-verdicts.jsonl")
}

# run_preview [env assignments...] -- [preview args...]: text to $OUT, exit to $RC.
run_preview() {
  local envs=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "$#" -gt 0 ] && shift
  RC=0
  OUT=$(env -u GH_HOST HOME="$T/ambient" PATH="$PATH_FAKE" FM_HOME="$HOME_DIR" "${envs[@]}" \
    timeout 30 python3 "$PREVIEW" "$@" 2>"$T/stderr") || RC=$?
}

# disposition <source>: the disposition printed for that source.
disposition() {
  printf '%s\n' "$OUT" | awk -v source="$1" '{ rest=$0; sub(/^[^ ]+ +/, "", rest); if (substr(rest, 1, length(source)) == source && substr(rest, length(source)+1, 2) == "  ") print $1 }' | paste -sd, -
}

test_each_disposition_from_pending_dispatch_records() {
  setup dispositions
  forge github.com 1 CLOSED "$H_PEND"
  forge github.com 2 OPEN "$H_NEW"
  forge github.com 3 OPEN "$H_DONE"
  forge github.com 4 OPEN "$H_PEND"
  ticket "$HOME_DIR/state" a-closed "$URL/1" "$H_PEND"
  ticket "$HOME_DIR/state" b-superseded "$URL/2" "$H_OLD"
  ticket "$HOME_DIR/state" c-reviewed "$URL/3" "$H_DONE"
  ticket "$HOME_DIR/state" d-pending "$URL/4" "$H_PEND"
  ticket "$HOME_DIR/state" e-duplicate "$URL/4" "$H_PEND"
  ticket "$HOME_DIR/state" f-unreadable "$URL/5" "$H_PEND"
  receipt "$HOME_DIR/state" "{\"pr\":\"$URL/3\",\"head\":\"$H_DONE\",\"verdict\":\"fix\",\"reviewer\":\"rv\"}"
  run_preview --
  expect_code 0 "$RC" "preview of every disposition"
  assert_equals closed "$(disposition 'ticket a-closed')" "a closed pull request is waste"
  assert_equals superseded "$(disposition 'ticket b-superseded')" "a moved head is waste"
  assert_equals reviewed "$(disposition 'ticket c-reviewed')" "an exact-head receipt is waste"
  assert_equals pending "$(disposition 'ticket d-pending')" "an open exact unreviewed head is worth reviewing"
  assert_equals duplicate "$(disposition 'ticket e-duplicate')" "a second record for the same head is a duplicate"
  assert_equals unknown "$(disposition 'ticket f-unreadable')" "an unreadable forge answer is unknown"
  assert_contains "$OUT" "pending    ticket d-pending" "the text row starts with its disposition and source"
  assert_equals 5 "$(wc -l < "$LOG" | tr -d ' ')" "one forge read per pull request"
  pass "each disposition comes from pending dispatch records with one forge read per pull request"
}

test_preview_is_read_only() {
  setup read-only
  forge github.com 4 OPEN "$H_PEND"
  ticket "$HOME_DIR/state" pending "$URL/4" "$H_PEND"
  receipt "$HOME_DIR/state" "{\"pr\":\"$URL/9\",\"head\":\"$H_DONE\",\"verdict\":\"merge\",\"reviewer\":\"rv\"}"
  local before after
  before=$(cd "$T" && find home mate -printf '%p %y %m %s %T@\n' | sort; cd "$T" && find home mate -type f -exec sha256sum {} + | sort)
  RC=0
  OUT=$(env -u GH_HOST HOME="$T/ambient" PATH="$PATH_FAKE" FM_HOME="$HOME_DIR" timeout 30 python3 "$PREVIEW" 2>&1) || RC=$?
  expect_code 0 "$RC" "text preview"
  assert_contains "$OUT" "dry run; nothing launched" "the preview says it launches nothing"
  assert_contains "$OUT" "pending" "the text preview lists the pending review"
  run_preview --
  after=$(cd "$T" && find home mate -printf '%p %y %m %s %T@\n' | sort; cd "$T" && find home mate -type f -exec sha256sum {} + | sort)
  assert_equals "$before" "$after" "the preview leaves every home byte and timestamp unchanged"
  assert_no_regex ' (mutation|pr |issue )' "$LOG" "the forge sees only read queries"
  assert_equals 2 "$(grep -c '^GH_HOST=github.com api graphql acme/widget/4 query(' "$LOG")" "each run makes one GraphQL query"
  pass "the preview is read-only"
}

test_selected_home_boundary_is_never_crossed() {
  setup boundary
  forge github.com 4 OPEN "$H_PEND"
  ticket "$HOME_DIR/state" pending "$URL/4" "$H_PEND"
  # The other home holds a receipt, its own ticket, and a repository that
  # would block any reader that followed a recorded project into it.
  receipt "$MATE/state" "{\"pr\":\"$URL/4\",\"head\":\"$H_PEND\",\"verdict\":\"fix\",\"reviewer\":\"rv\"}"
  ticket "$MATE/state" foreign "$URL/4" "$H_PEND"
  mkdir -p "$MATE/projects/widget"
  mkfifo "$MATE/projects/widget/.git"
  fm_write_meta "$HOME_DIR/state/pending.meta" "project=$MATE/projects/widget" kind=scout
  printf 'working [at=1]: reviewing\n' > "$HOME_DIR/state/pending.status"
  run_preview FM_STATE_OVERRIDE="$MATE/state" FM_DATA_OVERRIDE="$MATE/data" \
    FM_CONFIG_OVERRIDE="$MATE/config" FM_ROOT_OVERRIDE="$MATE" --
  expect_code 0 "$RC" "preview beside another home's overrides and repository"
  assert_equals pending "$(disposition 'ticket pending')" "another home's receipt is never joined"
  assert_equals 1 "$(printf '%s\n' "$OUT" | grep -c '^\(closed\|superseded\|reviewed\|duplicate\|pending\|unknown\)  *ticket ')" \
    "another home's dispatch record is never listed"
  # A journal or ticket linked in from the other home is not this home's record.
  ln "$MATE/state/review-verdicts.jsonl" "$HOME_DIR/state/review-verdicts.jsonl"
  run_preview --
  assert_equals unknown "$(disposition 'ticket pending')" "a hard-linked foreign journal is unknown evidence, not a receipt"
  rm "$HOME_DIR/state/review-verdicts.jsonl"
  ln -s "$MATE/state/review-verdicts.jsonl" "$HOME_DIR/state/review-verdicts.jsonl"
  run_preview --
  assert_equals unknown "$(disposition 'ticket pending')" "a symlinked foreign journal is unknown evidence, not a receipt"
  rm "$HOME_DIR/state/review-verdicts.jsonl"
  ln -s "$MATE/state/foreign.refute.json" "$HOME_DIR/state/linked.refute.json"
  run_preview --
  assert_equals unknown "$(disposition 'ticket linked')" "a symlinked foreign dispatch record is unknown"
  assert_not_contains "$(cat "$T/stderr")" "$MATE" "no foreign path is printed"
  pass "the selected-home boundary is never crossed"
}

test_ambient_tasks_axi_config_is_never_read() {
  setup ambient
  forge github.com 4 OPEN "$H_PEND"
  ticket "$HOME_DIR/state" pending "$URL/4" "$H_PEND"
  # Any reader of ambient tasks-axi configuration would block on these FIFOs.
  mkdir -p "$T/ambient/.tasks-axi" "$T/ambient/.config/tasks-axi"
  mkfifo "$T/ambient/.tasks-axi/config.toml" "$T/ambient/.config/tasks-axi/config.toml"
  run_preview --
  expect_code 0 "$RC" "preview with blocking ambient tasks-axi config"
  assert_equals pending "$(disposition 'ticket pending')" "ambient tasks-axi config never changes the answer"
  pass "ambient tasks-axi configuration is never read"
}

test_forge_host_is_pinned_and_selected_home_authorized() {
  setup host
  forge github.com 4 OPEN "$H_PEND"
  forge github.enterprise.test 7 OPEN "$H_PEND"
  ticket "$HOME_DIR/state" public "$URL/4" "$H_PEND"
  ticket "$HOME_DIR/state" enterprise "https://github.enterprise.test/acme/widget/pull/7" "$H_PEND"
  printf 'github.enterprise.test\n' > "$MATE/config/github-hosts"
  run_preview GH_HOST=github.enterprise.test FM_CONFIG_OVERRIDE="$MATE/config" --
  assert_equals pending "$(disposition 'ticket public')" "a github.com review under ambient GH_HOST"
  assert_equals "GH_HOST=github.com" "$(cut -d' ' -f1 "$LOG")" "the query is pinned to the URL's own host"
  assert_equals unknown "$(disposition 'ticket enterprise')" "another home's host list never authorizes a host"
  printf 'github.enterprise.test\n' > "$HOME_DIR/config/github-hosts"
  : > "$LOG"
  run_preview --
  assert_equals pending "$(disposition 'ticket enterprise')" "the selected home's host list authorizes its host"
  assert_grep "GH_HOST=github.enterprise.test api graphql acme/widget/7" "$LOG" "the Enterprise query goes to its own host"
  mv "$HOME_DIR/config" "$HOME_DIR/config-own"
  ln -s "$MATE/config" "$HOME_DIR/config"
  : > "$LOG"
  run_preview --
  assert_equals unknown "$(disposition 'ticket enterprise')" "a symlinked config directory cannot authorize a host"
  assert_equals 1 "$(wc -l < "$LOG" | tr -d ' ')" "only the public GitHub ticket is queried"
  assert_no_grep "GH_HOST=github.enterprise.test" "$LOG" "an unauthorized Enterprise host is never queried"
  pass "the forge host is pinned and authorized only by the selected home"
}

test_receipt_contract_and_unknown_live_head() {
  setup receipts
  forge github.com 4 OPEN "$H_PEND"
  forge github.com 6 OPEN "$H_PEND"
  forge github.com 8 OPEN null
  forge github.com 9 CLOSED null
  ticket "$HOME_DIR/state" hollow "$URL/4" "$H_PEND"
  ticket "$HOME_DIR/state" native "$URL/6" "$H_PEND"
  ticket "$HOME_DIR/state" nohead "$URL/8" "$H_PEND"
  ticket "$HOME_DIR/state" closed-nohead "$URL/9" "$H_PEND"
  forge github.com 10 OPEN "$H_PEND"
  ticket "$HOME_DIR/state" noevent "$URL/10" "$H_PEND"
  receipt "$HOME_DIR/state" "{\"pr\":\"$URL/10\",\"head\":\"$H_PEND\",\"reviewer\":\"rv\",\"verdict\":\"merge\",\"refute\":{\"candidate\":{\"pr\":\"$URL/10\",\"head\":\"$H_PEND\"},\"event\":\"\"}}"
  printf 'github.old.test\n' > "$HOME_DIR/config/github-hosts"
  receipt "$HOME_DIR/state" "{\"pr\":\"$URL/4\",\"head\":\"$H_PEND\",\"reviewer\":\"rv\",\"verdict\":\"merge\",\"refute\":{}}"
  receipt "$HOME_DIR/state" "$(native "$URL/6" "$H_PEND")"
  receipt "$HOME_DIR/state" "{\"pr\":\"https://github.old.test/acme/widget/pull/888\",\"head\":\"$H_DONE\",\"reviewer\":\"rv\",\"verdict\":\"fix\"}"
  forge github.com 12 OPEN "$H_PEND"
  ticket "$HOME_DIR/state" unrelated "$URL/12" "$H_PEND"
  forge github.com 14 OPEN "$H_PEND"
  ticket "$HOME_DIR/state" conflict "$URL/14" "$H_PEND"
  receipt "$HOME_DIR/state" "{\"pr\":\"$URL/14\",\"head\":\"$H_PEND\",\"reviewer\":\"rv\",\"verdict\":\"fix\"}"
  receipt "$HOME_DIR/state" "{\"pr\":\"$URL/14\",\"head\":\"$H_PEND\",\"reviewer\":\"rv\",\"verdict\":\"maybe\"}"
  : > "$HOME_DIR/config/github-hosts"
  run_preview --
  assert_equals pending "$(disposition 'ticket unrelated')" "a receipt for a host no longer allowed never poisons unrelated reviews"
  assert_no_grep "github.old.test" "$LOG" "a receipt's disallowed host is never queried"
  assert_equals unknown "$(disposition 'ticket conflict')" "a malformed receipt beside a valid one for the same head is unknown"
  assert_equals unknown "$(disposition 'ticket hollow')" "a refute receipt without its evidence is not a review"
  assert_equals unknown "$(disposition 'ticket noevent')" "a refute receipt without its event hash is not a review"
  assert_equals reviewed "$(disposition 'ticket native')" "a complete native refute receipt is a review"
  assert_equals unknown "$(disposition 'ticket nohead')" "a missing live head is unknown, never pending"
  assert_contains "$OUT" "unknown    ticket nohead" "a missing live head stays unknown"
  assert_equals closed "$(disposition 'ticket closed-nohead')" "a closed pull request is waste even without a head"
  pass "receipts must meet the journal contract and a missing live head stays unknown"
}

test_pull_request_identity_ignores_url_casing() {
  setup identity
  forge github.com 4 OPEN "$H_PEND"
  ticket "$HOME_DIR/state" first 'https://GitHub.com/Acme/Widget/pull/4' "$H_PEND"
  ticket "$HOME_DIR/state" second 'https://github.com/acme/widget/pull/4' "$H_PEND"
  run_preview --
  expect_code 0 "$RC" "case-variant queue preview"
  assert_equals pending "$(disposition 'ticket first')" "the first PR identity is pending"
  assert_equals duplicate "$(disposition 'ticket second')" "URL casing does not create a second PR identity"
  assert_equals 1 "$(wc -l < "$LOG" | tr -d ' ')" "case variants share one forge observation"

  rm "$HOME_DIR/state/first.refute.json" "$HOME_DIR/state/second.refute.json"
  ticket "$HOME_DIR/state" receipt-case "$URL/4" "$H_PEND"
  receipt "$HOME_DIR/state" "{\"pr\":\"https://GitHub.com/Acme/Widget/pull/4\",\"head\":\"$H_PEND\",\"verdict\":\"fix\",\"reviewer\":\"rv\"}"
  run_preview --
  expect_code 0 "$RC" "case-variant receipt preview"
  assert_equals reviewed "$(disposition 'ticket receipt-case')" "a case-variant journal receipt suppresses review"
  pass "pull request identity is normalized for queue and receipt comparisons"
}

test_retired_reviewer_never_represents_a_duplicate() {
  setup retired
  forge github.com 30 OPEN "$H_PEND"
  # A retired scout keeps its dispatch record and report but no task record.
  ticket "$HOME_DIR/state" a-retired "$URL/30" "$H_PEND"
  mkdir -p "$HOME_DIR/data/a-retired"
  printf 'Refute blocked: evidence unavailable\n' > "$HOME_DIR/data/a-retired/report.md"
  ticket "$HOME_DIR/state" b-replacement "$URL/30" "$H_PEND"
  run_preview --
  expect_code 0 "$RC" "preview beside a retired reviewer"
  assert_equals pending "$(disposition 'ticket b-replacement')" "a replacement review is never a duplicate of a retired reviewer"
  # A reviewer that is still live keeps representing its candidate.
  printf 'kind=scout\n' > "$HOME_DIR/state/a-retired.meta"
  run_preview --
  assert_equals duplicate "$(disposition 'ticket b-replacement')" "a live earlier reviewer still represents the candidate"
  pass "a retired reviewer never represents a duplicate"
}

test_receipts_count_only_what_acceptance_counts() {
  setup acceptance
  local n
  for n in 20 21 22 23 24 25 27 28; do forge github.com "$n" OPEN "$H_PEND"; done
  ticket "$HOME_DIR/state" ordinary-merge "$URL/20" "$H_PEND"
  receipt "$HOME_DIR/state" "{\"pr\":\"$URL/20\",\"head\":\"$H_PEND\",\"verdict\":\"merge\",\"reviewer\":\"rv\"}"
  ticket "$HOME_DIR/state" partial-native "$URL/21" "$H_PEND"
  receipt "$HOME_DIR/state" "{\"pr\":\"$URL/21\",\"head\":\"$H_PEND\",\"reviewer\":\"rv\",\"verdict\":\"merge\",\"refute\":{\"candidate\":$(candidate "$URL/21" "$H_PEND"),\"event\":\"$EVENT\"}}"
  forge github.com 26 OPEN "$H_PEND"
  ticket "$HOME_DIR/state" no-generation "$URL/26" "$H_PEND"
  receipt "$HOME_DIR/state" "$(native "$URL/26" "$H_PEND" | sed 's/"generation":"1"/"generation":""/')"
  ticket "$HOME_DIR/state" task-a "$URL/22" "$H_PEND" task-a
  ticket "$HOME_DIR/state" task-b "$URL/22" "$H_PEND" task-b
  ticket "$HOME_DIR/state" task-c "$URL/23" "$H_PEND" task-c
  ticket "$HOME_DIR/state" task-d "$URL/23" "$H_PEND" task-d "$H_NEW"
  receipt "$HOME_DIR/state" "$(native "$URL/23" "$H_PEND" task-other)"
  ticket "$HOME_DIR/state" headless "$URL/24" "$H_PEND"
  receipt "$HOME_DIR/state" "{\"pr\":\"$URL/24\",\"verdict\":\"fix\",\"reviewer\":\"rv\"}"
  ticket "$HOME_DIR/state" unrelated "$URL/25" "$H_PEND"
  ticket "$HOME_DIR/state" missing-base "$URL/27" "$H_PEND"
  receipt "$HOME_DIR/state" "$(native "$URL/27" "$H_PEND" | sed "s/,\\\"base\\\":\\\"$H_OLD\\\"//")"
  ticket "$HOME_DIR/state" case-variant "$URL/28" "$H_PEND"
  receipt "$HOME_DIR/state" "{\"pr\":\"https://GitHub.com/Acme/Widget/pull/28\",\"head\":\"$H_PEND\",\"reviewer\":\"rv\",\"verdict\":\"merge\",\"refute\":{\"candidate\":$(candidate "$URL/28" "$H_PEND"),\"model\":\"gpt-5\",\"harness\":\"codex\",\"generation\":\"1\",\"ticket\":\"$EVENT\",\"report\":\"$EVENT\",\"event\":\"$EVENT\"}}"
  run_preview --
  expect_code 0 "$RC" "acceptance-aligned receipt preview"
  assert_equals pending "$(disposition 'ticket ordinary-merge')" "an ordinary merge verdict never stands in for a native refute review"
  assert_equals unknown "$(disposition 'ticket partial-native')" "a native receipt without its digests, model, harness, and generation is not a review"
  assert_equals unknown "$(disposition 'ticket no-generation')" "a native receipt without its generation is not a review"
  assert_equals pending "$(disposition 'ticket task-a')" "one task's review is pending"
  assert_equals pending "$(disposition 'ticket task-b')" "another task's review of the same head is not a duplicate"
  assert_equals reviewed "$(disposition 'ticket task-c')" "another task's receipt reviews the same pull request, head, and base"
  assert_equals pending "$(disposition 'ticket task-d')" "a receipt with a different base leaves the review pending"
  assert_equals unknown "$(disposition 'ticket headless')" "a receipt for this pull request without a head makes it unknown"
  assert_equals pending "$(disposition 'ticket unrelated')" "a headless receipt for another pull request never poisons this one"
  assert_equals unknown "$(disposition 'ticket missing-base')" "a native receipt without a base fails the receipt contract"
  assert_equals reviewed "$(disposition 'ticket case-variant')" "a case-variant native receipt matches the same pull request identity"
  pass "receipts count only what acceptance would count for the same candidate"
}

test_numeric_repository_name_stays_a_string() {
  setup numeric
  printf 'OPEN %s\n' "$H_PEND" > "$FORGE/github.com_acme_2048_4"
  ticket "$HOME_DIR/state" numeric "https://github.com/acme/2048/pull/4" "$H_PEND"
  run_preview --
  assert_equals pending "$(disposition 'ticket numeric')" "a numeric repository name is queried"
  assert_grep 'repository(owner:"acme",name:"2048")' "$LOG" "owner and repository are GraphQL string literals"
  pass "a numeric repository name stays a GraphQL string"
}

test_unknown_candidate_does_not_represent_duplicate() {
  setup unreadable-journal
  forge github.com 30 OPEN "$H_PEND"
  ticket "$HOME_DIR/state" first "$URL/30" "$H_PEND"
  ticket "$HOME_DIR/state" second "$URL/30" "$H_PEND"
  printf '{}\n' > "$HOME_DIR/state/review-verdicts.jsonl"
  chmod 666 "$HOME_DIR/state/review-verdicts.jsonl"
  run_preview --
  assert_equals unknown "$(disposition 'ticket first')" "the first candidate has an unreadable journal"
  assert_equals unknown "$(disposition 'ticket second')" "an unknown candidate never makes a later row a duplicate"
  pass "unknown candidates never represent duplicates"
}

test_incomplete_candidate_base_is_unknown_before_forge() {
  setup missing-base
  forge github.com 31 OPEN "$H_PEND"
  ticket "$HOME_DIR/state" no-base "$URL/31" "$H_PEND"
  sed "s/,\"base\":\"$H_OLD\"//" "$HOME_DIR/state/no-base.refute.json" > "$T/no-base.json"
  mv "$T/no-base.json" "$HOME_DIR/state/no-base.refute.json"
  run_preview --
  assert_equals unknown "$(disposition 'ticket no-base')" "a dispatch candidate without a base is incomplete"
  assert_no_grep '/widget/31' "$LOG" "an incomplete candidate is rejected before forge lookup"
  pass "incomplete candidates are unknown before forge lookup"
}

test_unusable_home_fails_without_its_path() {
  setup unusable
  RC=0
  env PATH="$PATH_FAKE" FM_HOME="$T/missing-home" python3 "$PREVIEW" > "$T/out" 2> "$T/err" || RC=$?
  expect_code 1 "$RC" "missing state directory"
  assert_no_grep "$T" "$T/err" "the error never prints the home path"
  ticket "$HOME_DIR/state" hidden "$URL/4" "$H_PEND"
  chmod 311 "$HOME_DIR/state"
  # A process that can bypass directory read permission (root, or mapped root
  # under unshare) still lists the directory, so the case only applies without it.
  if python3 -c 'import os, sys; os.listdir(sys.argv[1])' "$HOME_DIR/state" 2>/dev/null; then
    chmod 755 "$HOME_DIR/state"
    printf '# skip unlistable state case: this process can list a mode 311 directory\n'
  else
    RC=0
    env PATH="$PATH_FAKE" FM_HOME="$HOME_DIR" python3 "$PREVIEW" > "$T/out" 2> "$T/err" || RC=$?
    chmod 755 "$HOME_DIR/state"
    expect_code 1 "$RC" "a state directory that cannot be listed"
    assert_no_grep "no pending reviews" "$T/out" "an unlistable queue is never reported as empty"
    assert_no_grep "$T" "$T/err" "the listing error never prints the home path"
  fi
  RC=0
  env PATH="$PATH_FAKE" FM_HOME="$HOME_DIR" python3 "$PREVIEW" --launch > /dev/null 2>&1 || RC=$?
  expect_code 2 "$RC" "unknown argument"
  pass "an unusable home fails without printing its path"
}

fm_test_run \
  test_each_disposition_from_pending_dispatch_records \
  test_preview_is_read_only \
  test_selected_home_boundary_is_never_crossed \
  test_ambient_tasks_axi_config_is_never_read \
  test_forge_host_is_pinned_and_selected_home_authorized \
  test_receipt_contract_and_unknown_live_head \
  test_pull_request_identity_ignores_url_casing \
  test_retired_reviewer_never_represents_a_duplicate \
  test_receipts_count_only_what_acceptance_counts \
  test_numeric_repository_name_stays_a_string \
  test_unknown_candidate_does_not_represent_duplicate \
  test_incomplete_candidate_base_is_unknown_before_forge \
  test_unusable_home_fails_without_its_path
