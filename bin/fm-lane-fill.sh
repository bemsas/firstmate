#!/usr/bin/env bash
# fm-lane-fill.sh - keep this home's lanes full in code: a 60-second dispatcher
# that starts the next ready, merge-bound backlog task on a Claude builder when
# a lane frees, and closes idle worker panes that hold no unlanded work. No
# model turn decides either step.
#
# Usage:
#   fm-lane-fill.sh [scan]   one dispatch pass, in the foreground
#   fm-lane-fill.sh loop     the dispatcher: a pass every FM_LANE_FILL_INTERVAL
#                            seconds (default 60) while config/lane-fill is valid
#   fm-lane-fill.sh ensure   the watcher check's entry point: start the loop if
#                            it is not running, and print its unread summaries
#   fm-lane-fill.sh arm      write and register state/lane-fill.check.sh
#   fm-lane-fill.sh disarm   remove the check shim and its trust binding, and
#                            stop the loop
#   fm-lane-fill.sh --help
#
# The dispatcher is OFF unless config/lane-fill exists in this home. The file
# holds one word: `dry-run` (also what an empty file means) or `live`; anything
# else leaves it inert and reports that on stderr. It is local, gitignored, and
# never inherited by a secondmate home (docs/configuration.md "Lane fill").
# The loop is one process per home (state/.lane-fill.loop holds its pid); it
# exits by itself once the file is gone or invalid, and the watcher's check,
# which runs every FM_CHECK_INTERVAL, restarts it if it died.
#
# Gates, read fresh on every pass; any one that does not pass starts nothing:
#   - capacity: bin/fm-capacity.sh --json. Without config/lane-capacity nothing
#     starts; otherwise verdict.admit must be true and at most
#     verdict.free_lanes tasks start in one pass.
#   - quota: the same document's quota, which config/lane-capacity enables with
#     `quota-provider claude`. It must name claude with an all-models runway of
#     through_reset or projected_exhaustion; none, unknown, or exhausted_now
#     starts nothing.
#   - accounts: a home that declares config/claude-accounts starts nothing,
#     because every Claude spawn there needs an --account chosen by the
#     quota-array-dispatch skill's gates and ranking, which can end in a
#     decision for firstmate or the captain.
#   - daily cap: starts per UTC day in this home stay under twice the lane
#     target (cap.target, or lanes.count plus verdict.free_lanes when the
#     capacity has no fixed target); FM_LANE_FILL_DAILY_CAP overrides it.
#     state/.lane-fill.starts records each start as `<YYYY-MM-DD> <id>`.
# Every start also passes bin/fm-spawn.sh's own host gate and, with
# admit-spawns, its lane gate; a deferral (exit 75) ends the pass.
#
# A backlog item is started only when ALL of these hold:
#   - `bin/fm-tasks-axi.sh ready` lists it (queued, unblocked, unheld) with
#     kind ship, so scouts and other kinds are never speculative starts;
#   - this home has no state/<id>.meta for it yet;
#   - data/<id>/brief.md exists with a `Delivery contract: mode=<mode>` line
#     naming no-mistakes, direct-PR, or local-only (a named, merge-bound task);
#   - its repo is a project clone under projects/ whose registered posture
#     bin/fm-project-mode.sh reads, which supplies --yolo;
#   - every Setup `Base branch: <branch>` line in the brief agrees, and that
#     branch is passed as --base-branch;
#   - an `upstream-consent=<scope>` token on the Delivery contract line is
#     passed as --upstream-consent=<scope>, so the spawn's agreement check
#     sees the same one-task consent;
#   - a `Ship branch: <prefix><id>` line, when present, ends with the task id,
#     and any prefix other than the default fm/ (an empty one included) is
#     passed as --branch-prefix=<prefix>;
#   - when config/crew-dispatch.json is active, data/<id>/dispatch-resolution.json
#     is a clear selection of the claude harness, whose model and effort are
#     passed on; any other selection is left for firstmate;
#   - this brief has failed to start fewer than FM_LANE_FILL_MAX_FAILURES times
#     (default 2; state/.lane-fill.failures, reset when the brief changes);
#   - the dispatcher holds the task's claim: state/lane-fill.claims/<id> is
#     created atomically before the spawn and removed after it, and a claim
#     whose holder is gone is taken over.
# Any other unmet condition is logged once per brief and reason
# (state/.lane-fill.skipped) and checked again on every pass. Rows are taken in
# the order tasks-axi ready prints them. The start is
# `bin/fm-spawn.sh <id> <project> --mode <mode> --yolo <on|off>
# [--upstream-consent=<c>] [--base-branch <b>] [--branch-prefix=<p>]
# --harness claude [--model <m>]
# [--effort <e>]` and
# nothing else, so every refusal fm-spawn owns still applies.
#
# Idle sessions are closed in live mode by bin/fm-pane-retire.sh --apply, which
# owns the whole proof (finished worker, clean worktree, delivery safe off the
# pane, agent provably idle or gone); it never removes a task record, so a
# lane's metadata, and its count against a fixed cap, stays until teardown
# after landing (config/auto-land frees it at merge).
#
# Everything is appended to state/lane-fill.log as `<utc> <line>`:
# `would start <id> ...` (dry-run, once per brief), `starting <id> ...`,
# `started <id>`, `deferred <id>: ...`, `start failed <id> (n/limit): ...`,
# `gave up <id> ...`, `skip <id>: ...`, `hold: ...` (a gate that stopped the
# pass, once per reason), and pane-retire's closed/refused lines. A live pass
# that started, failed, gave up, or closed anything appends one summary line to
# state/.lane-fill.report; `ensure` and `scan` print and clear those lines, so
# the watcher turns them into one `check:` wake.
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG_DIR="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
CONFIG="$CONFIG_DIR/lane-fill"
PROJECTS="$FM_HOME/projects"
LOG="$STATE/lane-fill.log"
LOCK="$STATE/.lane-fill.lock"
LOOP_PID="$STATE/.lane-fill.loop"
REPORT="$STATE/.lane-fill.report"
FAILURES="$STATE/.lane-fill.failures"
SKIPPED="$STATE/.lane-fill.skipped"
DRY_SEEN="$STATE/.lane-fill.dry-run"
HOLDS="$STATE/.lane-fill.holds"
STARTS="$STATE/.lane-fill.starts"
CLAIMS="$STATE/lane-fill.claims"
CHECK_ID=lane-fill
CHECK_SHIM="$STATE/$CHECK_ID.check.sh"
REGISTER_BIN="$SCRIPT_DIR/fm-check-register.sh"
INTERVAL=${FM_LANE_FILL_INTERVAL:-60}
MAX_FAILURES=${FM_LANE_FILL_MAX_FAILURES:-2}
case "$INTERVAL" in ''|*[!0-9]*|0) INTERVAL=60 ;; esac
case "$MAX_FAILURES" in ''|*[!0-9]*|0) MAX_FAILURES=2 ;; esac

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

usage() {
  cat <<'EOF'
Usage:
  fm-lane-fill.sh [scan]   one dispatch pass in the foreground
  fm-lane-fill.sh loop     run a pass every 60 seconds while config/lane-fill is valid
  fm-lane-fill.sh ensure   start the loop if it is not running; print unread summaries
  fm-lane-fill.sh arm      write and register state/lane-fill.check.sh
  fm-lane-fill.sh disarm   remove the check shim and stop the loop
  fm-lane-fill.sh --help   print this help

Off unless config/lane-fill exists; its one word is `dry-run` (default) or `live`.
See docs/configuration.md "Lane fill".
EOF
}

now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

log_line() {
  mkdir -p "$STATE" 2>/dev/null || return 0
  printf '%s %s\n' "$(now_utc)" "$1" >> "$LOG"
}

# Prints dry-run or live. Returns 1 when off, 2 when the file is not one valid word.
config_mode() {
  local line setting=''
  [ -f "$CONFIG" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [ -n "$line" ] || continue
    [ -z "$setting" ] || return 2
    setting=$line
  done < "$CONFIG"
  case "$setting" in
    ''|dry-run) printf 'dry-run\n' ;;
    live) printf 'live\n' ;;
    *) return 2 ;;
  esac
}

file_stamp() {  # <file> -> size:mtime, stable while the file is unchanged
  local m
  m=$(stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null) || return 1
  printf '%s:%s\n' "$(wc -c < "$1" | tr -d '[:space:]')" "$m"
}

memo_get() {  # <file> <id> -> the rest of that id's line
  [ -f "$1" ] || return 0
  awk -v id="$2" '$1 == id { sub(/^[^ ]+ /, ""); print; exit }' "$1"
}

memo_set() {  # <file> <id> <value>: one line per id
  local tmp
  tmp=$(mktemp "$1.XXXXXX") || return 0
  { [ ! -f "$1" ] || awk -v id="$2" '$1 != id' "$1"; printf '%s %s\n' "$2" "$3"; } > "$tmp" \
    && mv -f -- "$tmp" "$1"
  [ ! -e "$tmp" ] || rm -f -- "$tmp"
}

reason_key() { printf '%s' "$1" | cksum | cut -d' ' -f1; }

skip() {  # <id> <stamp> <reason>: log once per brief and reason
  local key
  key="$2 $(reason_key "$3")"
  [ "$(memo_get "$SKIPPED" "$1")" != "$key" ] || return 0
  log_line "skip $1: $3"
  memo_set "$SKIPPED" "$1" "$key"
}

hold() {  # <reason>: a gate stopped the pass; log once per reason
  local key
  key=$(reason_key "$1")
  [ "$(memo_get "$HOLDS" pass)" != "$key" ] || return 0
  log_line "hold: $1"
  memo_set "$HOLDS" pass "$key"
}

failures_of() {  # <id> <stamp> -> count for this brief
  local v
  v=$(memo_get "$FAILURES" "$1")
  if [ -n "$v" ] && [ "${v% *}" = "$2" ]; then printf '%s\n' "${v#* }"; else printf '0\n'; fi
}

# ready_ships: print "<id> <repo>" for each ready ship row of this home's backlog.
ready_ships() {
  local out
  out=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-tasks-axi.sh" ready 2>/dev/null </dev/null) || return 1
  printf '%s\n' "$out" | awk '
    /^help\[/ { exit }
    /^ready\[/ { rows = 1; next }
    rows && /^  [^ ]/ {
      line = substr($0, 3)
      n = split(line, f, ",")
      if (n < 4) next
      repo = f[4]; gsub(/"/, "", repo)
      if (f[3] == "ship") print f[1], repo
      next
    }
    { rows = 0 }'
}

# plan_one <id> <repo>: print `<id>\t<stamp>\t<project>\t<args>` for a task that
# may start now, or log why not and return 1.
plan_one() {
  local id=$1 repo=$2 brief stamp mode bases base posture yolo project rec harness model effort branch prefix='' consent
  fm_pr_task_id_valid "$id" || return 1
  [ ! -e "$STATE/$id.meta" ] || return 1
  brief="$DATA/$id/brief.md"
  if [ ! -f "$brief" ] || [ -L "$brief" ]; then
    skip "$id" none "no prepared brief at data/$id/brief.md"
    return 1
  fi
  stamp=$(file_stamp "$brief") || return 1
  if [ "$(failures_of "$id" "$stamp")" -ge "$MAX_FAILURES" ]; then
    return 1
  fi
  mode=$(awk '/^Delivery contract: mode=/ {
      m = substr($0, 25); sub(/ .*/, "", m)
      if (m == "no-mistakes" || m == "direct-PR" || m == "local-only") { print m; exit }
    }' "$brief")
  if [ -z "$mode" ]; then
    skip "$id" "$stamp" "the brief has no merge-bound Delivery contract line"
    return 1
  fi
  consent=$(sed -n 's/^Delivery contract: mode=[^ ]*.*[[:space:]]upstream-consent=\([^ ]*\).*$/\1/p' "$brief" | head -n 1)
  bases=$(sed -n 's/^Base branch: \([^[:space:]][^[:space:]]*\)$/\1/p' "$brief" | sort -u)
  if [ "$(printf '%s' "$bases" | grep -c .)" -gt 1 ]; then
    skip "$id" "$stamp" "the brief names more than one base branch"
    return 1
  fi
  base=$bases
  branch=$(sed -n 's/^Ship branch: //p' "$brief" | head -n 1)
  if [ -n "$branch" ]; then
    case "$branch" in
      *[[:space:]]*) skip "$id" "$stamp" "the brief's ship branch has a space"; return 1 ;;
      *"$id") [ "${branch%"$id"}" = fm/ ] || prefix=" --branch-prefix=${branch%"$id"}" ;;
      *) skip "$id" "$stamp" "the brief's ship branch does not end with the task id"; return 1 ;;
    esac
  fi
  case "$repo" in
    ''|-|*/*|.*) skip "$id" "$stamp" "the backlog item names no project"; return 1 ;;
  esac
  project="$PROJECTS/$repo"
  if [ ! -d "$project" ]; then
    skip "$id" "$stamp" "project $repo has no clone under projects/"
    return 1
  fi
  posture=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-project-mode.sh" "$repo" 2>/dev/null </dev/null) || posture=
  yolo=${posture#* }
  case "$yolo" in
    on|off) ;;
    *) skip "$id" "$stamp" "project $repo has no readable registered posture"; return 1 ;;
  esac
  model=
  effort=
  if [ -f "$CONFIG_DIR/crew-dispatch.json" ]; then
    rec="$DATA/$id/dispatch-resolution.json"
    harness=$(jq -r 'select(.status == "clear") | .profile.harness // ""' "$rec" 2>/dev/null) || harness=
    if [ "$harness" != claude ]; then
      skip "$id" "$stamp" "crew dispatch is active and its resolution does not select claude"
      return 1
    fi
    model=$(jq -r '.profile.model // ""' "$rec" 2>/dev/null) || model=
    effort=$(jq -r '.profile.effort // ""' "$rec" 2>/dev/null) || effort=
  fi
  printf '%s\t%s\t%s\t--mode %s --yolo %s%s%s%s --harness claude%s%s\n' "$id" "$stamp" "$project" "$mode" "$yolo" \
    "${consent:+ --upstream-consent=$consent}" "${base:+ --base-branch $base}" "$prefix" \
    "${model:+ --model $model}" "${effort:+ --effort $effort}"
}

# claim <id>: take the task's claim atomically; a claim whose holder is gone is
# taken over. Returns 1 when another live holder has it.
claim() {
  local dir="$CLAIMS/$1" pid
  mkdir -p "$CLAIMS" 2>/dev/null || return 1
  if ! mkdir "$dir" 2>/dev/null; then
    pid=$(cat "$dir/pid" 2>/dev/null) || pid=
    case "$pid" in ''|*[!0-9]*) ;; *) ! kill -0 "$pid" 2>/dev/null || return 1 ;; esac
    rm -rf -- "$dir"
    mkdir "$dir" 2>/dev/null || return 1
  fi
  printf '%s\n' "$$" > "$dir/pid"
}

release_claim() { rm -rf -- "${CLAIMS:?}/$1"; }

starts_today() {
  local day
  day=$(date -u +%Y-%m-%d)
  [ -f "$STARTS" ] || { printf '0\n'; return 0; }
  awk -v d="$day" '$1 == d { n++ } END { print n + 0 }' "$STARTS"
}

record_start() {  # <id>: keep only today's rows
  local day tmp
  day=$(date -u +%Y-%m-%d)
  tmp=$(mktemp "$STARTS.XXXXXX") || return 0
  { [ ! -f "$STARTS" ] || awk -v d="$day" '$1 == d' "$STARTS"; printf '%s %s\n' "$day" "$1"; } > "$tmp" \
    && mv -f -- "$tmp" "$STARTS"
  [ ! -e "$tmp" ] || rm -f -- "$tmp"
}

report() {  # <mode> <started> <failed> <gaveup> <closes> <deferred>
  local note=
  [ "$1" = live ] || return 0
  [ $(($2 + $3 + $5 + $6)) -gt 0 ] || return 0
  [ "$4" -eq 0 ] || note="; gave up on $4 task(s)"
  [ "$6" -eq 0 ] || note="$note; deferred by the host or lane gate"
  printf 'lane-fill: started %s, failed %s, closed %s idle pane(s)%s; see state/lane-fill.log\n' \
    "$2" "$3" "$5" "$note" >> "$REPORT"
}

# print_report: drain the summaries under LOCK, so a pass cannot append
# between the read and the removal; a busy lock leaves them for the next call.
print_report() {
  local tmp
  [ -s "$REPORT" ] || return 0
  fm_lock_try_acquire "$LOCK" || return 0
  tmp=$(mktemp "$STATE/.lane-fill.report-out.XXXXXX") || { fm_lock_release "$LOCK"; return 0; }
  if [ -s "$REPORT" ] && mv -f -- "$REPORT" "$tmp"; then
    fm_lock_release "$LOCK"
    cat "$tmp"
  else
    fm_lock_release "$LOCK"
  fi
  rm -f -- "$tmp"
}

# --- one pass ---------------------------------------------------------------

# pass <mode>: gates, plan, and starts. Caller holds LOCK.
pass() {
  local mode=$1 cap admit free target daily used left runway provider rows id repo row stamp project args
  local out rc first n=0 started=0 failed=0 gaveup=0 closes=0 deferred=0 line fails
  if [ "$mode" = live ]; then
    out=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-pane-retire.sh" --apply 2>&1 </dev/null) || true
    while IFS= read -r line; do
      case "$line" in
        "closed "*) closes=$((closes + 1)); log_line "pane-retire: $line" ;;
        "refused "*) log_line "pane-retire: $line" ;;
      esac
    done <<< "$out"
  fi

  free=0
  if [ ! -f "$CONFIG_DIR/lane-capacity" ]; then
    hold "no config/lane-capacity, so there is no lane target to fill"
  elif ! cap=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-capacity.sh" --json 2>/dev/null </dev/null) \
    || ! admit=$(printf '%s' "$cap" | jq -er '.verdict.admit | tostring' 2>/dev/null) \
    || ! free=$(printf '%s' "$cap" | jq -er '.verdict.free_lanes // 0 | floor | tostring' 2>/dev/null); then
    free=0
    hold "lane capacity could not be read"
  else
    case "$free" in ''|*[!0-9]*) free=0 ;; esac
    provider=$(printf '%s' "$cap" | jq -r '.quota.provider // ""' 2>/dev/null) || provider=
    runway=$(printf '%s' "$cap" | jq -r '.quota.runway // ""' 2>/dev/null) || runway=
    target=$(printf '%s' "$cap" | jq -r '
      if (.cap.target | type) == "number" then .cap.target
      else ((.lanes.count // 0) + (.verdict.free_lanes // 0)) end | floor | tostring' 2>/dev/null) || target=0
    case "$target" in ''|*[!0-9]*) target=0 ;; esac
    daily=${FM_LANE_FILL_DAILY_CAP:-$((2 * target))}
    case "$daily" in ''|*[!0-9]*) daily=$((2 * target)) ;; esac
    used=$(starts_today)
    if [ "$admit" != true ]; then
      free=0
      hold "the lane capacity verdict does not admit"
    elif [ "$provider" != claude ]; then
      free=0
      hold "no claude quota gate: add 'quota-provider claude' to config/lane-capacity"
    elif [ "$runway" != through_reset ] && [ "$runway" != projected_exhaustion ]; then
      free=0
      hold "claude quota runway is ${runway:-unreadable}"
    elif [ -e "$CONFIG_DIR/claude-accounts" ]; then
      free=0
      hold "config/claude-accounts is declared, so each start needs an --account that quota-array-dispatch chooses; firstmate dispatches here"
    elif [ "$used" -ge "$daily" ]; then
      free=0
      hold "daily start cap reached ($used of $daily)"
    else
      left=$((daily - used))
      [ "$free" -le "$left" ] || free=$left
    fi
  fi
  if [ "$free" -le 0 ]; then
    report "$mode" "$started" "$failed" "$gaveup" "$closes" "$deferred"
    return 0
  fi
  memo_set "$HOLDS" pass none

  if ! rows=$(ready_ships); then
    hold "the backlog could not be read"
    report "$mode" "$started" "$failed" "$gaveup" "$closes" "$deferred"
    return 0
  fi
  while read -r id repo; do
    [ -n "$id" ] || continue
    [ "$n" -lt "$free" ] || break
    row=$(plan_one "$id" "$repo") || continue
    IFS="$(printf '\t')" read -r id stamp project args <<< "$row"
    n=$((n + 1))
    if [ "$mode" != live ]; then
      if [ "$(memo_get "$DRY_SEEN" "$id")" != "$stamp" ]; then
        log_line "would start $id $project $args"
        memo_set "$DRY_SEEN" "$id" "$stamp"
      fi
      continue
    fi
    if ! claim "$id"; then
      log_line "skip $id: another dispatcher holds its claim"
      continue
    fi
    log_line "starting $id $project $args"
    rc=0
    # shellcheck disable=SC2086  # args is the planned flag list, one word each.
    out=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-spawn.sh" "$id" "$project" $args 2>&1 </dev/null) || rc=$?
    release_claim "$id"
    first=$(printf '%s\n' "$out" | grep -m1 -E '^(error|deferred)' | cut -c1-200)
    case "$rc" in
      0) started=$((started + 1)); record_start "$id"; log_line "started $id" ;;
      75) deferred=1; log_line "deferred $id: ${first:-exit 75}"; break ;;
      *)
        fails=$(( $(failures_of "$id" "$stamp") + 1 ))
        memo_set "$FAILURES" "$id" "$stamp $fails"
        failed=$((failed + 1))
        log_line "start failed $id ($fails/$MAX_FAILURES): ${first:-exit $rc}"
        if [ "$fails" -ge "$MAX_FAILURES" ]; then
          gaveup=$((gaveup + 1))
          log_line "gave up $id after $fails failed starts; it starts again only after its brief changes"
        fi
        ;;
    esac
  done <<< "$rows"
  report "$mode" "$started" "$failed" "$gaveup" "$closes" "$deferred"
}

# one_pass: config check, lock, pass. Returns 2 for an invalid config, 3 when off.
one_pass() {
  local mode_rc=0 mode
  mode=$(config_mode) || mode_rc=$?
  case "$mode_rc" in
    0) ;;
    1) return 3 ;;
    *) printf 'fm-lane-fill: %s must hold one word, dry-run or live; lane fill is inert\n' "$CONFIG" >&2; return 2 ;;
  esac
  command -v jq >/dev/null 2>&1 || { printf 'fm-lane-fill: jq is required\n' >&2; return 1; }
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || return 0
  fm_lock_try_acquire "$LOCK" || return 0
  pass "$mode"
  fm_lock_release "$LOCK"
  return 0
}

action_scan() {
  local rc=0
  one_pass || rc=$?
  case "$rc" in 3) return 0 ;; 0) print_report ;; *) return "$rc" ;; esac
}

loop_alive() {
  local pid
  pid=$(cat "$LOOP_PID" 2>/dev/null) || return 1
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null
}

action_loop() {
  local rc
  mkdir -p "$STATE" || return 1
  fm_lock_try_acquire "$LOCK" || return 0
  if loop_alive && [ "$(cat "$LOOP_PID")" != "$$" ]; then
    fm_lock_release "$LOCK"
    return 0
  fi
  printf '%s\n' "$$" > "$LOOP_PID"
  fm_lock_release "$LOCK"
  trap '[ "$(cat "$LOOP_PID" 2>/dev/null)" != "$$" ] || rm -f -- "$LOOP_PID"' EXIT
  while :; do
    rc=0
    one_pass 2>/dev/null || rc=$?
    [ "$rc" -ne 2 ] && [ "$rc" -ne 3 ] || return 0
    [ "$(cat "$LOOP_PID" 2>/dev/null)" = "$$" ] || return 0
    sleep "$INTERVAL"
  done
}

action_ensure() {
  local mode_rc=0
  config_mode >/dev/null || mode_rc=$?
  case "$mode_rc" in
    0) ;;
    1) return 0 ;;
    *) printf 'fm-lane-fill: %s must hold one word, dry-run or live; lane fill is inert\n' "$CONFIG" >&2; return 2 ;;
  esac
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || return 0
  if ! loop_alive; then
    # The loop must leave the check's process group: the watcher stops what is
    # left of that group when the check returns.
    if command -v setsid >/dev/null 2>&1; then
      setsid nohup bash "$SCRIPT_DIR/fm-lane-fill.sh" loop </dev/null >/dev/null 2>&1 &
    elif command -v perl >/dev/null 2>&1; then
      nohup perl -MPOSIX -e 'POSIX::setsid() != -1 or exit 126; exec @ARGV or exit 127' \
        bash "$SCRIPT_DIR/fm-lane-fill.sh" loop </dev/null >/dev/null 2>&1 &
    else
      printf 'fm-lane-fill: neither setsid nor perl can detach the dispatcher here; it was not started\n' >&2
      return 1
    fi
  fi
  print_report
}

# --- arm / disarm -----------------------------------------------------------

action_arm() {
  local mode_rc=0 home device tmp
  config_mode >/dev/null || mode_rc=$?
  if [ "$mode_rc" -ne 0 ]; then
    printf 'fm-lane-fill: write %s (one word: dry-run or live) before arming\n' "$CONFIG" >&2
    return 1
  fi
  mkdir -p "$STATE" || return 1
  case "$FM_HOME" in
    /*) home=$FM_HOME ;;
    *) home=$(CDPATH='' cd -- "$FM_HOME" 2>/dev/null && pwd -P) || return 1 ;;
  esac
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || return 1
  device=$(fm_pr_file_device "$STATE") || return 1
  fm_pr_regular_destination_on_device_or_absent "$CHECK_SHIM" "$device" || return 1
  tmp=$(umask 077; mktemp "$STATE/.fm-lane-fill-check.XXXXXX") || return 1
  if ! {
    printf '%s\n' \
      '#!/usr/bin/env bash' \
      '# Auto-generated by fm-lane-fill.sh - lane-fill dispatcher keeper shim.' \
      '# The watcher validates these bytes, then dispatches the trusted script.' \
      "export FM_HOME=$(printf '%q' "$home")" \
      "exec $(printf '%q' "$SCRIPT_DIR/fm-lane-fill.sh") ensure"
  } > "$tmp" || ! chmod 0700 "$tmp" || ! fm_pr_private_file_valid "$tmp" 700 "$device" \
    || ! mv -f -- "$tmp" "$CHECK_SHIM"; then
    rm -f -- "$tmp"
    return 1
  fi
  if ! FM_HOME="$home" "$REGISTER_BIN" "$CHECK_ID" >/dev/null; then
    rm -f -- "$CHECK_SHIM"
    printf 'fm-lane-fill: could not register %s\n' "$CHECK_SHIM" >&2
    return 1
  fi
  printf 'armed: state/%s.check.sh\n' "$CHECK_ID"
}

action_disarm() {
  local pid
  rm -f -- "$CHECK_SHIM" "$STATE/$CHECK_ID.check-trust"
  if loop_alive; then
    pid=$(cat "$LOOP_PID")
    kill "$pid" 2>/dev/null || true
  fi
  rm -f -- "$LOOP_PID"
  printf 'disarmed: state/%s.check.sh\n' "$CHECK_ID"
}

case "${1:-scan}" in
  scan) action_scan ;;
  loop) action_loop ;;
  ensure) action_ensure ;;
  arm) action_arm ;;
  disarm) action_disarm ;;
  -h|--help) usage ;;
  *) printf 'fm-lane-fill: unknown action: %s\n' "$1" >&2; usage >&2; exit 2 ;;
esac
