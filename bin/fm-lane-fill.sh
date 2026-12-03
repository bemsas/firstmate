#!/usr/bin/env bash
# fm-lane-fill.sh - keep this home's lanes full in code: launch Claude builders
# on named, merge-bound backlog tasks up to the configured lane capacity, and
# close idle worker panes that hold no unlanded work. No model turn decides
# either step.
#
# Usage:
#   fm-lane-fill.sh [scan]   one pass (the watcher check's entry point)
#   fm-lane-fill.sh arm      write and register state/lane-fill.check.sh
#   fm-lane-fill.sh disarm   remove the check shim and its trust binding
#   fm-lane-fill.sh --help
#
# The step is OFF unless config/lane-fill exists in this home. The file holds
# one word: `dry-run` (also what an empty file means) or `live`; anything else
# leaves it inert and `scan` reports that on stderr. It is local, gitignored,
# and never inherited by a secondmate home (docs/configuration.md "Lane fill").
#
# Capacity is bin/fm-capacity.sh's own verdict, never invented here: with no
# config/lane-capacity nothing is launched, and otherwise at most
# verdict.free_lanes tasks are planned, and none unless verdict.admit is true.
# Every launch still passes bin/fm-spawn.sh's host gate and, with admit-spawns,
# its lane gate; a deferral (exit 75) ends the batch with the rest still queued.
#
# A backlog item is launched only when ALL of these hold:
#   - `bin/fm-tasks-axi.sh ready` lists it (queued, unblocked, unheld) with
#     kind ship, so scouts and other kinds are never speculative launches;
#   - this home has no state/<id>.meta for it yet;
#   - data/<id>/brief.md exists with a `Delivery contract: mode=<mode>` line
#     naming no-mistakes, direct-PR, or local-only (a named, merge-bound task);
#   - its repo is a project clone under projects/ whose registered posture
#     bin/fm-project-mode.sh reads, which supplies --yolo;
#   - every Setup `Base branch: <branch>` line in the brief agrees, and that
#     branch is passed as --base-branch;
#   - when config/crew-dispatch.json is active, data/<id>/dispatch-resolution.json
#     is a clear selection of the claude harness, whose model and effort are
#     passed on; any other selection is left for firstmate;
#   - an earlier refused launch of the same brief is not retried until the
#     brief changes (state/.lane-fill.refused); any other unmet condition is
#     logged once per brief and reason (state/.lane-fill.skipped) and checked
#     again on every pass.
# Rows are taken in the order tasks-axi ready prints them. The launch is
# `bin/fm-spawn.sh <id> <project> --mode <mode> --yolo <on|off>
# [--base-branch <b>] --harness claude [--model <m>] [--effort <e>]` and
# nothing else, so every refusal fm-spawn owns still applies.
#
# Idle sessions are closed by bin/fm-pane-retire.sh --apply, which owns the
# whole proof (finished worker, clean worktree, delivery safe off the pane,
# agent provably idle or gone); it never removes a task record, so a lane's
# metadata, and its count against a fixed cap, stays until teardown after
# landing (config/auto-land frees it at merge).
#
# Launching and closing take longer than a watcher check, so a live scan plans
# under state/.lane-fill.lock and runs the plan in one detached batch whose pid
# is state/.lane-fill.batch; no new plan starts while that batch lives. A
# dry-run scan only logs each planned launch once per brief and closes
# nothing. Everything is appended to state/lane-fill.log as
# `<utc> <line>`: `would launch <id> ...`, `launching <id> ...`,
# `launched <id>`, `deferred <id>: ...`, `launch refused <id>: ...`,
# `skip <id>: ...` (once per brief and reason), and pane-retire's closed/refused lines.
# The scan after a batch finished prints that batch's one-line summary once,
# which the watcher turns into a `check:` wake.
# FM_LANE_FILL_FOREGROUND=1 runs the batch inline (tests).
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
BATCH_PID="$STATE/.lane-fill.batch"
REPORT="$STATE/.lane-fill.report"
REFUSED="$STATE/.lane-fill.refused"
SKIPPED="$STATE/.lane-fill.skipped"
DRY_SEEN="$STATE/.lane-fill.dry-run"
CHECK_ID=lane-fill
CHECK_SHIM="$STATE/$CHECK_ID.check.sh"
REGISTER_BIN="$SCRIPT_DIR/fm-check-register.sh"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"

usage() {
  cat <<'EOF'
Usage:
  fm-lane-fill.sh [scan]   launch Claude builders on ready, named ship tasks up to lane capacity
  fm-lane-fill.sh arm      write and register state/lane-fill.check.sh
  fm-lane-fill.sh disarm   remove the check shim and its trust binding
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

memo_has() {  # <file> <id> <key>
  [ -f "$1" ] && grep -Fxq "$2 $3" "$1"
}

memo_set() {  # <file> <id> <key>: one line per id
  local tmp
  tmp=$(mktemp "$1.XXXXXX") || return 0
  { [ ! -f "$1" ] || awk -v id="$2" '$1 != id' "$1"; printf '%s %s\n' "$2" "$3"; } > "$tmp" \
    && mv -f -- "$tmp" "$1"
  [ ! -e "$tmp" ] || rm -f -- "$tmp"
}

# A refused launch is not retried until its brief changes; a skip is only
# logged once for the same reason and is re-evaluated on every pass.
refused_before() { memo_has "$REFUSED" "$1" "$2"; }
remember_refusal() { memo_set "$REFUSED" "$1" "$2"; }

skip() {  # <id> <stamp> <reason>
  local key
  key="$2 $(printf '%s' "$3" | cksum | cut -d' ' -f1)"
  memo_has "$SKIPPED" "$1" "$key" && return 0
  log_line "skip $1: $3"
  memo_set "$SKIPPED" "$1" "$key"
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

# plan_one <id> <repo>: print the plan line `<id>\t<project>\t<args...>` or
# log why the item is not launched. Returns 1 when it is not launchable.
plan_one() {
  local id=$1 repo=$2 brief stamp mode bases base posture yolo project rec harness model effort
  fm_pr_task_id_valid "$id" || return 1
  [ ! -e "$STATE/$id.meta" ] || return 1
  brief="$DATA/$id/brief.md"
  if [ ! -f "$brief" ] || [ -L "$brief" ]; then
    skip "$id" none "no prepared brief at data/$id/brief.md"
    return 1
  fi
  stamp=$(file_stamp "$brief") || return 1
  refused_before "$id" "$stamp" && return 1
  mode=$(awk '/^Delivery contract: mode=/ {
      m = substr($0, 25); sub(/ .*/, "", m)
      if (m == "no-mistakes" || m == "direct-PR" || m == "local-only") { print m; exit }
    }' "$brief")
  if [ -z "$mode" ]; then
    skip "$id" "$stamp" "the brief has no merge-bound Delivery contract line"
    return 1
  fi
  bases=$(sed -n 's/^Base branch: \([^[:space:]][^[:space:]]*\)$/\1/p' "$brief" | sort -u)
  if [ "$(printf '%s' "$bases" | grep -c .)" -gt 1 ]; then
    skip "$id" "$stamp" "the brief names more than one base branch"
    return 1
  fi
  base=$bases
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
  printf '%s\t%s\t%s\t--mode %s --yolo %s%s --harness claude%s%s\n' "$id" "$stamp" "$project" "$mode" "$yolo" \
    "${base:+ --base-branch $base}" "${model:+ --model $model}" "${effort:+ --effort $effort}"
}

# --- the detached batch -----------------------------------------------------

run_batch() {  # <plan-file> <mode>
  local plan=$1 mode=$2 id stamp project args out rc first launched=0 deferred=0 refused=0 closes=0 line
  if [ "$mode" = live ]; then
    out=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-pane-retire.sh" --apply 2>&1 </dev/null) || true
    while IFS= read -r line; do
      case "$line" in
        "closed "*) closes=$((closes + 1)); log_line "pane-retire: $line" ;;
        "refused "*) log_line "pane-retire: $line" ;;
      esac
    done <<< "$out"
  fi
  while IFS="$(printf '\t')" read -r id stamp project args; do
    [ -n "$id" ] || continue
    if [ "$mode" != live ]; then
      # A dry run logs each planned launch once per brief, not every pass.
      if ! { [ -f "$DRY_SEEN" ] && grep -Fxq "$id $stamp" "$DRY_SEEN"; }; then
        log_line "would launch $id $project $args"
        printf '%s %s\n' "$id" "$stamp" >> "$DRY_SEEN"
      fi
      continue
    fi
    log_line "launching $id $project $args"
    rc=0
    # shellcheck disable=SC2086  # args is the planned flag list, one word each.
    out=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-spawn.sh" "$id" "$project" $args 2>&1 </dev/null) || rc=$?
    first=$(printf '%s\n' "$out" | grep -m1 -E '^(error|deferred)' | cut -c1-200)
    case "$rc" in
      0) launched=$((launched + 1)); log_line "launched $id" ;;
      75) deferred=1; log_line "deferred $id: ${first:-exit 75}"; break ;;
      *) refused=$((refused + 1)); remember_refusal "$id" "$stamp"
         log_line "launch refused $id: ${first:-exit $rc}" ;;
    esac
  done < "$plan"
  if [ "$mode" = live ] && [ $((launched + refused + closes + deferred)) -gt 0 ]; then
    line=
    [ "$deferred" -eq 0 ] || line='; deferred by the host or lane gate'
    printf 'lane-fill: launched %s, refused %s, closed %s idle pane(s)%s; see state/lane-fill.log\n' \
      "$launched" "$refused" "$closes" "$line" > "$REPORT"
  fi
}

# --- scan -------------------------------------------------------------------

batch_alive() {
  local pid
  [ -f "$BATCH_PID" ] || return 1
  pid=$(cat "$BATCH_PID" 2>/dev/null) || return 1
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null
}

action_scan() {
  local mode_rc=0 mode cap admit free plan id repo row rows n=0
  mode=$(config_mode) || mode_rc=$?
  case "$mode_rc" in
    0) ;;
    1) return 0 ;;
    *) printf 'fm-lane-fill: %s must hold one word, dry-run or live; lane fill is inert\n' "$CONFIG" >&2; return 2 ;;
  esac
  command -v jq >/dev/null 2>&1 || { printf 'fm-lane-fill: jq is required\n' >&2; return 1; }
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || return 0
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  fm_lock_try_acquire "$LOCK" || return 0
  trap 'fm_lock_release "$LOCK"' EXIT

  batch_alive && return 0
  rm -f -- "$BATCH_PID"
  if [ -s "$REPORT" ]; then
    cat "$REPORT"
    rm -f -- "$REPORT"
  fi

  plan=$(mktemp "$STATE/.lane-fill.plan.XXXXXX") || return 1
  free=0
  if [ ! -f "$CONFIG_DIR/lane-capacity" ]; then
    log_line "no config/lane-capacity, so no lane target to fill"
  elif cap=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-capacity.sh" --json 2>/dev/null </dev/null) \
    && admit=$(printf '%s' "$cap" | jq -r '.verdict.admit | tostring' 2>/dev/null) \
    && free=$(printf '%s' "$cap" | jq -r '.verdict.free_lanes // 0 | floor | tostring' 2>/dev/null); then
    case "$free" in ''|*[!0-9]*) free=0 ;; esac
    [ "$admit" = true ] || free=0
  else
    free=0
    log_line "lane capacity could not be read; nothing launched"
  fi
  if [ "$free" -gt 0 ]; then
    if rows=$(ready_ships); then
      while read -r id repo; do
        [ -n "$id" ] || continue
        [ "$n" -lt "$free" ] || break
        if row=$(plan_one "$id" "$repo"); then
          printf '%s\n' "$row" >> "$plan"
          n=$((n + 1))
        fi
      done <<< "$rows"
    else
      log_line "the backlog could not be read; nothing launched"
    fi
  fi

  if [ "$mode" = live ] && [ -z "${FM_LANE_FILL_FOREGROUND:-}" ]; then
    if command -v setsid >/dev/null 2>&1; then
      setsid nohup bash "$SCRIPT_DIR/fm-lane-fill.sh" _batch "$plan" "$mode" </dev/null >/dev/null 2>&1 &
    else
      nohup bash "$SCRIPT_DIR/fm-lane-fill.sh" _batch "$plan" "$mode" </dev/null >/dev/null 2>&1 &
    fi
    printf '%s\n' "$!" > "$BATCH_PID"
    return 0
  fi
  run_batch "$plan" "$mode"
  rm -f -- "$plan"
  if [ "$mode" = live ] && [ -s "$REPORT" ]; then
    cat "$REPORT"
    rm -f -- "$REPORT"
  fi
  return 0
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
      '# Auto-generated by fm-lane-fill.sh - lane-fill poll shim.' \
      '# The watcher validates these bytes, then dispatches the trusted scan.' \
      "export FM_HOME=$(printf '%q' "$home")" \
      "exec $(printf '%q' "$SCRIPT_DIR/fm-lane-fill.sh") scan"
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
  rm -f -- "$CHECK_SHIM" "$STATE/$CHECK_ID.check-trust"
  printf 'disarmed: state/%s.check.sh\n' "$CHECK_ID"
}

case "${1:-scan}" in
  scan) action_scan ;;
  _batch)
    [ "$#" -eq 3 ] || exit 2
    run_batch "$2" "$3"
    rm -f -- "$2"
    ;;
  arm) action_arm ;;
  disarm) action_disarm ;;
  -h|--help) usage ;;
  *) printf 'fm-lane-fill: unknown action: %s\n' "$1" >&2; usage >&2; exit 2 ;;
esac
