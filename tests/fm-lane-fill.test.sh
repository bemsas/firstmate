#!/usr/bin/env bash
# Tests for bin/fm-lane-fill.sh, the opt-in dispatcher that starts Claude builders
# on named, merge-bound backlog tasks up to the configured lane capacity and
# closes idle panes through bin/fm-pane-retire.sh.
#
# Each case runs the script from a bin/ of symlinks in which fm-capacity.sh,
# fm-tasks-axi.sh, fm-spawn.sh, and fm-pane-retire.sh are recording stand-ins,
# so no case launches, closes, or reads a real worker, pane, or backlog tool.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-lane-fill)

# make_case <name>: a home with config/lane-capacity, a dry-run config, one
# registered project clone (app, direct-PR +yolo), and stand-ins serving a
# capacity verdict of 2 free lanes and an empty ready list. Echoes the case.
make_case() {
  local name=$1 dir f
  dir="$TMP_ROOT/$name"
  mkdir -p "$dir/home/state" "$dir/home/config" "$dir/home/data" "$dir/home/projects/app" "$dir/home/projects/other" "$dir/bin"
  printf '%s\n' 4 > "$dir/home/config/lane-capacity"
  printf '%s\n' dry-run > "$dir/home/config/lane-fill"
  printf '%s\n' '# Projects' '' \
    '- app [direct-PR +yolo] - the app (added 2026-12-01)' \
    '- other [no-mistakes] - another (added 2026-12-01)' > "$dir/home/data/projects.md"
  for f in "$ROOT"/bin/*; do
    [ -f "$f" ] || continue
    ln -s "$f" "$dir/bin/$(basename "$f")"
  done
  rm -f "$dir/bin/fm-capacity.sh" "$dir/bin/fm-tasks-axi.sh" "$dir/bin/fm-spawn.sh" "$dir/bin/fm-pane-retire.sh"
  cat > "$dir/bin/fm-capacity.sh" <<SH
#!/usr/bin/env bash
[ "\$1" = --json ] || exit 2
cat '$dir/capacity.json'
SH
  cat > "$dir/bin/fm-tasks-axi.sh" <<SH
#!/usr/bin/env bash
[ "\$1" = ready ] || exit 2
cat '$dir/ready.txt'
SH
  cat > "$dir/bin/fm-spawn.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$dir/spawn.args'
rc=0
[ ! -f '$dir/spawn.rc' ] || rc=\$(cat '$dir/spawn.rc')
[ "\$rc" -ne 75 ] || echo "deferred: task \$1 was not launched" >&2
[ "\$rc" -eq 0 ] || [ "\$rc" -eq 75 ] || echo "error: spawn refused for \$1" >&2
[ "\$rc" -ne 0 ] || printf 'kind=ship\n' > "\$FM_HOME/state/\$1.meta"
exit "\$rc"
SH
  cat > "$dir/bin/fm-pane-retire.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$dir/retire.args'
# One-shot: each canned close is reported by exactly one pass.
if mv '$dir/retire.out' '$dir/retire.out.used' 2>/dev/null; then cat '$dir/retire.out.used'; fi
SH
  chmod +x "$dir/bin/fm-capacity.sh" "$dir/bin/fm-tasks-axi.sh" "$dir/bin/fm-spawn.sh" "$dir/bin/fm-pane-retire.sh"
  capacity "$dir" true 2
  printf '%s\n' 'count: 0' 'ready[0]{id,state,kind,repo,title}:' > "$dir/ready.txt"
  printf '%s\n' "$dir"
}

capacity() {  # <case> <admit> <free> [target]: claude quota runway through_reset
  printf '{"cap":{"target":%s},"lanes":{"count":0},"quota":{"provider":"claude","runway":"through_reset"},"verdict":{"admit":%s,"free_lanes":%s,"reasons":[]}}\n' \
    "${4:-4}" "$2" "$3" > "$1/capacity.json"
}

ready_rows() {  # <case> <row>...: rows are id,kind,repo
  local dir=$1 row
  shift
  {
    printf 'count: %s\n' "$#"
    printf 'ready[%s]{id,state,kind,repo,title}:\n' "$#"
    for row in "$@"; do
      IFS=, read -r id kind repo <<< "$row"
      printf '  %s,queued,%s,%s,"Title, with a comma"\n' "$id" "$kind" "$repo"
    done
    printf '%s\n' 'ready_public_followups: 0 delivery-ready obligations' 'help[1]:' '  - Run tasks-axi start <id>'
  } > "$dir/ready.txt"
}

brief() {  # <case> <id> [mode] [base]
  mkdir -p "$1/home/data/$2"
  {
    printf '# Task\nDo it.\n\n# Setup\n'
    [ -z "${4:-}" ] || printf 'Base branch: %s\n' "$4"
    printf '\n# Definition of done\n'
    [ "${3-direct-PR}" = none ] || printf 'Delivery contract: mode=%s upstream-consent=github.com/o/r\n' "${3:-direct-PR}"
  } > "$1/home/data/$2/brief.md"
}

SCAN_RC=0
scan() {  # <case> [env...]
  local dir=$1
  shift
  SCAN_RC=0
  env "FM_HOME=$dir/home" "$@" \
    bash "$dir/bin/fm-lane-fill.sh" scan > "$dir/stdout" 2> "$dir/stderr" </dev/null || SCAN_RC=$?
}

log_of() { cat "$1/home/state/lane-fill.log" 2>/dev/null || true; }
spawns_of() { cat "$1/spawn.args" 2>/dev/null || true; }

live() { printf '%s\n' live > "$1/home/config/lane-fill"; }

test_off_and_invalid_config() {
  local dir
  dir=$(make_case off)
  rm "$dir/home/config/lane-fill"
  brief "$dir" t1
  ready_rows "$dir" t1,ship,app
  scan "$dir"
  expect_code 0 "$SCAN_RC" "off: scan"
  assert_absent "$dir/home/state/lane-fill.log" "off: logged while off"
  assert_absent "$dir/spawn.args" "off: launched while off"

  dir=$(make_case invalid)
  printf '%s\n' 'live dry-run' > "$dir/home/config/lane-fill"
  scan "$dir"
  expect_code 2 "$SCAN_RC" "invalid: a two-word config must be refused"
  assert_contains "$(cat "$dir/stderr")" "lane fill is inert" "invalid: no explanation"
  pass "lane fill is inert unless config/lane-fill holds one valid word"
}

test_dry_run_logs_once_and_launches_nothing() {
  local dir
  dir=$(make_case dry-run)
  brief "$dir" t1
  ready_rows "$dir" t1,ship,app
  scan "$dir"
  scan "$dir"
  assert_contains "$(log_of "$dir")" "would start t1 $dir/home/projects/app --mode direct-PR --yolo on --upstream-consent=github.com/o/r --harness claude" \
    "dry-run: planned launch not logged"
  assert_equals 1 "$(grep -c 'would start t1' "$dir/home/state/lane-fill.log")" "dry-run: the plan was logged every pass"
  assert_absent "$dir/spawn.args" "dry-run: a worker was launched"
  assert_absent "$dir/retire.args" "dry-run: a pane close was attempted"
  assert_equals "" "$(cat "$dir/stdout")" "dry-run: printed a wake line"
  pass "dry-run logs each planned launch once and launches or closes nothing"
}

test_live_fills_only_named_merge_bound_ships_up_to_capacity() {
  local dir
  dir=$(make_case live-fill)
  live "$dir"
  brief "$dir" scout1
  brief "$dir" nobrief-skip
  rm -r "$dir/home/data/nobrief-skip"
  brief "$dir" nocontract none
  brief "$dir" running
  fm_write_meta "$dir/home/state/running.meta" "kind=ship"
  brief "$dir" noproject
  brief "$dir" t1 direct-PR dev
  brief "$dir" t2 no-mistakes
  brief "$dir" t3
  ready_rows "$dir" scout1,scout,app nobrief-skip,ship,app nocontract,ship,app running,ship,app \
    noproject,ship,missing t1,ship,app t2,ship,other t3,ship,app
  scan "$dir"
  expect_code 0 "$SCAN_RC" "live: scan"
  assert_equals "t1 $dir/home/projects/app --mode direct-PR --yolo on --upstream-consent=github.com/o/r --base-branch dev --harness claude
t2 $dir/home/projects/other --mode no-mistakes --yolo off --upstream-consent=github.com/o/r --harness claude" "$(spawns_of "$dir")" \
    "live: wrong launches (only named merge-bound ships, in order, up to 2 free lanes)"
  assert_contains "$(log_of "$dir")" "skip nobrief-skip: no prepared brief" "live: missing brief not named"
  assert_contains "$(log_of "$dir")" "skip nocontract: the brief has no merge-bound Delivery contract line" \
    "live: missing delivery contract not named"
  assert_contains "$(log_of "$dir")" "skip noproject: project missing has no clone" "live: missing project not named"
  assert_not_contains "$(log_of "$dir")" "scout1" "live: a scout was considered"
  assert_not_contains "$(spawns_of "$dir")" "running" "live: a task with a record was launched again"
  assert_contains "$(cat "$dir/stdout")" "lane-fill: started 2, failed 0, closed 0 idle pane(s)" "live: no summary wake"
  assert_equals "--apply" "$(cat "$dir/retire.args")" "live: idle panes were not closed through fm-pane-retire --apply"
  pass "live launches only ready, named, merge-bound ship tasks, in order, up to the free lanes"
}

test_capacity_gates() {
  local dir
  dir=$(make_case cap-closed)
  live "$dir"
  brief "$dir" t1
  ready_rows "$dir" t1,ship,app
  capacity "$dir" false 3
  scan "$dir"
  assert_absent "$dir/spawn.args" "cap-closed: launched while the verdict does not admit"

  dir=$(make_case cap-full)
  live "$dir"
  brief "$dir" t1
  ready_rows "$dir" t1,ship,app
  capacity "$dir" true 0
  scan "$dir"
  assert_absent "$dir/spawn.args" "cap-full: launched with no free lane"

  dir=$(make_case cap-none)
  live "$dir"
  rm "$dir/home/config/lane-capacity"
  brief "$dir" t1
  ready_rows "$dir" t1,ship,app
  scan "$dir"
  assert_absent "$dir/spawn.args" "cap-none: launched with no configured lane capacity"
  assert_contains "$(log_of "$dir")" "no config/lane-capacity" "cap-none: reason not logged"

  dir=$(make_case cap-unreadable)
  live "$dir"
  brief "$dir" t1
  ready_rows "$dir" t1,ship,app
  printf 'not json\n' > "$dir/capacity.json"
  scan "$dir"
  assert_absent "$dir/spawn.args" "cap-unreadable: launched on an unreadable verdict"
  pass "nothing launches without an admitting verdict, a free lane, and a configured capacity"
}

test_dispatch_resolution() {
  local dir
  dir=$(make_case dispatch)
  live "$dir"
  printf '{}\n' > "$dir/home/config/crew-dispatch.json"
  brief "$dir" t1
  brief "$dir" t2
  brief "$dir" t3
  printf '{"task":"t1","status":"clear","profile":{"harness":"codex","model":"gpt"}}\n' > "$dir/home/data/t1/dispatch-resolution.json"
  printf '{"task":"t2","status":"clear","profile":{"harness":"claude","model":"claude-opus-5-5","effort":"high"}}\n' \
    > "$dir/home/data/t2/dispatch-resolution.json"
  ready_rows "$dir" t1,ship,app t2,ship,app t3,ship,app
  scan "$dir"
  assert_equals "t2 $dir/home/projects/app --mode direct-PR --yolo on --upstream-consent=github.com/o/r --harness claude --model claude-opus-5-5 --effort high" \
    "$(spawns_of "$dir")" "dispatch: only a clear claude selection launches, with its model and effort"
  assert_contains "$(log_of "$dir")" "skip t1: crew dispatch is active and its resolution does not select claude" \
    "dispatch: non-claude selection not named"
  assert_contains "$(log_of "$dir")" "skip t3: crew dispatch is active" "dispatch: missing resolution not named"
  printf '{"task":"t1","status":"clear","profile":{"harness":"claude"}}\n' > "$dir/home/data/t1/dispatch-resolution.json"
  scan "$dir"
  scan "$dir"
  assert_equals "t1 $dir/home/projects/app --mode direct-PR --yolo on --upstream-consent=github.com/o/r --harness claude" "$(sed -n 2p "$dir/spawn.args")" \
    "dispatch: a skipped task did not launch once its resolution selected claude"
  assert_equals 1 "$(grep -c 'skip t3:' "$dir/home/state/lane-fill.log")" "dispatch: the same skip was logged every pass"
  pass "with crew dispatch active only a clear claude resolution launches, with its model and effort"
}

test_deferral_and_failure_limit() {
  local dir
  dir=$(make_case deferred)
  live "$dir"
  brief "$dir" t1
  brief "$dir" t3
  ready_rows "$dir" t1,ship,app t3,ship,app
  printf '75\n' > "$dir/spawn.rc"
  scan "$dir"
  assert_equals 1 "$(wc -l < "$dir/spawn.args" | tr -d ' ')" "deferred: starting went on after a deferral"
  assert_contains "$(log_of "$dir")" "deferred t1: deferred: task t1 was not launched" "deferred: not logged"
  assert_contains "$(cat "$dir/stdout")" "deferred by the host or lane gate" "deferred: no summary"
  assert_equals "" "$(cat "$dir/home/state/.lane-fill.failures" 2>/dev/null)" "deferred: a deferral counted as a failed start"

  dir=$(make_case failure-limit)
  live "$dir"
  brief "$dir" t1
  ready_rows "$dir" t1,ship,app
  printf '1\n' > "$dir/spawn.rc"
  scan "$dir"
  assert_contains "$(log_of "$dir")" "start failed t1 (1/2): error: spawn refused for t1" "failure-limit: first failure not logged"
  scan "$dir"
  assert_contains "$(log_of "$dir")" "gave up t1 after 2 failed starts" "failure-limit: no give-up after two failures"
  assert_contains "$(cat "$dir/stdout")" "gave up on 1 task(s)" "failure-limit: the give-up did not wake"
  scan "$dir"
  assert_equals 2 "$(wc -l < "$dir/spawn.args" | tr -d ' ')" "failure-limit: started again after giving up"
  brief "$dir" t1 direct-PR main
  scan "$dir"
  assert_equals 3 "$(wc -l < "$dir/spawn.args" | tr -d ' ')" "failure-limit: a changed brief was not tried again"
  assert_absent "$dir/home/state/lane-fill.claims/t1" "failure-limit: the claim outlived its start"

  dir=$(make_case failure-limit-env)
  live "$dir"
  brief "$dir" t1
  ready_rows "$dir" t1,ship,app
  printf '1\n' > "$dir/spawn.rc"
  scan "$dir" FM_LANE_FILL_MAX_FAILURES=1
  scan "$dir" FM_LANE_FILL_MAX_FAILURES=1
  assert_equals 1 "$(wc -l < "$dir/spawn.args" | tr -d ' ')" "failure-limit-env: the limit was not configurable"
  pass "a deferral ends the pass uncounted, and a brief is given up after its failure limit until it changes"
}

test_quota_gate() {
  local dir runway
  for runway in exhausted_now unknown none; do
    dir=$(make_case "quota-$runway")
    live "$dir"
    brief "$dir" t1
    ready_rows "$dir" t1,ship,app
    if [ "$runway" = none ]; then
      jq '.quota = null' "$dir/capacity.json" > "$dir/c.tmp" && mv "$dir/c.tmp" "$dir/capacity.json"
    else
      jq --arg r "$runway" '.quota.runway = $r' "$dir/capacity.json" > "$dir/c.tmp" && mv "$dir/c.tmp" "$dir/capacity.json"
    fi
    scan "$dir"
    scan "$dir"
    assert_absent "$dir/spawn.args" "quota-$runway: started without usable claude quota"
    assert_equals 1 "$(grep -c '^.* hold: ' "$dir/home/state/lane-fill.log")" "quota-$runway: the hold was not logged exactly once"
  done
  dir=$(make_case quota-projected)
  live "$dir"
  brief "$dir" t1
  ready_rows "$dir" t1,ship,app
  jq '.quota.runway = "projected_exhaustion"' "$dir/capacity.json" > "$dir/c.tmp" && mv "$dir/c.tmp" "$dir/capacity.json"
  scan "$dir"
  assert_present "$dir/spawn.args" "quota-projected: a runway that lasts until exhaustion was refused"
  pass "starts need a claude quota runway of through_reset or projected_exhaustion"
}

test_daily_start_cap() {
  local dir day
  day=$(date -u +%Y-%m-%d)
  dir=$(make_case daily-cap)
  live "$dir"
  capacity "$dir" true 3 2
  brief "$dir" t1
  brief "$dir" t2
  brief "$dir" t3
  printf '%s old1\n%s old2\n%s old3\n' "$day" "$day" "$day" > "$dir/home/state/.lane-fill.starts"
  printf '2020-01-01 ancient\n' >> "$dir/home/state/.lane-fill.starts"
  ready_rows "$dir" t1,ship,app t2,ship,app t3,ship,app
  scan "$dir"
  assert_equals "t1" "$(cut -d' ' -f1 "$dir/spawn.args")" "daily-cap: starts went past twice the lane target of 2"
  assert_not_contains "$(cat "$dir/home/state/.lane-fill.starts")" "2020-01-01" "daily-cap: an old day was kept"
  scan "$dir"
  assert_equals 1 "$(wc -l < "$dir/spawn.args" | tr -d ' ')" "daily-cap: started past the cap"
  assert_contains "$(log_of "$dir")" "hold: daily start cap reached (4 of 4)" "daily-cap: the cap was not logged"
  scan "$dir" FM_LANE_FILL_DAILY_CAP=6
  assert_equals 3 "$(wc -l < "$dir/spawn.args" | tr -d ' ')" "daily-cap: the override did not raise the cap"
  pass "starts per UTC day stay under twice the lane target unless overridden"
}

test_claim_held_by_a_live_holder() {
  local dir pid
  dir=$(make_case claim)
  live "$dir"
  brief "$dir" t1
  brief "$dir" t2
  ready_rows "$dir" t1,ship,app t2,ship,app
  sleep 30 &
  pid=$!
  mkdir -p "$dir/home/state/lane-fill.claims/t1"
  printf '%s\n' "$pid" > "$dir/home/state/lane-fill.claims/t1/pid"
  mkdir -p "$dir/home/state/lane-fill.claims/t2"
  printf '%s\n' 999999 > "$dir/home/state/lane-fill.claims/t2/pid"
  scan "$dir"
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  assert_equals "t2" "$(cut -d' ' -f1 "$dir/spawn.args")" "claim: a live claim was ignored or a dead one was not taken over"
  assert_contains "$(log_of "$dir")" "skip t1: another dispatcher holds its claim" "claim: the held claim was not logged"
  pass "a start takes the task's claim first; a live claim is respected and a dead one taken over"
}

test_loop_and_ensure() {
  local dir i pid
  dir=$(make_case loop)
  live "$dir"
  brief "$dir" t1
  ready_rows "$dir" t1,ship,app
  printf 'closed t9 idle-agent\n' > "$dir/retire.out"
  : > "$dir/relayed"
  # Whichever ensure call drains the summary, collect every call's output.
  env "FM_HOME=$dir/home" FM_LANE_FILL_INTERVAL=1 bash "$dir/bin/fm-lane-fill.sh" ensure >> "$dir/relayed" 2>&1 </dev/null
  for i in $(seq 1 50); do
    grep -q 'lane-fill: started' "$dir/relayed" && break
    sleep 0.1
    env "FM_HOME=$dir/home" bash "$dir/bin/fm-lane-fill.sh" ensure >> "$dir/relayed" 2>&1 </dev/null
  done
  pid=$(cat "$dir/home/state/.lane-fill.loop" 2>/dev/null)
  assert_present "$dir/home/state/.lane-fill.loop" "loop: ensure did not start the dispatcher"
  assert_equals "t1 $dir/home/projects/app --mode direct-PR --yolo on --upstream-consent=github.com/o/r --harness claude" "$(spawns_of "$dir")" \
    "loop: the dispatcher did not start the ready task"
  assert_equals "lane-fill: started 1, failed 0, closed 1 idle pane(s); see state/lane-fill.log" "$(cat "$dir/relayed")" \
    "loop: the summary was not relayed exactly once"
  # Later passes have nothing to report (t1 has a record, the close was one-shot).
  sleep 2
  env "FM_HOME=$dir/home" bash "$dir/bin/fm-lane-fill.sh" ensure > "$dir/stdout" 2>&1 </dev/null
  assert_equals "" "$(cat "$dir/stdout")" "loop: a drained summary was relayed again"
  assert_equals "$pid" "$(cat "$dir/home/state/.lane-fill.loop")" "loop: ensure started a second dispatcher"
  rm "$dir/home/config/lane-fill"
  for i in $(seq 1 50); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null
    fail "loop: the dispatcher kept running after config/lane-fill was removed"
  fi
  assert_absent "$dir/home/state/.lane-fill.loop" "loop: the pid file outlived the dispatcher"
  pass "ensure starts one 60-second dispatcher, relays its summary once, and the loop stops when switched off"
}

test_ship_branch_prefix() {
  local dir
  dir=$(make_case prefix)
  live "$dir"
  capacity "$dir" true 4
  brief "$dir" t1
  brief "$dir" t2
  brief "$dir" t3
  brief "$dir" t4
  printf 'Ship branch: fm/t1\n' >> "$dir/home/data/t1/brief.md"
  printf 'Ship branch: team/t2\n' >> "$dir/home/data/t2/brief.md"
  printf 'Ship branch: t3\n' >> "$dir/home/data/t3/brief.md"
  printf 'Ship branch: team/other\n' >> "$dir/home/data/t4/brief.md"
  ready_rows "$dir" t1,ship,app t2,ship,app t3,ship,app t4,ship,app
  scan "$dir"
  assert_equals "t1 $dir/home/projects/app --mode direct-PR --yolo on --upstream-consent=github.com/o/r --harness claude
t2 $dir/home/projects/app --mode direct-PR --yolo on --upstream-consent=github.com/o/r --branch-prefix=team/ --harness claude
t3 $dir/home/projects/app --mode direct-PR --yolo on --upstream-consent=github.com/o/r --branch-prefix= --harness claude" "$(spawns_of "$dir")" \
    "prefix: the brief's ship-branch prefix was not forwarded"
  assert_contains "$(log_of "$dir")" "skip t4: the brief's ship branch does not end with the task id" \
    "prefix: a mismatched ship branch was not skipped"
  pass "a brief's non-default ship-branch prefix, empty included, reaches fm-spawn"
}

test_consent_and_claude_accounts() {
  local dir
  dir=$(make_case consent)
  live "$dir"
  brief "$dir" t1
  ready_rows "$dir" t1,ship,app
  scan "$dir"
  assert_equals "t1 $dir/home/projects/app --mode direct-PR --yolo on --upstream-consent=github.com/o/r --harness claude" \
    "$(spawns_of "$dir")" "consent: the brief's upstream-consent was not forwarded"

  dir=$(make_case accounts)
  live "$dir"
  printf 'ordinary\n' > "$dir/home/config/claude-accounts"
  brief "$dir" t1
  ready_rows "$dir" t1,ship,app
  scan "$dir"
  scan "$dir"
  assert_absent "$dir/spawn.args" "accounts: started without an --account choice"
  assert_equals 1 "$(grep -c 'hold: config/claude-accounts is declared' "$dir/home/state/lane-fill.log")" \
    "accounts: the hold was not logged exactly once"
  assert_equals "" "$(cat "$dir/home/state/.lane-fill.failures" 2>/dev/null)" "accounts: the hold counted as failed starts"
  pass "the brief's upstream consent reaches fm-spawn, and a declared Claude account list holds the dispatcher"
}

test_arm_and_disarm() {
  local dir
  dir=$(make_case arm)
  rm "$dir/home/config/lane-fill"
  SCAN_RC=0
  env "FM_HOME=$dir/home" bash "$dir/bin/fm-lane-fill.sh" arm > "$dir/stdout" 2> "$dir/stderr" </dev/null || SCAN_RC=$?
  expect_code 1 "$SCAN_RC" "arm: armed without a config"
  printf '%s\n' dry-run > "$dir/home/config/lane-fill"
  SCAN_RC=0
  env "FM_HOME=$dir/home" bash "$dir/bin/fm-lane-fill.sh" arm > "$dir/stdout" 2> "$dir/stderr" </dev/null || SCAN_RC=$?
  expect_code 0 "$SCAN_RC" "arm: $(cat "$dir/stderr")"
  assert_present "$dir/home/state/lane-fill.check.sh" "arm: no shim"
  assert_contains "$(cat "$dir/home/state/lane-fill.check.sh")" "fm-lane-fill.sh ensure" "arm: shim does not keep the dispatcher running"
  env "FM_HOME=$dir/home" bash "$dir/bin/fm-lane-fill.sh" disarm > /dev/null 2>&1 </dev/null
  assert_absent "$dir/home/state/lane-fill.check.sh" "disarm: shim left behind"
  pass "arm needs the config and registers the shim; disarm removes it"
}

test_off_and_invalid_config
test_dry_run_logs_once_and_launches_nothing
test_live_fills_only_named_merge_bound_ships_up_to_capacity
test_capacity_gates
test_deferral_and_failure_limit
test_dispatch_resolution
test_quota_gate
test_daily_start_cap
test_claim_held_by_a_live_holder
test_loop_and_ensure
test_arm_and_disarm
test_ship_branch_prefix
test_consent_and_claude_accounts
