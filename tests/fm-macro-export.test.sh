#!/usr/bin/env bash
# Behavior tests for bin/fm-macro-export.sh: the read-only JSON export of the
# backlog and open captain holds for an external view.
#
# Each case builds a fixture home, writes its backlog through bin/fm-tasks-axi.sh
# and bin/fm-captain-hold.sh, runs the exporter, and checks its JSON. The suite
# proves that a missing or empty config/macro-mirror exports nothing without
# reading the backlog, that only allowlisted projects reach the output, that a
# held item carries its question and options, and that a run writes nothing.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPORT="$ROOT/bin/fm-macro-export.sh"
AXI="$ROOT/bin/fm-tasks-axi.sh"
HOLD="$ROOT/bin/fm-captain-hold.sh"
TMP_ROOT=$(fm_test_tmproot fm-macro-export)

# The developer shell may pin any of these; each case states its own layout.
unset TASKS_AXI_FILE TASKS_AXI_BACKEND FM_HOME FM_ROOT_OVERRIDE \
  FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE

HAVE_TASKS_AXI=0
command -v tasks-axi >/dev/null 2>&1 && HAVE_TASKS_AXI=1

make_home() {  # <name>; prints the home directory
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/data" "$home/state" "$home/config"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  printf '%s\n' "$home"
}

in_home() {  # <home> <command> [args...]
  local home=$1
  shift
  FM_HOME="$home" bash "$@"
}

# A home whose backlog cannot be read: the wrapper refuses a symlinked backlog.
# An exporter that consulted the backlog here would fail instead of printing.
make_unreadable_backlog_home() {  # <name>
  local home
  home=$(make_home "$1")
  mv "$home/data/backlog.md" "$home/data/real-backlog.md"
  ln -s real-backlog.md "$home/data/backlog.md"
  printf '%s\n' "$home"
}

seed_backlog() {  # <home>
  local home=$1
  in_home "$home" "$AXI" add al-queued "alpha queued" --repo alpha >/dev/null || fail "seed al-queued"
  in_home "$home" "$AXI" add al-flight "alpha in flight" --repo alpha >/dev/null || fail "seed al-flight"
  in_home "$home" "$AXI" start al-flight >/dev/null || fail "start al-flight"
  in_home "$home" "$AXI" add al-done "alpha done" --repo alpha >/dev/null || fail "seed al-done"
  in_home "$home" "$AXI" "done" al-done >/dev/null || fail "done al-done"
  in_home "$home" "$AXI" add al-call "alpha captain call" --repo alpha >/dev/null || fail "seed al-call"
  in_home "$home" "$HOLD" hold al-call \
    --reason $'Which database? (a) postgres, managed\n(b) "sqlite" local' >/dev/null \
    || fail "captain hold al-call"
  in_home "$home" "$AXI" add al-wait "alpha waiting" --repo alpha >/dev/null || fail "seed al-wait"
  in_home "$home" "$AXI" hold al-wait --reason "upstream release" >/dev/null || fail "plain hold al-wait"
  in_home "$home" "$AXI" add be-secret "beta confidential" --repo beta >/dev/null || fail "seed be-secret"
  in_home "$home" "$HOLD" hold be-secret --reason "beta client question" >/dev/null \
    || fail "captain hold be-secret"
  in_home "$home" "$AXI" add no-repo "no project row" >/dev/null || fail "seed no-repo"
  in_home "$home" "$AXI" add ga-one "gamma one" --repo gamma >/dev/null || fail "seed ga-one"
}

test_missing_config_exports_nothing() {
  local home out rc
  home=$(make_unreadable_backlog_home missing)
  out=$(in_home "$home" "$EXPORT")
  rc=$?
  expect_code 0 "$rc" "missing config/macro-mirror"
  assert_equals '{"schema":"fm-macro-export.v1","projects":[],"items":[]}' \
    "$(printf '%s' "$out" | jq -c .)" "a missing allowlist must export nothing"
  pass "a missing config/macro-mirror exports nothing and never reads the backlog"
}

test_empty_config_exports_nothing() {
  local home out rc
  home=$(make_unreadable_backlog_home empty)
  printf '# no projects mirrored yet\n\n   \n' > "$home/config/macro-mirror"
  out=$(in_home "$home" "$EXPORT")
  rc=$?
  expect_code 0 "$rc" "comment-only config/macro-mirror"
  assert_equals '[]' "$(printf '%s' "$out" | jq -c .items)" "a comment-only allowlist must export nothing"
  : > "$home/config/macro-mirror"
  out=$(in_home "$home" "$EXPORT")
  rc=$?
  expect_code 0 "$rc" "empty config/macro-mirror"
  assert_equals '[]' "$(printf '%s' "$out" | jq -c .items)" "an empty allowlist must export nothing"
  pass "an empty or comment-only config/macro-mirror exports nothing"
}

test_allowlist_filters_projects() {
  local home out rc
  home=$(make_home filter)
  seed_backlog "$home"
  printf '# mirrored projects\n  alpha  \ngamma # public\n' > "$home/config/macro-mirror"
  out=$(in_home "$home" "$EXPORT")
  rc=$?
  expect_code 0 "$rc" "allowlisted export"
  assert_equals '["alpha","gamma"]' "$(printf '%s' "$out" | jq -c .projects)" "projects list"
  assert_equals 'al-flight al-queued al-call al-wait ga-one al-done' \
    "$(printf '%s' "$out" | jq -r '[.items[].id] | join(" ")')" "exported ids and order"
  assert_not_contains "$out" "beta" "a project missing from the allowlist leaked"
  assert_not_contains "$out" "no-repo" "a row with no project leaked"
  assert_equals 'in_flight queued held held queued done' \
    "$(printf '%s' "$out" | jq -r '[.items[].state] | join(" ")')" "item states"
  assert_equals 'alpha' "$(printf '%s' "$out" | jq -r '.items[] | select(.id == "al-flight") | .project')" \
    "item project"
  assert_equals 'alpha in flight' "$(printf '%s' "$out" | jq -r '.items[] | select(.id == "al-flight") | .title')" \
    "item title"
  pass "only allowlisted projects are exported, with id, title, project, and state"
}

test_held_item_fields() {
  local home out call wait
  home=$(make_home held)
  seed_backlog "$home"
  printf 'alpha\n' > "$home/config/macro-mirror"
  out=$(in_home "$home" "$EXPORT") || fail "held export failed"
  call=$(printf '%s' "$out" | jq -c '.items[] | select(.id == "al-call") | .hold')
  assert_equals 'true' "$(printf '%s' "$call" | jq -r .captain)" "an open captain call must say captain"
  assert_equals 'captain' "$(printf '%s' "$call" | jq -r .kind)" "captain hold kind"
  assert_equals $'Which database? (a) postgres, managed\n(b) "sqlite" local' \
    "$(printf '%s' "$call" | jq -r .question)" "the question and options must survive verbatim"
  assert_equals 'null' "$(printf '%s' "$call" | jq -c .until)" "no deferral date"
  wait=$(printf '%s' "$out" | jq -c '.items[] | select(.id == "al-wait") | .hold')
  assert_equals 'false' "$(printf '%s' "$wait" | jq -r .captain)" "a plain hold is not a captain call"
  assert_equals 'upstream release' "$(printf '%s' "$wait" | jq -r .question)" "plain hold reason"
  assert_equals 'null' "$(printf '%s' "$out" | jq -c '.items[] | select(.id == "al-queued") | .hold')" \
    "an unheld item carries no hold"
  pass "held items carry the hold question, options, kind, and captain flag"
}

test_export_writes_nothing() {
  local home before after
  home=$(make_home readonly)
  seed_backlog "$home"
  printf 'alpha\n' > "$home/config/macro-mirror"
  before=$(cd "$home" && find . -print0 | sort -z | xargs -0 ls -ld --time-style=+%s.%N 2>/dev/null; \
    find . -type f -print0 | sort -z | xargs -0 cksum)
  in_home "$home" "$EXPORT" >/dev/null || fail "export failed"
  after=$(cd "$home" && find . -print0 | sort -z | xargs -0 ls -ld --time-style=+%s.%N 2>/dev/null; \
    find . -type f -print0 | sort -z | xargs -0 cksum)
  assert_equals "$before" "$after" "the export changed the home"
  pass "an export leaves the home byte-for-byte unchanged"
}

test_rejects_arguments() {
  local home rc
  home=$(make_home args)
  in_home "$home" "$EXPORT" --push >/dev/null 2>&1
  rc=$?
  expect_code 2 "$rc" "unknown argument"
  pass "the exporter refuses unknown arguments"
}

test_network_isolated_export_matches() {
  local home normal isolated rc
  home=$(make_home network-isolated)
  seed_backlog "$home"
  printf 'alpha\n' > "$home/config/macro-mirror"
  normal=$(in_home "$home" "$EXPORT") || fail "normal export failed"
  isolated=$(unshare -rn env FM_HOME="$home" bash "$EXPORT")
  rc=$?
  expect_code 0 "$rc" "network-isolated export"
  assert_equals "$(printf '%s' "$normal" | jq -cS .)" \
    "$(printf '%s' "$isolated" | jq -cS .)" \
    "network isolation changed the exported document"
  pass "network-isolated export matches normal JSON"
}

if [ "$HAVE_TASKS_AXI" = 1 ]; then
  # A host can ship unshare yet refuse user or network namespaces, so probe
  # the exact capability; once the probe passes, an export failure is fatal.
  if unshare -rn true >/dev/null 2>&1; then
    fm_test_run test_missing_config_exports_nothing test_empty_config_exports_nothing \
      test_allowlist_filters_projects test_held_item_fields test_export_writes_nothing \
      test_rejects_arguments test_network_isolated_export_matches
  else
    echo "skip: unshare -rn unavailable on this host; network-isolated export case not run"
    fm_test_run test_missing_config_exports_nothing test_empty_config_exports_nothing \
      test_allowlist_filters_projects test_held_item_fields test_export_writes_nothing \
      test_rejects_arguments
  fi
else
  echo "skip: tasks-axi not found; backlog export cases not run"
  fm_test_run test_missing_config_exports_nothing test_empty_config_exports_nothing \
    test_rejects_arguments
fi
