#!/usr/bin/env bash
# Behavior tests for bin/fm-cost-ledger.sh: per-task cost and quality rows and query.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_git_identity
TMP_ROOT=$(fm_test_tmproot fm-cost-ledger)
LEDGER="$ROOT/bin/fm-cost-ledger.sh"
NOW=$(date +%s)
START=$((NOW - 3600))

make_case() {
  local d=$TMP_ROOT/$1
  mkdir -p "$d/home/state" "$d/home/data" "$d/home/config"
  : > "$d/home/config/cost-ledger"
  fm_write_meta "$d/home/state/task.meta" \
    "window=firstmate:fm-task" \
    "endpoint_task_id=task" \
    "worktree=$d/wt" \
    "project=$d/project" \
    "kind=ship" \
    "mode=local-only" \
    "harness=cursor" \
    "model=default" \
    "effort=high" \
    "spawn_gen=s$NOW.1.abc"
  printf '%s\n' "$d"
}

in_home() {
  env -u FM_TRACE_CONTEXT FM_ROOT_OVERRIDE='' FM_HOME="$1/home" \
    FM_STATE_OVERRIDE="$1/home/state" FM_DATA_OVERRIDE="$1/home/data" \
    FM_CONFIG_OVERRIDE="$1/home/config" "$LEDGER" "${@:2}"
}

test_record_and_query() {
  local d out line
  d=$(make_case record-query)
  {
    printf 'working [at=%s]: setup\n' "$START"
    printf 'needs-decision [at=%s]: pick a\n' "$((START + 10))"
    printf 'resolved [at=%s]: pick a\n' "$((START + 20))"
    printf 'done [at=%s]: ready branch\n' "$((START + 100))"
    printf 'done [at=%s]: still ready\n' "$((START + 110))"
  } > "$d/home/state/task.status"
  out=$(in_home "$d" record task) || fail "record failed: $out"
  assert_contains "$out" "recorded task" "record should succeed"
  assert_present "$d/home/data/cost-ledger.jsonl" "ledger file missing"
  line=$(tail -1 "$d/home/data/cost-ledger.jsonl")
  jq -e --argjson rework 1 '
    .v == 1 and .task == "task" and .harness == "cursor" and .outcome == "done"
    and .quality.rework == $rework and .quality.needs_decision == 1
    and .spend.worker == "unknown"
  ' <<< "$line" >/dev/null || fail "bad record: $line"
  out=$(in_home "$d" query --harness cursor --json) || fail "query failed"
  jq -e '.schema == "fm-cost-ledger-query.v1" and (.records | length) == 1 and (.by_harness.cursor.tasks == 1)' \
    <<< "$out" >/dev/null || fail "bad query json: $out"
  out=$(in_home "$d" record task) || fail "repeat record failed"
  assert_equals 1 "$(wc -l < "$d/home/data/cost-ledger.jsonl" | tr -d ' ')" "duplicate record appended"
  pass "record captures quality metrics and query filters by harness"
}

test_disabled_without_flag() {
  local d
  d=$(make_case disabled)
  rm -f "$d/home/config/cost-ledger"
  in_home "$d" record task >/dev/null || fail "disabled record should exit 0"
  assert_absent "$d/home/data/cost-ledger.jsonl" "disabled recording wrote data"
  pass "recording stays off without config/cost-ledger"
}

# make_harness_case <name> <harness>: a case whose task ran under <harness>,
# spawned at $START in worktree $d/wt, with an empty private user home.
make_harness_case() {
  local d
  d=$(make_case "$1")
  sed -i.bak -e "s/^harness=.*/harness=$2/" -e "s/^spawn_gen=.*/spawn_gen=s$START.1.abc/" "$d/home/state/task.meta"
  rm -f "$d/home/state/task.meta.bak"
  mkdir -p "$d/wt" "$d/user"
  printf '%s\n' "$d"
}

in_user_home() {
  HOME="$1/user" CLAUDE_CONFIG_DIR='' CODEX_HOME='' in_home "$@"
}

iso() { python3 -c 'import sys,time; print(time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(int(sys.argv[1]))))' "$1"; }

slug() { printf '%s' "$1" | sed 's/[^A-Za-z0-9]/-/g'; }

claude_open() {  # <file> <cwd> <epoch>
  mkdir -p "$(dirname "$1")"
  jq -cn --arg cwd "$2" --arg at "$(iso "$3")" '{type:"user",cwd:$cwd,timestamp:$at}' > "$1"
}

claude_reply() {  # <file> <message-id> <input> <output> <cache-read> <cache-write>
  jq -cn --arg id "$2" --argjson i "$3" --argjson o "$4" --argjson r "$5" --argjson w "$6" \
    '{type:"assistant",message:{id:$id,usage:{input_tokens:$i,output_tokens:$o,cache_read_input_tokens:$r,cache_creation_input_tokens:$w}}}' >> "$1"
}

codex_open() {  # <file> <cwd> <epoch>
  mkdir -p "$(dirname "$1")"
  jq -cn --arg cwd "$2" --arg at "$(iso "$3")" '{type:"session_meta",timestamp:$at,payload:{cwd:$cwd,timestamp:$at}}' > "$1"
}

codex_total() {  # <file> <input> <cached> <output> <reasoning>
  jq -cn --argjson i "$2" --argjson c "$3" --argjson o "$4" --argjson r "$5" \
    '{type:"event_msg",payload:{type:"token_count",info:{total_token_usage:{input_tokens:$i,cached_input_tokens:$c,output_tokens:$o,reasoning_output_tokens:$r}}}}' >> "$1"
}

worker_of() { tail -1 "$1/home/data/cost-ledger.jsonl" | jq -c '.spend.worker'; }

assert_worker() {  # <case-dir> <jq-filter> <message>
  worker_of "$1" | jq -e "$2" >/dev/null || fail "$3: $(worker_of "$1")"
}

test_claude_counts_each_reply_once() {
  local d store second main
  d=$(make_harness_case claude-count claude)
  store="$d/user/.claude/projects/$(slug "$d/wt")"
  second="$d/user/.claude-2/projects/$(slug "$d/wt")"
  main="$store/aaa.jsonl"
  claude_open "$main" "$d/wt" "$((START + 5))"
  # One reply written as three lines whose usage differs: summing gives 30/111.
  claude_reply "$main" msg_1 10 1 100 1000
  claude_reply "$main" msg_1 10 50 100 1000
  claude_reply "$main" msg_1 10 60 100 1000
  claude_reply "$main" msg_2 1 2 3 4
  # A subagent of that session, repeating msg_2 across files.
  claude_open "$store/aaa/subagents/agent-1.jsonl" "$d/wt" "$((START + 6))"
  claude_reply "$store/aaa/subagents/agent-1.jsonl" msg_2 1 2 3 4
  claude_reply "$store/aaa/subagents/agent-1.jsonl" msg_3 5 5 5 5
  claude_open "$store/aaa/subagents/workflows/wf_1/agent-2.jsonl" "$d/wt" "$((START + 7))"
  claude_reply "$store/aaa/subagents/workflows/wf_1/agent-2.jsonl" msg_4 100 0 0 0
  # The second account's store.
  claude_open "$second/bbb.jsonl" "$d/wt" "$((START + 8))"
  claude_reply "$second/bbb.jsonl" msg_5 1000 0 0 0
  # An earlier task in the same reused worktree slot is not this task's spend.
  claude_open "$store/old.jsonl" "$d/wt" "$((START - 500))"
  claude_reply "$store/old.jsonl" msg_old 900000 900000 900000 900000
  in_user_home "$d" record task >/dev/null || fail "claude record failed"
  assert_worker "$d" '.source == "claude-transcripts" and .match == "worktree" and .sessions == 2
    and .total == {input_tokens:1116, output_tokens:67, cache_read_input_tokens:108, cache_creation_input_tokens:1009}' \
    "claude totals must count each reply once"
  pass "claude usage counts once per message id across lines, files, subagents, and both stores"
}

test_claude_relaunch_keeps_earlier_sessions() {
  local d store
  d=$(make_harness_case claude-relaunch claude)
  sed -i.bak "s/^spawn_gen=.*/spawn_gen=s$((START + 1000)).2.def/" "$d/home/state/task.meta"
  printf '%s bytes=1 source_bytes=1\n' "$(iso "$START" | sed 's/\.000Z/Z/')" > "$d/home/state/task.launch-context.log"
  store="$d/user/.claude/projects/$(slug "$d/wt")"
  claude_open "$store/first.jsonl" "$d/wt" "$((START + 5))"
  printf '{"type":"user","text":"read %s/home/state/task.inbox"}\n' "$d" >> "$store/first.jsonl"
  claude_reply "$store/first.jsonl" msg_1 1 1 1 1
  claude_open "$store/second.jsonl" "$d/wt" "$((START + 1005))"
  claude_reply "$store/second.jsonl" msg_2 2 2 2 2
  in_user_home "$d" record task >/dev/null || fail "relaunch record failed"
  assert_worker "$d" '.sessions == 2 and .total.input_tokens == 3' "both launches must be counted"
  pass "a relaunched task keeps the sessions of its earlier launch"
}

# shellcheck disable=SC2016 # Literal Markdown backticks in the fixture lines.
test_claude_inbox_in_a_home_path_with_spaces() {
  local d store
  d=$(make_harness_case 'fleet home' claude)
  sed -i.bak "s/^spawn_gen=.*/spawn_gen=s$((START + 1000)).2.def/" "$d/home/state/task.meta"
  printf '%s bytes=1 source_bytes=1\n' "$(iso "$START" | sed 's/\.000Z/Z/')" > "$d/home/state/task.launch-context.log"
  store="$d/user/.claude/projects/$(slug "$d/wt")"
  claude_open "$store/first.jsonl" "$d/wt" "$((START + 5))"
  printf '{"type":"user","text":"inbox `%s/home/state/task.inbox`"}\n' "$d" >> "$store/first.jsonl"
  claude_reply "$store/first.jsonl" msg_1 1 1 1 1
  claude_open "$store/second.jsonl" "$d/wt" "$((START + 1005))"
  claude_reply "$store/second.jsonl" msg_2 2 2 2 2
  # A longer path that merely ends like this task's inbox belongs to another home.
  claude_open "$store/copy.jsonl" "$d/wt" "$((START + 6))"
  printf '{"type":"user","text":"inbox `/backup%s/home/state/task.inbox`"}\n' "$d" >> "$store/copy.jsonl"
  claude_reply "$store/copy.jsonl" msg_3 500 500 500 500
  claude_open "$store/punctuated.jsonl" "$d/wt" "$((START + 7))"
  printf '{"type":"user","text":"inbox `/archive(1)%s/home/state/task.inbox`"}\n' "$d" >> "$store/punctuated.jsonl"
  claude_reply "$store/punctuated.jsonl" msg_4 700 700 700 700
  in_user_home "$d" record task >/dev/null || fail "spaced home record failed"
  assert_worker "$d" '.sessions == 2 and .total.input_tokens == 3' "a spaced home path must still name the inbox"
  pass "an earlier launch is identified when the home path contains spaces"
}

test_claude_inbox_fallback() {
  local d store
  d=$(make_harness_case claude-inbox claude)
  store="$d/user/.claude/projects/elsewhere"
  claude_open "$store/mine.jsonl" "$d/other" "$((START + 5))"
  printf '{"type":"user","text":"inbox %s/home/state/task.inbox"}\n' "$d" >> "$store/mine.jsonl"
  claude_reply "$store/mine.jsonl" msg_1 7 7 7 7
  claude_open "$store/theirs.jsonl" "$d/other" "$((START + 5))"
  printf '{"type":"user","text":"inbox %s/home/state/other.inbox then %s/home/state/task.inbox"}\n' "$d" "$d" >> "$store/theirs.jsonl"
  claude_reply "$store/theirs.jsonl" msg_2 500 500 500 500
  # The supervisor's own session quotes the path from inside the home.
  claude_open "$store/supervisor.jsonl" "$d/home" "$((START + 5))"
  printf '{"type":"user","text":"steer %s/home/state/task.inbox"}\n' "$d" >> "$store/supervisor.jsonl"
  claude_reply "$store/supervisor.jsonl" msg_3 600 600 600 600
  in_user_home "$d" record task >/dev/null || fail "inbox record failed"
  assert_worker "$d" '.match == "inbox" and .sessions == 1 and .total.input_tokens == 7' \
    "the inbox fallback must pick only this task's session"
  pass "without a worktree match the task inbox path identifies the session"
}

test_codex_takes_each_session_maximum() {
  local d one two
  d=$(make_harness_case codex-count codex)
  one="$d/home/state/task.codex-home/sessions/2026/01/01/rollout-a.jsonl"
  two="$d/home/state/task.codex-home/sessions/2026/01/01/rollout-b.jsonl"
  codex_open "$one" "$d/wt" "$((START + 5))"
  # Running totals: summing these gives 600 input instead of 300.
  codex_total "$one" 100 10 5 1
  codex_total "$one" 200 20 9 2
  codex_total "$one" 300 30 12 3
  printf '{"type":"event_msg","payload":{"type":"token_count","info":null}}\n' >> "$one"
  codex_open "$two" "$d/wt" "$((START + 6))"
  codex_total "$two" 7 1 2 0
  # Another task's session in the shared store is ignored beside a private home.
  codex_open "$d/user/.codex/sessions/2026/01/01/rollout-z.jsonl" "$d/wt" "$((START + 6))"
  codex_total "$d/user/.codex/sessions/2026/01/01/rollout-z.jsonl" 999999 0 0 0
  in_user_home "$d" record task >/dev/null || fail "codex record failed"
  assert_worker "$d" '.source == "codex-sessions" and .match == "private-home" and .sessions == 2
    and .total == {input_tokens:307, cached_input_tokens:31, output_tokens:14, reasoning_output_tokens:3}' \
    "codex totals are cumulative per session"
  pass "codex usage takes each session file's maximum from the task's private home"
}

test_codex_shared_store_matches_worktree_and_time() {
  local d dir
  d=$(make_harness_case codex-shared codex)
  dir="$d/user/.codex/sessions/2026/01/01"
  codex_open "$dir/mine.jsonl" "$d/wt" "$((START + 5))"
  codex_total "$dir/mine.jsonl" 40 4 4 1
  codex_open "$dir/earlier.jsonl" "$d/wt" "$((START - 500))"
  codex_total "$dir/earlier.jsonl" 999 0 0 0
  codex_open "$dir/other.jsonl" "$d/other" "$((START + 5))"
  codex_total "$dir/other.jsonl" 999 0 0 0
  in_user_home "$d" record task >/dev/null || fail "codex shared record failed"
  assert_worker "$d" '.match == "worktree" and .sessions == 1 and .total.input_tokens == 40' \
    "the shared codex store must match worktree and spawn time"
  pass "codex without a private home matches by worktree and spawn time"
}

test_unreadable_or_unmatched_spend_stays_unknown() {
  local d out store
  d=$(make_harness_case no-match claude)
  in_user_home "$d" record task >/dev/null || fail "record without transcripts failed"
  assert_worker "$d" '. == "unknown"' "no transcript must stay unknown"
  d=$(make_harness_case other-harness grok)
  store="$d/user/.claude/projects/$(slug "$d/wt")"
  claude_open "$store/aaa.jsonl" "$d/wt" "$((START + 5))"
  claude_reply "$store/aaa.jsonl" msg_1 1 1 1 1
  in_user_home "$d" record task >/dev/null || fail "record for another harness failed"
  assert_worker "$d" '. == "unknown"' "another harness must stay unknown"
  d=$(make_harness_case broken claude)
  store="$d/user/.claude/projects/$(slug "$d/wt")"
  # A directory where a transcript is expected makes the read fail.
  mkdir -p "$store/aaa.jsonl"
  out=$(in_user_home "$d" record task) || fail "a reading failure must not fail the record: $out"
  assert_worker "$d" '. == "unknown"' "a reading failure must stay unknown"
  pass "unmatched, unsupported, and unreadable spend is recorded as unknown"
}

test_record_and_query
test_disabled_without_flag
test_claude_counts_each_reply_once
test_claude_relaunch_keeps_earlier_sessions
test_claude_inbox_in_a_home_path_with_spaces
test_claude_inbox_fallback
test_codex_takes_each_session_maximum
test_codex_shared_store_matches_worktree_and_time
test_unreadable_or_unmatched_spend_stays_unknown
