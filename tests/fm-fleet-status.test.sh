#!/usr/bin/env bash
# Behavior coverage for bin/fm-fleet-status.sh and its schedule templates with
# synthetic local fixtures: every source class, stale and failed sources,
# repeated, overlapping, and interrupted runs, bounds, delivery, and one run
# against the real native fleet snapshot. No test reaches a network or a remote
# host: gh-axi, quota-axi, and ssh are PATH fakes.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

STATUS="$ROOT/bin/fm-fleet-status.sh"
SCHEDULE="$ROOT/bin/fm-fleet-status-schedule.sh"
TMP_ROOT=$(fm_test_tmproot fm-fleet-status)
NOW=2026-11-27T20:31:00Z

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found"; exit 0; }

make_repo() {  # <dir> <origin-url-or-empty>
  mkdir -p "$1"
  git -C "$1" init -q
  [ -z "$2" ] || git -C "$1" remote add origin "$2"
}

# A synthetic code root, home, and PATH fakes under one case directory.
make_case() {  # <name>
  local dir=$TMP_ROOT/$1 home fakebin
  home=$dir/home
  mkdir -p "$home/data/nerve-centre-input" "$home/state" "$home/config" "$home/projects" "$dir/root/bin"
  ln -s "$ROOT/bin/fm-quota-axi-lib.sh" "$dir/root/bin/fm-quota-axi-lib.sh"
  make_repo "$dir/root" https://github.com/acme/firstmate.git
  make_repo "$home/projects/alpha" git@github.com:acme/alpha.git
  make_repo "$home/projects/notes" ''
  printf '%s\n' '# Projects' \
    '- alpha [no-mistakes] - Alpha product (added 2026-01-01)' \
    '- notes [local-only] - private notes (added 2026-01-01)' > "$home/data/projects.md"

  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DIR/gh.log"
repo=${3#*q=repo:}
repo=${repo%%+*}
if [ -e "$FAKE_DIR/gh-fail-$(basename "$repo")" ]; then
  echo 'error: SECRET-GH-ERROR token=abc' >&2
  exit 1
fi
printf 'api_response:\n  body: "fmfs total=2 incomplete=false pr=5 at=2026-11-27T09:00:00Z pr=7 at=2026-11-27T18:00:00Z"\n  truncated: false\n'
SH
  cat > "$fakebin/quota-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DIR/quota.log"
if [ -e "$FAKE_DIR/quota-hang" ]; then
  echo $$ > "$FAKE_DIR/quota.pid"
  sleep 60
fi
[ ! -e "$FAKE_DIR/quota-fail" ] || { echo 'SECRET-QUOTA-ERROR' >&2; exit 1; }
cat "$FAKE_DIR/quota.json"
SH
  cat > "$fakebin/snapshot" <<'SH'
#!/usr/bin/env bash
echo run >> "$FAKE_DIR/snapshot.log"
[ -e "$FAKE_DIR/snapshot.json" ] || exit 1
cat "$FAKE_DIR/snapshot.json"
SH
  chmod +x "$fakebin/gh-axi" "$fakebin/quota-axi" "$fakebin/snapshot"
  write_quota "$dir" 2026-11-27T20:30:30Z
  write_monitor "$home" 2026-11-27T20:30:00Z
  write_snapshot "$home" 2026-11-27T20:28:00Z "$home/state/fleet-snapshot.json"
  printf '%s\n' "$dir"
}

run_status() {  # <case-dir> [args...]
  local dir=$1
  shift
  [ "$#" -gt 0 ] || set -- generate
  FAKE_DIR="$dir" PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/root" \
    FM_FLEET_STATUS_NOW="${CASE_NOW:-$NOW}" FM_FLEET_STATUS_SNAPSHOT_BIN="$dir/fakebin/snapshot" \
    "$STATUS" "$@" 2>&1
}

write_quota() {  # <case-dir> <generatedAt>
  jq -n --arg at "$2" '
    def row($p; $status; $stale; $pct):
      {provider:$p, accountKeys:["default"],
       state:{status:$status, stale:$stale, refreshedAt:$at, error:"SECRET-PROVIDER-ERROR"},
       windows:[{id:"seven_day",percentRemaining:$pct,resetsAt:"2026-11-30T00:00:00Z"}],
       quotaSemantics:{status:"known",effectiveAvailability:[
         {scope:"all_models",status:"known",effectivePercentRemaining:$pct,runway:{status:"through_reset"}}]}};
    {generatedAt:$at, schemaVersion:5, providers:[
      row("claude";"fresh";false;36),
      row("agy";"stale";true;80),
      {provider:"zai",state:{status:"error",stale:false,error:"SECRET-PROVIDER-ERROR"},windows:[],
       quotaSemantics:{status:"unknown",effectiveAvailability:[]}},
      {provider:"muse",notSetUp:true,state:{status:"auth_required",stale:false},windows:[],
       quotaSemantics:{status:"unknown",effectiveAvailability:[]}}
    ]}' > "$1/quota.json"
}

write_monitor() {  # <home> <source_at>
  jq -n --arg at "$2" '
    {schema:"nn-monitor/v1", status:"available", source_at:$at, checked_at:$at, stale_after_seconds:900,
     targets:[
       {id:"shop-app",name:"Shop",project:"Shop",url:"https://shop.example",status:"healthy",checked_at:$at,reason:"HTTP 200"},
       {id:"shop-api",name:"Shop API",project:"Shop",url:"https://api.shop.example",status:"down",checked_at:$at,
        reason:"SECRET-MONITOR-REASON"}]}' > "$1/data/nerve-centre-input/monitor.json"
}

write_snapshot() {  # <home> <generated> <destination>
  jq -n --arg home "$(cd "$1" && pwd -P)" --arg at "$2" '
    def hold($id; $bucket; $state):
      {id:$id,state:$state,structured:true,repo:"alpha",title:"SECRET-TITLE",hold_reason:"SECRET-REASON",
       hold_kind:"captain",hold_bucket:$bucket,captain_actionable:($bucket == "live"),hold_age_days:3};
    def ep($id; $state; $exists): {id:$id,state:$state,source:"pane",endpoint:{exists:$exists,target:"SECRET-TARGET"}};
    def mate($id; $host; $selected; $fresh; $endpoints):
      {id:$id,host:$host,remote:true,current:{state:"active_child_work",reason:null},
       provenance:{selected:$selected,summary_source:"remote-ledger",summary_valid:true},
       freshness:{status:$fresh,observed_at:$at},
       counts:{endpoints:($endpoints|length)},endpoints:$endpoints,omitted:[],
       queued:[{id:($id + "-call"),repo:"beta",title:"SECRET-TITLE"}],
       decisions_open:[
         {id:($id + "-call"),verb:"captain-hold",source:"backlog",summary:"SECRET-SUMMARY",hold_age_days:1},
         {id:($id + "-worker"),verb:"needs-decision",source:"status",summary:"SECRET-SUMMARY"}]};
    {schema:"fm-fleet-snapshot.v1",generated:$at,fm_home:$home,
     tasks:[
       {id:"local-a",kind:"ship",current_state:{state:"working",detail:"SECRET-DETAIL"},endpoint:{exists:true}},
       {id:"local-b",kind:"scout",current_state:{state:"parked"},endpoint:{exists:false}},
       {id:"vm-a",kind:"secondmate",current_state:{state:"working"},endpoint:{exists:null}}],
     backlog:{present:true,records:[hold("call-live";"live";"queued"),hold("call-aged";"aged";"queued"),
       hold("call-blocked";"blocked";"queued"),hold("call-done";null;"done")]},
     main_inventory:{unstructured_current_count:0},
     secondmate_current:{truncated:0,registry:{present:true,available:true,complete:true},records:[
       mate("vm-a";"vmbox";"structured-home";"fresh";
         [ep("one";"working";true),ep("two";"working";true),ep("three";"working";false),ep("four";"done";true)]),
       mate("vm-b";"vmbox";"structured-home";"cached";[ep("old";"working";true)]),
       {id:"vm-c",host:"vmbox",remote:true,
        current:{state:"unknown",reason:"structured home ledger is missing, unreadable, or invalid and no valid cached copy is available"},
        provenance:{selected:"parent-event-fallback"},freshness:{status:"historical-event",observed_at:$at},
        counts:{active_children:0,endpoints:0},endpoints:[],decisions_open:[],omitted:[],queued:[]}]}}' > "$3"
}

section_state() {  # <case-dir> <section>
  jq -r --arg s "$2" '.sections[$s].state' "$1/home/data/nerve-centre-input/fleet-status.json"
}

feed() {  # <case-dir> <jq-expression>
  jq -rc "$2" "$1/home/data/nerve-centre-input/fleet-status.json"
}

test_every_source_class() {
  local dir out md
  dir=$(make_case sources)
  out=$(run_status "$dir") || fail "generation failed: $out"
  md=$(cat "$dir/home/data/fleet-status.md")

  assert_contains "$md" "Generated 2026-11-27T20:31:00Z for the 2026-11-27T20:30:00Z slot; next slot 2026-11-27T21:00:00Z." "explicit generation time"
  assert_contains "$md" "Treat the whole file as stale after 2026-11-27T21:30:00Z." "whole-file expiry"
  assert_equals "2" "$(feed "$dir" '.sections.vm_lanes.data.totals.working_with_endpoint')" \
    "only working tasks with a present endpoint in current homes count"
  assert_equals '["vm-b","vm-c"]' "$(feed "$dir" '.sections.vm_lanes.data.totals.excluded')" "stale and unreadable homes excluded"
  assert_contains "$md" "| vmbox | vm-a | OK | 2026-11-27T20:28:00Z | 4 | 2 | 3 | 1 | 0 | done 1, working 3 | - |" "VM lane row"
  assert_contains "$md" "| vmbox | vm-b | STALE |" "cached home is stale"
  assert_contains "$md" "| vmbox | vm-c | UNAVAILABLE | unknown | unknown | unknown | unknown | unknown | unknown | unknown |" \
    "an unreadable home is unknown, never zero"
  assert_contains "$md" "This home's own tasks: 2 (parked 1, working 1); endpoints present 1, absent 1, unverified 0." "own tasks"

  assert_contains "$md" "Merged since 2026-11-26T20:31:00Z (24h): 4 (2 of 2 repositories read)." "merge total"
  assert_contains "$md" "https://github.com/acme/alpha/pull/7 (2026-11-27T18:00:00Z)<br>https://github.com/acme/alpha/pull/5" "newest merge first"
  assert_contains "$md" "Not on GitHub: notes." "local-only project is declared, not an error"
  assert_equals "OK" "$(section_state "$dir" github_merges)" "merges state"

  assert_contains "$md" "| Shop | shop-api | down | - | 2026-11-27T20:30:00Z |" "down target"
  assert_contains "$md" "| Shop | shop-app | healthy | 200 | 2026-11-27T20:30:00Z |" "healthy target"
  assert_equals "OK" "$(section_state "$dir" production_health)" "health state"

  assert_contains "$md" "| claude | OK | fresh | 2026-11-27T20:30:30Z | all_models: 36%, runway through_reset |" "fresh provider stamp"
  assert_contains "$md" "| agy | STALE | stale |" "stale provider stays labelled"
  assert_contains "$md" "| zai | UNAVAILABLE | error | unknown | unknown | unknown |" "failed provider is unknown"
  assert_contains "$md" "Providers set up: 3; not set up: 1." "not-set-up providers counted"
  assert_equals "PARTIAL" "$(section_state "$dir" quota)" "quota state"
  assert_grep "--json --no-credential-refresh" "$dir/quota.log" "quota read must not renew credentials"

  assert_contains "$md" "Open calls waiting now: at least 3." "live calls with one unreadable home"
  assert_contains "$md" "Calls unknown for: vm-c." "unreadable owner named"
  assert_contains "$md" "| this home | call-live | alpha | 3 | 2026-11-27T20:28:00Z |" "own call"
  assert_contains "$md" "| vm-a | vm-a-call | beta | 1 |" "second mate call"
  assert_contains "$md" "| vm-b | vm-b-call | beta | 1 | 2026-11-27T20:28:00Z STALE |" "stale call"
  assert_contains "$md" "Held in this home but not waiting now: blocked 1, dated 0, aged 1." "other buckets"
  assert_not_contains "$md" "call-done" "closed hold excluded"
  assert_not_contains "$md" "vm-a-worker" "a worker decision is not a captain call"

  assert_not_contains "$md" "SECRET" "no title, reason, detail, target, or error text in the file"
  assert_no_grep "SECRET" "$dir/home/data/nerve-centre-input/fleet-status.json" "no private text in the feed"
  assert_contains "$md" "## Nerve Centre delivery - STAGED, NOT DELIVERED" "delivery contract"
  assert_contains "$md" "Delivered to Nerve Centre: NO." "delivery is never claimed"
  assert_equals "fm-fleet-status.v1 false" "$(feed "$dir" '"\(.schema) \(.delivery.nerve_centre.delivered)"')" "feed envelope"
  assert_equals "600" "$(stat -c '%a' "$dir/home/data/fleet-status.md" 2>/dev/null || stat -f '%Lp' "$dir/home/data/fleet-status.md")" "private mode"
  assert_absent "$dir/snapshot.log" "a current cached snapshot is reused"
  pass "every source class is reported with times, states, and no private text"
}

test_stale_and_failed_sources_are_isolated() {
  local dir out md
  dir=$(make_case degraded)
  write_monitor "$dir/home" 2026-11-27T19:00:00Z
  : > "$dir/quota-fail"
  : > "$dir/gh-fail-alpha"
  out=$(run_status "$dir") || fail "a failing source must not fail generation: $out"
  md=$(cat "$dir/home/data/fleet-status.md")

  assert_contains "$md" "## Production health - STALE" "old monitor snapshot"
  assert_contains "$md" "| Shop | shop-app | STALE (last reported healthy) |" "old status is not presented as current"
  assert_contains "$md" "## Quota - UNAVAILABLE" "failed quota read"
  assert_contains "$md" "Error: quota-axi exited 1." "failure named"
  assert_contains "$md" "Quota is unknown." "no invented quota"
  assert_contains "$md" "## GitHub merges - PARTIAL" "one failed repository"
  assert_contains "$md" "(24h): at least 2 (1 of 2 repositories read)." "incomplete total is a lower bound"
  assert_contains "$md" "| acme/alpha | UNAVAILABLE | unknown | gh-axi api exited 1 |" "failed repository is unknown"
  assert_contains "$md" "## VM lanes - PARTIAL" "lanes survive"
  assert_contains "$md" "## Open captain calls - PARTIAL" "calls survive"
  assert_not_contains "$md" "SECRET" "command error text is dropped"
  pass "a stale source and failed sources are labelled while the others survive"
}

test_nothing_readable_invents_nothing() {
  local dir out md
  dir=$(make_case empty)
  rm "$dir/home/state/fleet-snapshot.json" "$dir/home/data/nerve-centre-input/monitor.json" "$dir/home/data/projects.md"
  : > "$dir/quota-fail"
  out=$(run_status "$dir") || fail "generation with no sources failed: $out"
  md=$(cat "$dir/home/data/fleet-status.md")
  assert_equals "5" "$(grep -c '^## .* - UNAVAILABLE$' "$dir/home/data/fleet-status.md" | tr -d ' ')" "all five unavailable: $md"
  for line in "Lane counts are unknown." "Merge counts are unknown." "Production health is unknown." \
    "Quota is unknown." "Open captain calls are unknown."; do
    assert_contains "$md" "$line" "explicit unknown"
  done
  pass "with no readable source every section is unavailable and unknown"
}

test_snapshot_reuse_fallback_and_failure() {
  local dir out before
  dir=$(make_case snapshot)
  write_snapshot "$dir/home" 2026-11-27T18:00:00Z "$dir/home/state/fleet-snapshot.json"
  before=$(cksum < "$dir/home/state/fleet-snapshot.json")

  out=$(run_status "$dir") || fail "old cache run failed: $out"
  assert_equals "STALE STALE" "$(section_state "$dir" vm_lanes) $(section_state "$dir" captain_calls)" \
    "old cache with a failing snapshot is stale"
  assert_equals "2026-11-27T18:00:00Z null" "$(feed "$dir" '.sections.vm_lanes | "\(.as_of) \(.data.totals)"')" \
    "old reading keeps its time and contributes no current total"
  assert_contains "$(cat "$dir/home/data/fleet-status.md")" "Error: fm-fleet-snapshot.sh exited 1." "failure named"

  write_snapshot "$dir/home" 2026-11-27T20:30:50Z "$dir/snapshot.json"
  out=$(run_status "$dir") || fail "fresh collection failed: $out"
  assert_equals "2026-11-27T20:30:50Z" "$(feed "$dir" '.sections.vm_lanes.as_of')" "native collection replaces an old cache"
  assert_equals "$before" "$(cksum < "$dir/home/state/fleet-snapshot.json")" "the cache is never written"

  write_snapshot "$dir/root" 2026-11-27T20:30:50Z "$dir/snapshot.json"
  out=$(run_status "$dir") || fail "foreign snapshot run failed: $out"
  assert_contains "$(cat "$dir/home/data/fleet-status.md")" "belongs to a different home" "another home's snapshot is refused"
  pass "the snapshot is reused when current, collected when old, and labelled stale on failure"
}

test_repeat_is_stable_and_slots_are_idempotent() {
  local dir out first_md first_json
  dir=$(make_case repeat)
  run_status "$dir" >/dev/null || fail "first run failed"
  first_md=$(cksum < "$dir/home/data/fleet-status.md")
  first_json=$(cksum < "$dir/home/data/nerve-centre-input/fleet-status.json")
  run_status "$dir" >/dev/null || fail "second run failed"
  assert_equals "$first_md" "$(cksum < "$dir/home/data/fleet-status.md")" "same inputs and clock give the same file"
  assert_equals "$first_json" "$(cksum < "$dir/home/data/nerve-centre-input/fleet-status.json")" "stable feed"

  : > "$dir/quota.log"
  out=$(CASE_NOW=2026-11-27T20:59:59Z run_status "$dir" generate --if-due) || fail "if-due run failed: $out"
  assert_contains "$out" "skipped, the 2026-11-27T20:30:00Z slot is already generated" "same slot skips"
  assert_equals "$first_md" "$(cksum < "$dir/home/data/fleet-status.md")" "skip leaves the file"
  [ ! -s "$dir/quota.log" ] || fail "a skipped slot must read no source"

  out=$(CASE_NOW=2026-11-27T21:00:00Z run_status "$dir" generate --if-due) || fail "next slot failed: $out"
  assert_grep "for the 2026-11-27T21:00:00Z slot" "$dir/home/data/fleet-status.md" "next slot regenerates"
  pass "repeated runs are stable and a finished slot is not regenerated"
}

wait_for_file() {  # <path>
  local tries=0
  until [ -s "$1" ]; do
    tries=$((tries + 1))
    [ "$tries" -lt 200 ] || fail "timed out waiting for $1"
    sleep 0.1
  done
}

test_overlap_and_interrupted_restart() {
  local dir out before bg quota_pid status
  dir=$(make_case overlap)
  run_status "$dir" >/dev/null || fail "seed run failed"
  before=$(cksum < "$dir/home/data/fleet-status.md")

  : > "$dir/quota-hang"
  FAKE_DIR="$dir" PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/root" \
    FM_FLEET_STATUS_NOW=2026-11-27T21:00:00Z FM_FLEET_STATUS_SNAPSHOT_BIN="$dir/fakebin/snapshot" \
    "$STATUS" generate --if-due > "$dir/background.log" 2>&1 &
  bg=$!
  wait_for_file "$dir/quota.pid"
  quota_pid=$(cat "$dir/quota.pid")

  out=$(run_status "$dir") || fail "overlapping run must exit 0: $out"
  assert_contains "$out" "skipped, another generation holds the lock" "overlap is refused without waiting"

  kill -TERM "$bg"
  wait "$bg"
  status=$?
  assert_equals "143" "$status" "terminated run reports the signal: $(cat "$dir/background.log")"
  ! kill -0 "$quota_pid" 2>/dev/null || fail "the bounded source command outlived its terminated run"
  assert_equals "$before" "$(cksum < "$dir/home/data/fleet-status.md")" "an interrupted run leaves the previous file"

  rm "$dir/quota-hang"
  printf 'partial' > "$dir/home/data/.fleet-status.md.fm-fleet-status.dead"
  out=$(CASE_NOW=2026-11-27T21:00:00Z run_status "$dir" generate --if-due) || fail "restart failed: $out"
  assert_grep "for the 2026-11-27T21:00:00Z slot" "$dir/home/data/fleet-status.md" "restart completes the interrupted slot"
  assert_absent "$dir/home/data/.fleet-status.md.fm-fleet-status.dead" "a dead run's temporary file is removed"
  pass "overlap is prevented and an interrupted slot restarts cleanly"
}

test_source_reads_are_bounded() {
  local dir out
  dir=$(make_case bounded)
  : > "$dir/quota-hang"
  out=$(FM_FLEET_STATUS_QUOTA_TIMEOUT=1 run_status "$dir") || fail "bounded run failed: $out"
  assert_grep "Error: quota-axi timed out after 1s." "$dir/home/data/fleet-status.md" "hung source is cut"
  ! kill -0 "$(cat "$dir/quota.pid")" 2>/dev/null || fail "timed-out source command survived"
  assert_equals "OK" "$(section_state "$dir" production_health)" "other sections survive a hung source"

  rm "$dir/quota-hang"
  printf '{"providers":"no"}\n' > "$dir/quota.json"
  out=$(run_status "$dir") || fail "invalid quota run failed: $out"
  assert_grep "failed the bin/fm-quota-axi-lib.sh snapshot check" "$dir/home/data/fleet-status.md" "invalid snapshot refused"

  write_quota "$dir" 2026-11-27T18:00:00Z
  head -c 300000 /dev/zero | tr '\0' ' ' > "$dir/home/data/nerve-centre-input/monitor.json"
  out=$(run_status "$dir") || fail "oversized monitor run failed: $out"
  assert_equals "STALE UNAVAILABLE" "$(section_state "$dir" quota) $(section_state "$dir" production_health)" \
    "an old quota snapshot is stale and an oversized file is refused"
  assert_grep "monitor snapshot exceeds 262144 bytes" "$dir/home/data/fleet-status.md" "size bound named"
  pass "source reads are bounded in time and size"
}

test_delivery_and_write_failures_are_explicit() {
  local dir out status
  dir=$(make_case no-nerve)
  rm -r "$dir/home/data/nerve-centre-input"
  out=$(run_status "$dir") || fail "home without Nerve Centre inputs failed: $out"
  assert_grep "## Nerve Centre delivery - UNAVAILABLE" "$dir/home/data/fleet-status.md" "missing backend is stated"
  assert_grep "no feed was staged" "$dir/home/data/fleet-status.md" "residual is stated"
  assert_absent "$dir/home/data/nerve-centre-input" "no new destination is created"

  dir=$(make_case feed-fails)
  mkdir "$dir/home/data/nerve-centre-input/fleet-status.json"
  out=$(run_status "$dir")
  status=$?
  assert_equals "1" "$status" "a failed staging fails the run: $out"
  assert_grep "## Nerve Centre delivery - FAILED" "$dir/home/data/fleet-status.md" "the Markdown still records the failure"

  dir=$(make_case write-fails)
  mkdir "$dir/home/data/fleet-status.md"
  out=$(run_status "$dir")
  status=$?
  assert_equals "1" "$status" "an unwritable status file fails the run: $out"
  assert_contains "$out" "fleet status could not be written" "write failure is reported"

  out=$(run_status "$dir" publish)
  status=$?
  assert_equals "2" "$status" "unknown verb is a usage error"
  pass "delivery and write failures are explicit"
}

# A working lane the native readers accept: backlog row, task metadata, and its
# own semantic busy record.
add_working_lane() {  # <home> <id>
  mkdir -p "$1/projects/$2-worktree"
  fm_write_meta "$1/state/$2.meta" "window=firstmate:fm-$2" "worktree=$1/projects/$2-worktree" \
    "project=alpha" "harness=claude" "kind=ship" "mode=ship" "yolo=off"
  local generation
  generation=$("$ROOT/bin/fm-busy-event.sh" arm "$1/state" "$2")
  "$ROOT/bin/fm-busy-event.sh" apply "$1/state" "$2" busy --gen "$generation" \
    --source claude-hook --event user-prompt-submit
}

# The real snapshot owner over synthetic homes: a working lane and a live captain
# hold here and in a local second mate with a real home summary, plus one remote
# route whose ssh is a local fake that fails, so nothing runs anywhere else.
test_native_snapshot_fields() {
  local dir home mate md out
  dir=$(make_case native)
  home=$dir/home
  rm "$home/state/fleet-snapshot.json"
  mate=$dir/mate
  mkdir -p "$mate/data" "$mate/state" "$mate/config" "$mate/projects" "$mate/bin"
  printf 'local-mate\n' > "$mate/.fm-secondmate-home"
  : > "$mate/AGENTS.md"
  printf '%s\n' '## In flight' '- [ ] mate-lane - Lane (repo: alpha) (kind: ship) (since 2026-11-26)' '' '## Queued' \
    '- [ ] mate-call - SECRET-TITLE (repo: alpha) (kind: captain) (hold: SECRET-REASON) (hold-kind: captain) (since 2026-11-26)' \
    > "$mate/data/backlog.md"
  printf '%s\n' '## In flight' '- [ ] main-lane - Lane (repo: alpha) (kind: ship) (since 2026-11-26)' '' '## Queued' \
    '- [ ] main-call - SECRET-TITLE (repo: alpha) (kind: captain) (hold: SECRET-REASON) (hold-kind: captain) (since 2026-11-26)' \
    > "$home/data/backlog.md"
  printf '%s\n' \
    "- local-mate - local lanes (home: $mate; scope: alpha; projects: alpha; added 2026-01-01)" \
    '- vm-mate - VM lanes (host: vmbox; root: /srv/fm; home: /srv/fm-home; scope: alpha; projects: alpha; added 2026-01-01)' \
    > "$home/data/secondmates.md"
  printf '%s\n' '#!/usr/bin/env bash' 'exit 255' > "$dir/fakebin/ssh"
  cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows) sed -n 's/^window=[^:]*://p' "${FM_HOME:?}"/state/*.meta ;;
  display-message)
    case "$*" in *pane_current_command*) echo claude ;; *) echo %1 ;; esac ;;
  capture-pane) echo 'work in progress' ;;
esac
SH
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/fakebin/no-mistakes"
  chmod +x "$dir/fakebin/ssh" "$dir/fakebin/tmux" "$dir/fakebin/no-mistakes"
  add_working_lane "$home" main-lane
  add_working_lane "$mate" mate-lane
  PATH="$dir/fakebin:$PATH" FAKE_DIR="$dir" FM_HOME="$mate" "$ROOT/bin/fm-fleet-snapshot.sh" \
    --secondmate-home-summary > "$mate/state/home-summary.json" || fail "native home summary failed"

  # The wall clock, because the native snapshot stamps its own generation time.
  out=$(FAKE_DIR="$dir" PATH="$dir/fakebin:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$STATUS" generate 2>&1) \
    || fail "native run failed: $out"
  md=$(cat "$home/data/fleet-status.md")
  assert_equals "PARTIAL PARTIAL" "$(section_state "$dir" vm_lanes) $(section_state "$dir" captain_calls)" "$md"
  assert_contains "$md" "This home's own tasks: 1 (working 1); endpoints present 1, absent 0, unverified 0." "native own tasks"
  assert_contains "$md" "| local | local-mate | OK |" "local home read through the native summary"
  assert_equals "1 1 1" "$(feed "$dir" '.sections.vm_lanes.data.homes[] | select(.id == "local-mate") | .lanes
    | "\(.records) \(.working_with_endpoint) \(.endpoint_present)"')" "native lane and endpoint fields: $md"
  assert_contains "$md" "| vmbox | vm-mate | UNAVAILABLE |" "unreachable remote home stays unknown"
  assert_contains "$md" "| this home | main-call | alpha |" "native live hold in this home"
  assert_contains "$md" "| local-mate | mate-call | alpha |" "native live hold in a second mate home"
  assert_contains "$md" "Calls unknown for: vm-mate." "unknown owner named"
  assert_not_contains "$md" "SECRET" "native titles and reasons are dropped"
  pass "the native fleet snapshot supplies lane and captain-call fields"
}

test_schedule_templates() {
  local dir home units out status tool
  dir=$TMP_ROOT/schedule
  home=$dir/home
  units=$dir/units
  mkdir -p "$home" "$units" "$dir/tools" "$dir/guard" "$dir/user-home/.config/systemd/user"
  for tool in bash python3 jq git gh-axi quota-axi; do
    printf '#!/bin/sh\nexit 0\n' > "$dir/tools/$tool"
    chmod +x "$dir/tools/$tool"
  done
  # The schedule PATH holds the stand-in tools; the caller's PATH only gains a
  # systemctl recorder, so the script itself still runs under the real shell.
  printf '#!/bin/sh\necho "$*" >> "%s/systemctl.log"\n' "$dir" > "$dir/guard/systemctl"
  chmod +x "$dir/guard/systemctl"
  sched() {
    HOME="$dir/user-home" XDG_CONFIG_HOME='' FM_HOME="$home" PATH="$dir/guard:$PATH" \
      FM_FLEET_STATUS_SCHEDULE_PATH="${SCHEDULE_PATH:-$dir/tools:/usr/bin:/bin}" "$SCHEDULE" "$@" 2>&1
  }

  out=$(sched print-timer) || fail "print-timer failed: $out"
  assert_contains "$out" "OnCalendar=*-*-* *:00/30:00" "30-minute slots"
  assert_contains "$out" "Persistent=true" "missed slot catches up"
  out=$(sched print-service) || fail "print-service failed: $out"
  assert_contains "$out" "ExecStart=$ROOT/bin/fm-fleet-status.sh generate --if-due" "idempotent service command"
  assert_contains "$out" "Environment=FM_HOME=$home" "pinned home"
  assert_contains "$out" "TimeoutStartSec=18min" "bounded below the period"

  sched install --unit-dir "$units" >/dev/null || fail "install failed"
  sched install --unit-dir "$units" >/dev/null || fail "repeat install failed"
  assert_equals "2" "$(find "$units" -type f | wc -l | tr -d ' ')" "exactly the two units"
  out=$(sched status --unit-dir "$units") || fail "status failed: $out"
  assert_contains "$out" "fm-fleet-status.timer: current" "installed units are current"
  if command -v systemd-analyze >/dev/null 2>&1; then
    systemd-analyze calendar '*-*-* *:00/30:00' >/dev/null 2>&1 || fail "calendar expression is invalid"
  fi

  out=$(sched install --unit-dir "$dir/user-home/.config/systemd/user")
  status=$?
  assert_equals "1" "$status" "real user unit directory refused"
  assert_contains "$out" "refusing the real systemd unit directory" "refusal named"
  assert_equals "0" "$(find "$dir/user-home" -type f | wc -l | tr -d ' ')" "nothing written there"

  rm "$dir/tools/quota-axi"
  out=$(SCHEDULE_PATH="$dir/tools" sched print-service)
  status=$?
  assert_equals "1" "$status" "unresolvable tool refused"
  assert_contains "$out" "schedule PATH does not resolve" "missing tool named"

  printf '#!/bin/sh\nexit 0\n' > "$dir/tools/quota-axi"
  chmod +x "$dir/tools/quota-axi"
  sched uninstall --unit-dir "$units" >/dev/null || fail "uninstall failed"
  assert_equals "0" "$(find "$units" -type f | wc -l | tr -d ' ')" "uninstall removes the units"
  assert_absent "$dir/systemctl.log" "systemctl is never called"
  pass "schedule templates install idempotently without touching the service manager"
}


test_review_corrections() {
  local dir out status md
  dir=$(make_case review)
  jq '.secondmate_current.truncated=2 | .secondmate_current.records |= .[:1] | .secondmate_current.records[0].endpoints[0].endpoint.exists=null | .tasks[0].current_state.state="unknown"' "$dir/home/state/fleet-snapshot.json" > "$dir/snap.tmp"
  mv "$dir/snap.tmp" "$dir/home/state/fleet-snapshot.json"
  make_repo "$dir/home/projects/my app" https://github.com/acme/app.git
  printf '%s\n' '- my app [no-mistakes] - App' '- Keep things tidy' >> "$dir/home/data/projects.md"
  sed -i 's/total=2 incomplete=false/total=0 incomplete=true/' "$dir/fakebin/gh-axi"
  jq '.targets[].checked_at="2026-11-27T18:00:00Z"' "$dir/home/data/nerve-centre-input/monitor.json" > "$dir/monitor.tmp"
  mv "$dir/monitor.tmp" "$dir/home/data/nerve-centre-input/monitor.json"
  jq '.schemaVersion=6 | .providers |= .[:2] | .providers[0].accountKey="Work.1" | .providers[1].accountKey="default" | .providers[0].state.refreshedAt="2026-11-27T18:00:00Z" | .providers[0].state.reused=true | .providers[1].state={status:"fresh",stale:false,refreshedAt:"2026-11-27T20:30:30Z"} | .providers[1].windows=[] | .providers[1].quotaSemantics={status:"unknown",effectiveAvailability:[]}' "$dir/quota.json" > "$dir/quota.tmp"
  mv "$dir/quota.tmp" "$dir/quota.json"
  run_status "$dir" >/dev/null || fail "review fixture generation"
  md=$(cat "$dir/home/data/fleet-status.md")
  if [ "${REVIEW_PART:-all}" = all ] || [ "${REVIEW_PART:-}" = topology ]; then assert_equals "true 3 PARTIAL" "$(feed "$dir" '.sections.vm_lanes.data.totals | "\(.lower_bound) \(.homes_declared)"') $(section_state "$dir" vm_lanes)" "incomplete topology is a lower bound"; fi
  if [ "${REVIEW_PART:-all}" = all ] || [ "${REVIEW_PART:-}" = endpoint ]; then assert_equals "PARTIAL true" "$(feed "$dir" '.sections.vm_lanes.data.homes[0] | "\(.state) \(.lanes.lower_bound)"')" "unverified working endpoint"; fi
  if [ "${REVIEW_PART:-all}" = all ] || [ "${REVIEW_PART:-}" = health ]; then assert_equals "STALE" "$(section_state "$dir" production_health)" "all stale targets"; fi
  if [ "${REVIEW_PART:-all}" = all ] || [ "${REVIEW_PART:-}" = quota ]; then assert_equals "STALE Work.1 UNAVAILABLE" "$(feed "$dir" '.sections.quota.data.providers | map(select(.provider=="claude"))[0] | "\(.state) \(.account)"') $(feed "$dir" '.sections.quota.data.providers | map(select(.provider=="agy"))[0].state')" "quota readings"; fi
  if [ "${REVIEW_PART:-all}" = all ] || [ "${REVIEW_PART:-}" = registry ]; then assert_not_contains "$md" "no repository could be resolved for: my" "project name with spaces resolves"; fi
  if [ "${REVIEW_PART:-all}" = all ] || [ "${REVIEW_PART:-}" = registry ]; then assert_not_contains "$md" "Keep" "prose is not a project"; fi
  if [ "${REVIEW_PART:-all}" = all ] || [ "${REVIEW_PART:-}" = registry ]; then assert_contains "$md" "| acme/app | PARTIAL | >=0 |" "incomplete repo count"; fi
  pass "review corrections"
}

test_review_retry() {
  local dir out status
  dir=$(make_case review-retry)
  mkdir "$dir/home/data/nerve-centre-input/fleet-status.json"
  out=$(run_status "$dir" generate --if-due); status=$?
  assert_equals 1 "$status" "failed staging"
  rmdir "$dir/home/data/nerve-centre-input/fleet-status.json"
  out=$(run_status "$dir" generate --if-due) || fail "retry: $out"
  [ -f "$dir/home/data/nerve-centre-input/fleet-status.json" ] || fail "same-slot retry stages feed"
  pass "same-slot staging retry"
}


test_review_freshness_and_unknowns() {
  local dir
  dir=$(make_case review-extra)
  jq '.secondmate_current.records |= .[:1] | .secondmate_current.registry.complete=false | .tasks[0].endpoint.exists=null' "$dir/home/state/fleet-snapshot.json" > "$dir/tmp"
  mv "$dir/tmp" "$dir/home/state/fleet-snapshot.json"
  jq '.targets[].checked_at="2026-11-28T20:30:00Z"' "$dir/home/data/nerve-centre-input/monitor.json" > "$dir/tmp"
  mv "$dir/tmp" "$dir/home/data/nerve-centre-input/monitor.json"
  jq '.generatedAt="2026-11-28T20:30:00Z"' "$dir/quota.json" > "$dir/tmp"
  mv "$dir/tmp" "$dir/quota.json"
  run_status "$dir" >/dev/null || fail "future inputs generation"
  assert_equals "true null PARTIAL" "$(feed "$dir" '.sections.vm_lanes.data.totals | "\(.lower_bound) \(.homes_declared)"') $(section_state "$dir" vm_lanes)" "unknown topology"
  assert_equals "STALE UNAVAILABLE" "$(section_state "$dir" production_health) $(section_state "$dir" quota)" "future source times"
  jq '.source_at="2026-11-27T20:30:00Z" | .targets |= map(.checked_at="2026-11-27T20:30:00Z" | .status="unavailable")' "$dir/home/data/nerve-centre-input/monitor.json" > "$dir/tmp"
  mv "$dir/tmp" "$dir/home/data/nerve-centre-input/monitor.json"
  jq '.secondmate_current.registry.complete=true' "$dir/home/state/fleet-snapshot.json" > "$dir/tmp"
  mv "$dir/tmp" "$dir/home/state/fleet-snapshot.json"
  run_status "$dir" >/dev/null || fail "unavailable health generation"
  assert_equals "PARTIAL UNAVAILABLE" "$(section_state "$dir" vm_lanes) $(section_state "$dir" production_health)" "local unverified and unavailable targets"
  pass "future timestamps, local unknowns and unavailable health"
}

if [ -n "${REVIEW_PART:-}" ]; then
  if [ "$REVIEW_PART" = retry ]; then test_review_retry; else test_review_corrections; fi
else

test_every_source_class
test_stale_and_failed_sources_are_isolated
test_nothing_readable_invents_nothing
test_snapshot_reuse_fallback_and_failure
test_repeat_is_stable_and_slots_are_idempotent
test_overlap_and_interrupted_restart
test_source_reads_are_bounded
test_delivery_and_write_failures_are_explicit
test_native_snapshot_fields
test_schedule_templates

test_review_corrections
test_review_retry
test_review_freshness_and_unknowns
fi
