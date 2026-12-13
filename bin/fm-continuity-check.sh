#!/usr/bin/env bash
# fm-continuity-check.sh - one independent Linux desktop supervision check.
# Usage: FM_HOME=/path/to/primary bin/fm-continuity-check.sh
#
# Never drains, acknowledges, arms, restarts or takes a fleet lock. The only
# persistent output is this check's ledger: state/.continuity.log and, for
# record-backed harnesses, its operational-inbox/continuity-*.msg receipts.
# Each log line is a checkpoint: epoch, first missing beat observation, first
# attempted contact, last reserved send, and human-readable event.
# Flock and a write BEFORE each side effect protect overlapping or killed runs.
# A healthy or no-longer-due observation ends the episode.
set -u
umask 077
bin=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd) || exit 1

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in
    --help|-h)
      echo 'Usage: FM_HOME=/path/to/primary bin/fm-continuity-check.sh'
      echo 'Check once. See state/.continuity.log for contact attempts.'
      exit 0 ;;
  esac
  [ "$#" -eq 0 ] && [ -n "${FM_HOME:-}" ] || exit 2
  # Bound even a wedged local pane client, both manually and under systemd.
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$bin/fm-timeout-lib.sh"
  # shellcheck disable=SC2016 # The bounded child sources its own argument.
  fm_exec_timed 25 2 bash -c '. "$1" && check_continuity' _ "$bin/fm-continuity-check.sh"
fi

checkpoint() {
  local next="$missing $first $sent $1"
  [ "$next" != "$previous" ] || return 0
  printf '%s %s\n' "$now" "$next" >&9 || exit 1
  previous=$next
}

# The optional Stop hand-back already retries its own operational prompt.
handoff_active() {
  local owner token
  [ -s "$STATE/.supervision-handoff-pending" ] && [ -f "$STATE/.supervision-handoff-owner" ] || return 1
  IFS=$'\t' read -r owner token < "$STATE/.supervision-handoff-owner" || return 1
  [ -n "$token" ] && fm_pid_alive "$owner" && [ "$(fm_pid_identity "$owner")" = "$token" ]
}

# A parked primary can have only the posture record. Check both forms
# before probing the pane and again just before reserving a send.
posture_suppressed() {
  local mode
  if [ -e "$STATE/.afk" ]; then
    mode=$(fm_afk_mode "$STATE")
  else
    mode=$(fm_afk_contract_mode "$STATE") || return 1
  fi
  checkpoint "suppressed $mode $reason"
}

# Read the queue directly, including presented but unacknowledged rows. The
# row's enqueue time survives appends, re-presentation and partial acks.
overdue() {
  local old=
  fm_supervision_status "$STATE" 300
  [ "$FM_SUP_NEEDED" = true ] || [ "$FM_SUP_QUEUE_PENDING" = true ] || return 1
  if [ "$FM_SUP_QUEUE_PENDING" = true ]; then
    old=$(awk -F '\t' -v now="$now" '
      NF >= 5 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && now - $1 > 300 { print "yes"; exit }
    ' "$FM_WAKE_QUEUE" 2>/dev/null) || old=
    if [ "$old" = yes ]; then
      reason=unhandled-wake
      return 0
    fi
  fi
  # A one-shot owner exits on wake. Allow the whole 300s from its last
  # beat for the normal hand-back, and defer to a verified Stop claim.
  if fm_watcher_healthy "$STATE" "$bin/fm-watch.sh" 300 "$FM_HOME" \
    || [ "$FM_SUP_WATCHER_FRESH" = true ] \
    || fm_autoarm_claim_open "$STATE" 300; then
    return 1
  fi
  if [ ! -e "$STATE/.last-watcher-beat" ]; then
    [ "$missing" != 0 ] || missing=$now
    if [ "$((now - missing))" -lt 300 ]; then
      reason=waiting
      return 0
    fi
  fi
  reason=watcher-down
}

# The timer inherits no trusted target. Read the verified front end's pane
# coordinates, never a default pane, a caller override or a task endpoint.
pin_primary() {
  [ -f "$STATE/.lock" ] && [ ! -L "$STATE/.lock" ] || return 1
  pid=$(cat "$STATE/.lock") || return 1
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] && fm_harness_pid_alive "$pid" || return 1
  identity=$(fm_pid_identity "$pid") || return 1
  fm_session_lock_pid_predates_lock "$STATE" "$pid" || return 1
  if [ "$FM_HARNESS_IS_CLAUDE" = 1 ]; then
    harness=claude
  else
    harness=$("$bin/fm-harness.sh" ancestry "$pid") || return 1
    [[ "$harness" == 'comm '* ]] || return 1
    harness=${harness#comm }
  fi
  session_id=
  frontend=$pid
  if [ -e "$STATE/.lock-session" ] || [ -L "$STATE/.lock-session" ]; then
    session_id=$(fm_session_lock_recorded_session_id "$STATE") || return 1
    [ "$harness" = claude ] || return 1
    frontend=$(fm_session_lock_frontend "$STATE" "$pid" "$session_id") || frontend=$pid
  fi
  if [ "$pid" != "$frontend" ]; then
    primary_environment "$pid" || return 1
  fi
  primary_environment "$frontend"
}

primary_environment() {
  local item home='' h_env='' h_session='' pane='' mux='' socket=''
  while IFS= read -r -d '' item; do
    case "$item" in
      FM_HOME=*) home=${item#*=} ;;
      FM_TASK_ID=?*|FM_TASK_INBOX=?*|FM_SUPERVISION_ACTOR=branch) return 1 ;;
      TMUX_PANE=*) mux=${item#*=} ;;
      TMUX=*) socket=${item#*=} ;;
      HERDR_ENV=*) h_env=${item#*=} ;;
      HERDR_SESSION=*) h_session=${item#*=} ;;
      HERDR_PANE_ID=*) pane=${item#*=} ;;
    esac
  done < "/proc/$1/environ" || return 1
  # A detached helper may lack pane coordinates, but a worker or another
  # home's helper must never authorize input through the old front end.
  if [ "$1" != "$frontend" ]; then
    [ -z "$home" ] || [ "$home" -ef "$FM_HOME" ]
    return
  fi
  [ -n "$home" ] || home=$(fm_backend_process_cwd "$1") || return 1
  [ "$home" -ef "$FM_HOME" ] || return 1
  if [[ "$mux" =~ ^%[0-9]+$ && "$socket" == /*,* ]]; then
    export TMUX="$socket" TMUX_PANE="$mux"
    backend=tmux
    target=$mux
  elif [ "$h_env" = 1 ] && [[ "$pane" =~ ^w[0-9A-Za-z]+:p[0-9A-Za-z]+$ ]]; then
    server=${h_session:-default}
    fm_backend_endpoint_atom_valid "$server" || return 1
    backend=herdr
    target="$server:$pane"
    export FM_BACKEND_HERDR_NO_AUTOSTART=1
  else
    return 1
  fi
  fm_backend_source "$backend"
}

pane_owns_session() {
  local pane_pid pgid agent pane current=''
  case "$backend" in
    tmux)
      pane_pid=$(tmux display-message -p -t "$target" '#{pane_pid}') || return 1
      [[ "$pane_pid" =~ ^[1-9][0-9]*$ ]] && [ "$pane_pid" -gt 1 ] && fm_pid_descends_from "$frontend" "$pane_pid" || return 1
      pgid=$(ps -o pgid= -p "$frontend" | tr -d ' ') || return 1
      [ "$pgid" -gt 1 ] && [ "$pgid" = "$(fm_tmux_agent_process "$target")" ] || return 1 ;;
    herdr)
      fm_backend_herdr_target_observable "$target" || return 1
      pane=$FM_BACKEND_HERDR_PANE
      fm_backend_herdr_pane_owns_session "$server" "$pane" "$frontend" || return 1
      agent=$(fm_backend_herdr_cli "$server" agent get "$pane") || return 1
      # A blocked agent needs attention but may be displaying a dialog.
      jq -e --arg h "$harness" --arg id "$session_id" --arg pane "$pane" '
        .result.agent | .agent == $h and (.agent_session.agent // $h) == $h and (.pane_id // $pane) == $pane
        and (.agent_status == "idle" or .agent_status == "done")
        and ($id == "" or .agent_session.value == null or
             (.agent_session.kind == "id" and .agent_session.value == $id))
      ' <<<"$agent" >/dev/null || return 1 ;;
  esac
  if [ -e "$STATE/.lock-session" ] || [ -L "$STATE/.lock-session" ]; then
    current=$(fm_session_lock_recorded_session_id "$STATE") || return 1
  fi
  if [ "$frontend" != "$pid" ]; then
    [ "$(fm_session_lock_frontend "$STATE" "$pid" "$current")" = "$frontend" ] || return 1
  fi
  [ ! -e "$STATE/.lock.acquire" ] && [ ! -L "$STATE/.lock" ] \
    && [ "$(cat "$STATE/.lock")" = "$pid" ] \
    && [ "$(fm_pid_identity "$pid")" = "$identity" ] \
    && [ "$current" = "$session_id" ]
}

try_contact() {
  local pid frontend identity session_id harness backend target server='' busy verdict message
  local body='check: continuity gap. Verify ownership of the fleet lock before acting. Follow the primary supervision protocol, handle pending wakes and acknowledge only handled work. Leave watcher ownership with the existing hook or adapter.'
  # shellcheck source=bin/fm-backend.sh
  . "$bin/fm-backend.sh"
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$bin/fm-session-lock-lib.sh"
  # shellcheck source=bin/fm-operational-input.sh
  . "$bin/fm-operational-input.sh"
  if ! pin_primary || ! pane_owns_session; then
    checkpoint "ERROR unverified primary session ($reason)"
    return
  fi
  if [ "$backend" = tmux ]; then
    busy=$(fm_pane_busy_state "$target" "$harness")
  else
    busy=$(fm_backend_herdr_busy_state "$target")
    if [ "$busy" = idle ]; then busy=$(fm_backend_herdr_rendered_busy_state "$target" "$harness"); fi
  fi
  if [ "$busy" != idle ] || [ "$(fm_backend_composer_state "$backend" "$target")" != empty ]; then
    checkpoint "ERROR busy or unverified composer ($reason)"
    return
  fi
  if fm_operational_harness_needs_record "$harness"; then
    if [ -L "$STATE/$FM_OPERATIONAL_RECORD_DIRNAME" ] \
      || ! fm_operational_record_write "$STATE" watcher "$body" message continuity; then
      checkpoint 'ERROR cannot publish continuity receipt'
      return
    fi
  else
    fm_operational_input_encode watcher "$body" message || return 1
  fi
  # The Stop hook, queue, posture and session may all change during a probe.
  if [ "$(fm_backend_composer_state "$backend" "$target")" != empty ] || ! pane_owns_session; then
    checkpoint "ERROR primary changed during probe ($reason)"
    return
  fi
  if ! overdue || [ "$reason" = waiting ] || handoff_active || posture_suppressed; then return 0; fi
  now=$(date +%s) || return 1
  if [ "$sent" = 0 ]; then first=$now; fi
  sent=$now
  checkpoint "sending $reason"
  verdict=$(fm_backend_send_text_submit "$backend" "$target" "$message" 1 0.2 0.2) || verdict=unknown
  if [ "$verdict" = empty ]; then
    checkpoint "nudged $reason"
  else
    checkpoint "ERROR unconfirmed delivery ($reason)"
  fi
}

check_continuity() {
  STATE="$FM_HOME/state"
  [ -d "$STATE" ] && [ ! -e "$FM_HOME/.fm-secondmate-home" ] || return 0
  unset FM_STATE_OVERRIDE FM_PROC_ROOT_OVERRIDE FM_COMPOSER_DIALOG_SINK HERDR_SOCKET_PATH
  FM_WAKE_QUEUE="$STATE/.wake-queue"
  # shellcheck source=bin/fm-supervision-lib.sh
  . "$bin/fm-supervision-lib.sh"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$bin/fm-wake-lib.sh"
  local log="$STATE/.continuity.log" now reason='' previous='' missing=0 first=0 sent=0 line
  now=$(date +%s) || return 1
  [ ! -L "$log" ] && { [ ! -e "$log" ] || [ -f "$log" ]; } || return 1
  if [ ! -e "$log" ] && ! overdue; then return 0; fi
  exec 9>>"$log" || return 1
  flock -n 9 || return 0
  if [ -s "$log" ]; then
    line=$(tail -n 1 "$log") || return 1
    [[ "$line" =~ ^[0-9]+\ [0-9]+\ [0-9]+\ .+ ]] || return 1
    previous=${line#* }
    read -r missing first sent _ <<<"$previous"
  fi
  if ! overdue; then
    missing=0 first=0 sent=0
    checkpoint recovered
    return
  fi
  if [ "$reason" = waiting ]; then checkpoint waiting; return; fi
  # shellcheck source=bin/fm-afk-contract.sh
  . "$bin/fm-afk-contract.sh" || return 1
  if posture_suppressed; then return 0; fi
  if [ "$first" = 0 ]; then first=$now; fi
  if handoff_active; then
    checkpoint "deferred to active handoff ($reason)"
  elif [ "$sent" = 0 ] || [ "$((now - sent))" -ge 900 ]; then
    trap 'checkpoint "ERROR continuity probe interrupted ($reason)"; exit 124' TERM
    try_contact 2>/dev/null
  fi
}
