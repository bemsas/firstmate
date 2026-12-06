#!/usr/bin/env bash
# fm-procevent-macro.sh - process-event adapter for captain answers from Macro comments.
#
# Usage:
#   fm-procevent-macro.sh arm [--interval <secs>]
#   fm-procevent-macro.sh poll [--interval <secs>] [--once]
#   fm-procevent-macro.sh classify <result-file>
#   fm-procevent-macro.sh answers <result-file>
#   fm-procevent-macro.sh autohandle <source-id> <sequence> <result-file>
#   fm-procevent-macro.sh handle <source-id> <sequence> <result-file>
#   fm-procevent-macro.sh self-announcing
#   fm-procevent-macro.sh silent <result-file>
#   fm-procevent-macro.sh terminal <result-file>
#   fm-procevent-macro.sh relisten
#   fm-procevent-macro.sh source-id
#   fm-procevent-macro.sh retire
#   fm-procevent-macro.sh --help
#
# arm        Validate the Macro endpoint and MACRO_API_KEY in $FM_HOME/.env,
#            then register the `macro` source with `bin/fm-procevent.sh register`.
#            This source intentionally does not register a `fm-captain-hold.sh bind`
#            entry: `bin/fm-procevent.sh`'s generic `feed_keyed_answers` hardcodes
#            `--source "the captured result ..."` and cannot enforce the multi-answer
#            ambiguity hold or selective terminal-refusal handling, so `autohandle`
#            calls `bin/fm-captain-hold.sh answers --source macro` directly.
# poll       The blocking child the generic runner executes; never run this
#            directly in a conversational turn. It listens on Macro's SSE event
#            stream (GET /webhook/events/stream?scope=user&filters=...) for
#            `message.posted` events on mirrored held tasks, and performs a
#            periodic re-read (GET /messages/document/{id}) every --interval
#            seconds (default 300, or FM_MACRO_POLL_INTERVAL) because the event
#            stream has no replay. With --once, runs at most one stream window
#            plus re-read and emits an empty batch if nothing arrived; --once is
#            a test and manual-check mode, not a second production path.
#
#            Eligibility and safety rules:
#            - Only non-bot users listed in the local, gitignored
#              `$CONFIG/macro-commenters` allowlist may answer (one Macro user ID
#              per line; blank lines and `#` comments ignored). An absent or empty
#              allowlist admits nobody.
#            - Comments must have an epoch-second `created_at` strictly later
#              than the hold's opened second (`fm-captain-hold.sh open <id> --identity`).
#            - Comments carrying Firstmate's own mirror marker
#              (`Mirrored one way from Firstmate`) are never ingested. Firstmate
#              never posts Macro comments or messages with `MACRO_API_KEY`.
#            - Rejected comments are recorded in seen-comments.json so they log
#              at most once, without their comment text.
#            - Only comments starting with `answer:` (case-insensitive, prefix
#              stripped) qualify as answers; other captain comments on a held
#              task are emitted so `autohandle` surfaces a non-closing wake.
# autohandle / handle
#            Sort unseen comments by `created_at`. For each task:
#            - If a single `answer:` comment exists (and is not `reconcile`),
#              pipe `<task-id>\t<answer>\t` (empty label; never `release`, since
#              releasing held work stays attended-only) into
#              `bin/fm-captain-hold.sh answers --source macro`, warning if the
#              answer exceeds 512 chars.
#            - If multiple `answer:` comments exist for one task, if any comment
#              lacks the `answer:` prefix, or if `reconcile` / `refused:` occurs,
#              do not auto-close: mark those comments seen and exit 1 so
#              `bin/fm-procevent.sh` publishes a single wake with task and
#              comment ids (no comment text in logs).
# answers    Print `<task-id>\t<answer>\t` lines for valid `answer:` comments
#            (excluding `reconcile`) from <result-file>.
# classify   Print `comments`, `empty`, or `unknown` for <result-file>.
# self-announcing
#            Exit 0 so `bin/fm-procevent.sh` runs `autohandle` first and avoids
#            a duplicate `check` wake when comments are applied cleanly.
# silent     Exit 0 when <result-file> is a valid `fm-macro-comments.v1` capture
#            with zero comments.
# terminal   Exit 1 (continuous listener until retired).
# relisten   Exit 0 so `bin/fm-procevent.sh` restarts `poll` after each round.
# source-id  Print the canonical source id (`macro`).
# retire     Retire the `macro` source through `bin/fm-procevent.sh retire`.
#
# Id mapping: $STATE/macro-mirror/tasks.json (owned by bin/fm-macro-mirror.sh).
# Seen comments: $STATE/macro-mirror/seen-comments.json (schema fm-macro-seen.v1).
#
# API key: read at run time only from MACRO_API_KEY in $FM_HOME/.env (never the
# process environment). Must be a Macro user API key (`mak_`). Lives in an
# unexported variable, reaches curl through fd 3 as the x-macro-user-api-key
# header, and is redacted as [redacted] in every error line.
#
# Endpoint: FM_MACRO_API_BASE, default https://gateway.macro.com/dss. Only
# that exact Macro base (optionally with one trailing slash) or a loopback host
# over http or https is accepted.
# FM_MACRO_API_TIMEOUT bounds each HTTP request in seconds (default 30).
#
# Exit status: 0 on success; 1 on runtime/intake failure; 2 on usage, endpoint,
# or malformed-key error; 3 when MACRO_API_KEY is not configured.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
MIRROR_DIR="$STATE/macro-mirror"
MAP_FILE="$MIRROR_DIR/tasks.json"
SEEN_FILE="$MIRROR_DIR/seen-comments.json"
SEEN_LOCK="$MIRROR_DIR/seen.lock"
ENV_FILE="$FM_HOME/.env"
BASE="${FM_MACRO_API_BASE:-https://gateway.macro.com/dss}"
TIMEOUT="${FM_MACRO_API_TIMEOUT:-30}"
DEFAULT_INTERVAL="${FM_MACRO_POLL_INTERVAL:-300}"
MAP_SCHEMA=fm-macro-mirror.v1
RESULT_SCHEMA=fm-macro-comments.v1
SEEN_SCHEMA=fm-macro-seen.v1
SOURCE_ID=macro
COMMENTERS_FILE="$CONFIG/macro-commenters"
FIRSTMATE_MARKER='Mirrored one way from Firstmate'

# shellcheck source=bin/fm-env-lib.sh
. "$SCRIPT_DIR/fm-env-lib.sh"

export -n KEY
KEY=''
WORK=''
SEEN_LOCKED=0
CURL_PID=''

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

redact() {
  local text=$1
  [ -z "$KEY" ] || text=${text//"$KEY"/[redacted]}
  printf '%s' "$text"
}

say() { printf 'fm-procevent-macro: %s\n' "$(redact "$*")" >&2; }

fail() {
  say "$2"
  exit "$1"
}

cleanup() {
  [ -z "$CURL_PID" ] || { kill "$CURL_PID" 2>/dev/null || true; wait "$CURL_PID" 2>/dev/null || true; }
  [ "$SEEN_LOCKED" = 1 ] && rmdir "$SEEN_LOCK" 2>/dev/null || true
  [ -z "$WORK" ] || rm -rf "$WORK"
}
trap cleanup EXIT

positive_int() {
  case "${1-}" in ''|*[!0-9]*|0) return 1 ;; *) return 0 ;; esac
}

validate_endpoint_and_key() {
  if [[ $BASE =~ ^https://gateway\.macro\.com/dss/?$ ]] \
    || [[ $BASE =~ ^https://(127\.0\.0\.1|localhost|\[::1\])(:[0-9]+)?(/[^\?#]*)?$ ]] \
    || [[ $BASE =~ ^http://(127\.0\.0\.1|localhost|\[::1\])(:[0-9]+)?(/[^\?#]*)?$ ]]; then
    :
  else
    fail 2 "FM_MACRO_API_BASE must be https://gateway.macro.com/dss or a loopback host; refusing other endpoints"
  fi
  BASE=${BASE%/}
  KEY=$(fmx_env_get MACRO_API_KEY "$ENV_FILE")
  [ -n "$KEY" ] || { say "Macro key not configured: set MACRO_API_KEY in $ENV_FILE; nothing was sent"; exit 3; }
  case $KEY in
    mbot_*) fail 2 "MACRO_API_KEY holds a bot token; use a Macro user API key (mak_)" ;;
    mak_*) ;;
    *) fail 2 "MACRO_API_KEY is not a Macro user API key (mak_)" ;;
  esac
  [[ $KEY =~ ^[A-Za-z0-9_-]+$ ]] || fail 2 "MACRO_API_KEY has characters a Macro key never has"
  command -v curl >/dev/null 2>&1 || fail 2 "curl is required"
  command -v jq >/dev/null 2>&1 || fail 2 "jq is required"
}

load_seen_json() {
  if [ -e "$SEEN_FILE" ]; then
    jq -e --arg schema "$SEEN_SCHEMA" '.schema == $schema and (.seen | type) == "object"' \
      "$SEEN_FILE" >/dev/null 2>&1 \
      || fail 1 "unreadable seen-comments record: $SEEN_FILE"
    cat "$SEEN_FILE"
  else
    jq -n --arg schema "$SEEN_SCHEMA" '{schema:$schema, seen:{}}'
  fi
}

acquire_seen_lock() {
  local i=0
  mkdir -p "$MIRROR_DIR" || return 1
  while ! mkdir "$SEEN_LOCK" 2>/dev/null; do
    i=$((i + 1))
    [ "$i" -lt 100 ] || return 1
    sleep 0.05
  done
  SEEN_LOCKED=1
}

release_seen_lock() {
  if [ "$SEEN_LOCKED" = 1 ]; then
    rmdir "$SEEN_LOCK" 2>/dev/null || true
    SEEN_LOCKED=0
  fi
}

record_seen_ids() {  # <json array of comment ids>
  local ids_json=$1 current tmp
  [ "$(jq 'length' <<<"$ids_json")" -gt 0 ] || return 0
  acquire_seen_lock || return 1
  current=$(load_seen_json) || { release_seen_lock; return 1; }
  tmp="$MIRROR_DIR/seen-comments.json.tmp.$$"
  if jq --argjson ids "$ids_json" \
    'reduce $ids[] as $id (.; .seen[$id] = true)' <<<"$current" > "$tmp" \
    && mv "$tmp" "$SEEN_FILE"; then
    release_seen_lock
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  release_seen_lock
  return 1
}

# Print JSON object mapping macro_id -> {task_id, opened_at} for mirrored
# tasks whose captain hold is currently open.
held_mirrored_map() {
  local pairs pair task_id macro_id hold_ident opened_at entries='[]'
  if [ ! -e "$MAP_FILE" ]; then
    printf '{}\n'
    return 0
  fi
  jq -e --arg schema "$MAP_SCHEMA" '.schema == $schema and (.tasks | type) == "object"' \
    "$MAP_FILE" >/dev/null 2>&1 || { printf '{}\n'; return 0; }
  pairs=$(jq -r '.tasks | to_entries[] | select((.value.macro_id // "") != "" and ((.value.pushed.status // "") != "completed")) | "\(.key)\t\(.value.macro_id)"' "$MAP_FILE")
  while IFS= read -r pair; do
    [ -n "$pair" ] || continue
    task_id=${pair%%$'\t'*}
    macro_id=${pair#*$'\t'}
    [[ $macro_id =~ ^[A-Za-z0-9-]+$ ]] || continue
    if hold_ident=$(bash "$SCRIPT_DIR/fm-captain-hold.sh" open "$task_id" --identity 2>/dev/null); then
      opened_at=${hold_ident%%#*}
      [ -n "$opened_at" ] || continue
      entries=$(jq -c --arg mid "$macro_id" --arg tid "$task_id" --arg at "$opened_at" \
        '. + [{key:$mid, value:{task_id:$tid, opened_at:$at}}]' <<<"$entries")
    fi
  done <<< "$pairs"
  jq -c 'from_entries' <<<"$entries"
}

load_commenters() {
  local line commenters='[]'
  [ -r "$COMMENTERS_FILE" ] || { printf '[]\n'; return 0; }
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(sed 's/^[[:space:]]*//; s/[[:space:]]*$//' <<<"$line")
    [ -n "$line" ] || continue
    [[ $line == \#* ]] && continue
    commenters=$(jq -cn --argjson current "$commenters" --arg id "$line" \
      '$current + [$id] | unique')
  done < "$COMMENTERS_FILE"
  printf '%s\n' "$commenters"
}

macro_get() {  # <path> -> sets HTTP, leaves body in $WORK/resp
  local path=$1
  : > "$WORK/resp"
  HTTP=$(curl --globoff -sS --max-time "$TIMEOUT" -o "$WORK/resp" -w '%{http_code}' \
    -X GET "$BASE$path" -H @/dev/fd/3 \
    3< <(printf 'x-macro-user-api-key: %s\n' "$KEY") 2>"$WORK/curl.err") || HTTP=000
  case $HTTP in 2??) return 0 ;; esac
  return 1
}

# Re-read comments for every mirrored held task. Prints fm-macro-comments.v1 JSON
# and returns 0 when at least one unseen eligible comment is found; returns 1 otherwise.
reread_comments() {  # <held_map_json> <seen_json> <allowed_commenters_json>
  local held_map=$1 seen_json=$2 allowed_commenters=$3
  local collected='[]' mid tid opened_at cursor query_str page=0 items_count
  local item_ids item_id thread_json msgs_json rejected rejected_row rejected_id rejected_sender rejected_why
  local rejected_ids='[]'

  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    mid=$(jq -r '.key' <<<"$entry")
    tid=$(jq -r '.value.task_id' <<<"$entry")
    opened_at=$(jq -r '.value.opened_at' <<<"$entry")
    cursor='null'
    page=0
    while [ "$page" -lt 20 ]; do
      page=$((page + 1))
      if [ "$cursor" = "null" ]; then
        query_str='selection=%7B%22limit%22%3A100%7D'
      else
        query_str="selection=$(jq -rn --argjson c "$cursor" '{limit:100, cursor:$c} | @uri')"
      fi
      macro_get "/messages/document/$mid?$query_str" || {
        say "re-read failed for $mid ($tid): HTTP $HTTP"
        break
      }
      jq -e '(.items | type) == "array"' "$WORK/resp" >/dev/null 2>&1 || break
      items_count=$(jq '.items | length' "$WORK/resp")
      [ "$items_count" -gt 0 ] || break
      cursor=$(jq -c '.next_cursor // null' "$WORK/resp")

      # Expand threads that have more replies than the inline preview.
      item_ids=$(jq -r '.items[] | select((.thread.reply_count // 0) > ((.thread.preview // []) | length)) | .id' "$WORK/resp")
      msgs_json=$(jq -c '[.items[] | ., ((.thread.preview // [])[])]' "$WORK/resp")

      if [ -n "$item_ids" ]; then
        while IFS= read -r item_id; do
          [ -n "$item_id" ] || continue
          [[ $item_id =~ ^[A-Za-z0-9-]+$ ]] || continue
          if macro_get "/messages/document/$mid/threads/$item_id"; then
            thread_json=$(jq -c '[.root, ((.replies // [])[])]' "$WORK/resp" 2>/dev/null || printf '[]')
            msgs_json=$(jq -c --argjson extra "$thread_json" '. + $extra' <<<"$msgs_json")
          fi
        done <<< "$item_ids"
      fi

      rejected=$(jq -c --argjson allowed "$allowed_commenters" --argjson seen "$seen_json" \
        --arg opened "$opened_at" --arg marker "$FIRSTMATE_MARKER" '
        def epoch:
          if . == null or . == "" then null
          else (sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | try fromdateiso8601 catch null) end;
        ($opened | epoch) as $hold_epoch
        | [ .[]
          | select(. != null and (.id // "") != "" and (.deleted_at // null) == null)
          | select(($seen.seen[.id] // false) | not)
          | (.sender_id // "") as $author
          | ((.created_at // "") | epoch) as $msg_epoch
          | ((.content // "") | contains($marker)) as $has_marker
          | (if .bot_profile != null or $author == "" or (($allowed | index($author)) == null) then "non-allowlisted author"
             elif $has_marker then "firstmate marker"
             elif $hold_epoch == null or $msg_epoch == null or $msg_epoch <= $hold_epoch then "pre-hold timestamp"
             else null end) as $why
          | select($why != null)
          | {id: .id, sender_id: $author, why: $why}
        ][]
      ' <<<"$msgs_json")
      while IFS= read -r rejected_row; do
        [ -n "$rejected_row" ] || continue
        rejected_id=$(jq -r '.id' <<<"$rejected_row")
        rejected_sender=$(jq -r '.sender_id' <<<"$rejected_row")
        rejected_why=$(jq -r '.why' <<<"$rejected_row")
        say "ignored Macro comment $rejected_id on $mid ($rejected_why, author=$rejected_sender)"
        rejected_ids=$(jq -c --arg id "$rejected_id" '. + [$id] | unique' <<<"$rejected_ids")
      done <<<"$rejected"

      collected=$(jq -c \
        --arg mid "$mid" \
        --arg tid "$tid" \
        --arg opened "$opened_at" \
        --arg marker "$FIRSTMATE_MARKER" \
        --argjson seen "$seen_json" \
        --argjson allowed "$allowed_commenters" \
        --argjson msgs "$msgs_json" \
        '
        def clean: gsub("[\r\n\t]+"; " ") | gsub("^ +| +$"; "");
        def epoch:
          if . == null or . == "" then null
          else (sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | try fromdateiso8601 catch null) end;
        ($opened | epoch) as $hold_epoch
        | . + [
          $msgs[]
          | select(. != null and (.id // "") != "" and (.deleted_at // null) == null)
          | (.sender_id // "") as $author
          | select(.bot_profile == null and $author != "" and (($allowed | index($author)) != null))
          | select(($seen.seen[.id] // false) | not)
          | select(((.content // "") | contains($marker)) | not)
          | ((.created_at // "") | epoch) as $msg_epoch
          | select($hold_epoch != null and $msg_epoch != null and $msg_epoch > $hold_epoch)
          | .content as $raw
          | (($raw // "") | clean) as $txt
          | select($txt != "")
          | {id: .id, macro_id: $mid, task_id: $tid, content: $txt, created_at: (.created_at // "")}
        ] | unique_by(.id) | sort_by(.created_at, .id)
        ' <<<"$collected")

      [ "$cursor" != "null" ] || break
    done
  done < <(jq -c 'to_entries[]' <<<"$held_map")

  if [ "$(jq 'length' <<<"$rejected_ids")" -gt 0 ]; then
    record_seen_ids "$rejected_ids" || say "warning: failed to record rejected comment ids"
  fi

  if [ "$(jq 'length' <<<"$collected")" -gt 0 ]; then
    jq -cn --arg schema "$RESULT_SCHEMA" --argjson comments "$collected" \
      '{schema:$schema, comments:$comments}'
    return 0
  fi
  return 1
}

# Listen on Macro's SSE stream for up to <interval> seconds. Prints
# fm-macro-comments.v1 JSON and returns 0 on the first unseen eligible comment
# on a mirrored held task; returns 1 when the stream closes without one.
stream_comments() {  # <interval> <held_map_json> <seen_json> <allowed_commenters_json>
  local interval=$1 held_map=$2 seen_json=$3 allowed_commenters=$4
  local fifo="$WORK/sse.fifo" line payload parsed matched='' rejected rejected_id rejected_sender rejected_why
  local rejected_ids='[]'

  rm -f "$fifo"
  mkfifo "$fifo" || return 1

  curl --globoff -sS -N --max-time "$interval" \
    -H @/dev/fd/3 \
    -H 'Accept: text/event-stream' \
    "$BASE/webhook/events/stream?scope=user&filters=%5B%7B%22events%22%3A%5B%22message.posted%22%5D%7D%5D" \
    3< <(printf 'x-macro-user-api-key: %s\n' "$KEY") \
    >"$fifo" 2>"$WORK/curl.err" &
  CURL_PID=$!

  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case "$line" in
      data:*) payload=${line#data:} ;;
      *) continue ;;
    esac
    payload=${payload# }
    [ -n "$payload" ] && [ "$payload" != "[DONE]" ] || continue

    rejected=$(jq -c \
      --argjson held "$held_map" \
      --argjson seen "$seen_json" \
      --argjson allowed "$allowed_commenters" \
      --arg marker "$FIRSTMATE_MARKER" \
      '
      def epoch:
        if . == null or . == "" then null
        else (sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | try fromdateiso8601 catch null) end;
      select(.event_type == "message.posted" and .metadata.parent.type == "document")
      | .metadata as $m
      | ($m.parent.id // "") as $mid
      | ($held[$mid] // null) as $hold
      | select($hold != null)
      | ($m.message_id // "") as $id
      | select($id != "" and (($seen.seen[$id] // false) | not))
      | ($m.sender.id // "") as $author
      | ($hold.opened_at | epoch) as $hold_epoch
      | (($m.created_at // "") | epoch) as $msg_epoch
      | (($m.content // "") | contains($marker)) as $has_marker
      | (if $m.sender.type != "user" or $author == "" or (($allowed | index($author)) == null) then "non-allowlisted author"
         elif $has_marker then "firstmate marker"
         elif $hold_epoch == null or $msg_epoch == null or $msg_epoch <= $hold_epoch then "pre-hold timestamp"
         else null end) as $why
      | select($why != null)
      | {id: $id, macro_id: $mid, sender_id: $author, why: $why}
      ' <<<"$payload" 2>/dev/null || true)
    if [ -n "$rejected" ]; then
      rejected_id=$(jq -r '.id' <<<"$rejected")
      rejected_sender=$(jq -r '.sender_id' <<<"$rejected")
      rejected_why=$(jq -r '.why' <<<"$rejected")
      say "ignored Macro comment $rejected_id on $(jq -r '.macro_id' <<<"$rejected") ($rejected_why, author=$rejected_sender)"
      rejected_ids=$(jq -c --arg id "$rejected_id" '. + [$id] | unique' <<<"$rejected_ids")
    fi

    parsed=$(jq -c \
      --argjson held "$held_map" \
      --argjson seen "$seen_json" \
      --argjson allowed "$allowed_commenters" \
      --arg marker "$FIRSTMATE_MARKER" \
      '
      def clean: gsub("[\r\n\t]+"; " ") | gsub("^ +| +$"; "");
      def epoch:
        if . == null or . == "" then null
        else (sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | try fromdateiso8601 catch null) end;
      select(.event_type == "message.posted" and .metadata.parent.type == "document")
      | .metadata as $m
      | ($m.parent.id // "") as $mid
      | ($held[$mid] // null) as $hold
      | select($hold != null)
      | ($hold.task_id // "") as $tid
      | select($tid != "")
      | ($m.sender.id // "") as $author
      | select($m.sender.type == "user" and $author != "" and (($allowed | index($author)) != null))
      | ($m.message_id // "") as $id
      | select($id != "" and (($seen.seen[$id] // false) | not))
      | select((($m.content // "") | contains($marker)) | not)
      | ($hold.opened_at | epoch) as $hold_epoch
      | (($m.created_at // "") | epoch) as $msg_epoch
      | select($hold_epoch != null and $msg_epoch != null and $msg_epoch > $hold_epoch)
      | (($m.content // "") | clean) as $txt
      | select($txt != "")
      | {id: $id, macro_id: $mid, task_id: $tid, content: $txt, created_at: ($m.created_at // "")}
      ' <<<"$payload" 2>/dev/null || true)

    if [ -n "$parsed" ]; then
      matched=$parsed
      kill "$CURL_PID" 2>/dev/null || true
      break
    fi
  done < "$fifo"

  wait "$CURL_PID" 2>/dev/null || true
  CURL_PID=''
  rm -f "$fifo"
  if [ "$(jq 'length' <<<"$rejected_ids")" -gt 0 ]; then
    record_seen_ids "$rejected_ids" || say "warning: failed to record rejected comment ids"
  fi
  if [ -n "$matched" ]; then
    jq -cn --arg schema "$RESULT_SCHEMA" --argjson comment "$matched" \
      '{schema:$schema, comments:[$comment]}'
    return 0
  fi
  return 1
}

cmd_arm() {
  local interval=$DEFAULT_INTERVAL
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --interval)
        [ "$#" -ge 2 ] || fail 2 "--interval needs seconds"
        interval=$2
        shift
        ;;
      *) fail 2 "unknown argument for arm: $1" ;;
    esac
    shift
  done
  positive_int "$interval" || fail 2 "--interval must be a positive integer: $interval"
  validate_endpoint_and_key
  "$SCRIPT_DIR/fm-procevent.sh" register macro "$SOURCE_ID" -- \
    "$SCRIPT_DIR/fm-procevent-macro.sh" poll --interval "$interval"
}

cmd_poll() {
  local interval=$DEFAULT_INTERVAL once=0 held_map seen_json allowed_commenters out
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --interval)
        [ "$#" -ge 2 ] || fail 2 "--interval needs seconds"
        interval=$2
        shift
        ;;
      --once) once=1 ;;
      *) fail 2 "unknown argument for poll: $1" ;;
    esac
    shift
  done
  positive_int "$interval" || fail 2 "--interval must be a positive integer: $interval"
  validate_endpoint_and_key
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-procevent-macro.XXXXXX") || fail 1 "cannot create work directory"
  allowed_commenters=$(load_commenters)

  held_map=$(held_mirrored_map)
  seen_json=$(load_seen_json)
  if [ "$held_map" != "{}" ] && out=$(reread_comments "$held_map" "$seen_json" "$allowed_commenters"); then
    printf '%s\n' "$out"
    return 0
  fi

  while true; do
    held_map=$(held_mirrored_map)
    seen_json=$(load_seen_json)
    if [ "$held_map" != "{}" ] && out=$(stream_comments "$interval" "$held_map" "$seen_json" "$allowed_commenters"); then
      printf '%s\n' "$out"
      return 0
    fi

    held_map=$(held_mirrored_map)
    seen_json=$(load_seen_json)
    if [ "$held_map" != "{}" ] && out=$(reread_comments "$held_map" "$seen_json" "$allowed_commenters"); then
      printf '%s\n' "$out"
      return 0
    fi

    if [ "$once" -eq 1 ]; then
      jq -cn --arg schema "$RESULT_SCHEMA" '{schema:$schema, comments:[]}'
      return 0
    fi

    sleep "$interval"
  done
}

valid_result_file() {
  local file=$1
  [ -f "$file" ] && [ -r "$file" ] || return 1
  jq -e --arg schema "$RESULT_SCHEMA" \
    '.schema == $schema and (.comments | type) == "array"' \
    "$file" >/dev/null 2>&1
}

cmd_classify() {
  local file=${1-}
  [ -n "$file" ] || fail 2 "classify requires <result-file>"
  if ! valid_result_file "$file"; then
    printf 'unknown\n'
    return 0
  fi
  if [ "$(jq '.comments | length' "$file")" -gt 0 ]; then
    printf 'comments\n'
  else
    printf 'empty\n'
  fi
}

cmd_silent() {
  local file=${1-}
  [ -n "$file" ] || return 1
  valid_result_file "$file" || return 1
  [ "$(jq '.comments | length' "$file")" -eq 0 ]
}

cmd_answers() {
  local file=${1-}
  [ -n "$file" ] || fail 2 "answers requires <result-file>"
  valid_result_file "$file" || fail 1 "unreadable result file: $file"
  jq -r '
    def clean: gsub("[\r\n\t]+"; " ") | gsub("^ +| +$"; "");
    .comments[]
    | select((.task_id // "") != "")
    | ((.content // "") | clean) as $txt
    | select($txt | test("^[Aa][Nn][Ss][Ww][Ee][Rr]:"))
    | ($txt | sub("^[Aa][Nn][Ss][Ww][Ee][Rr]:[[:space:]]*"; "") | clean) as $ans
    | select($ans != "" and $ans != "reconcile")
    | "\(.task_id)\t\($ans)\t"
  ' "$file"
}

cmd_handle() {
  local id=${1-} seq=${2-} file=${3-}
  local seen_json unseen_json sorted_json lines answers_out answers_rc=0
  local result_line outcome_task outcome_kind outcome_reason index accepted_json='[]' failed=0
  local task_id count_for_task cid ctxt created_at hold_ident hold_rc opened_at created_epoch opened_epoch single_answers='[]' non_answer_ids='[]'
  local -a comment_ids=() comment_tasks=() consumed=()
  [ -n "$id" ] && [ -n "$seq" ] && [ -n "$file" ] || fail 2 "handle requires <source-id> <sequence> <result-file>"
  command -v jq >/dev/null 2>&1 || fail 2 "jq is required"
  valid_result_file "$file" || fail 1 "unreadable result file: $file"

  seen_json=$(load_seen_json) || return 1
  unseen_json=$(jq -c --argjson seen "$seen_json" --arg marker "$FIRSTMATE_MARKER" '
    def clean: gsub("[\r\n\t]+"; " ") | gsub("^ +| +$"; "");
    [
      .comments[]
      | select((.id // "") != "" and (.task_id // "") != "")
      | select(($seen.seen[.id] // false) | not)
      | select(((.content // "") | contains($marker)) | not)
      | ((.content // "") | clean) as $txt
      | select($txt != "")
      | {id: .id, task_id: .task_id, content: $txt, created_at: (.created_at // "")}
    ] | sort_by(.created_at, .id)
  ' "$file")

  if [ "$(jq 'length' <<<"$unseen_json")" -gt 0 ]; then
    # Classify unseen comments per task:
    # - non-`answer:` comments -> non-closing wake (mark seen, surface once)
    # - `answer: reconcile` -> terminal wake (mark seen, surface once)
    # - >1 `answer:` comment on the same task -> ambiguous wake (mark seen, surface once)
    # - exactly 1 `answer:` comment on a task -> auto-apply via fm-captain-hold.sh answers
    sorted_json=$(jq -c '
      def clean: gsub("^ +| +$"; "");
      map(
        if (.content | test("^[Aa][Nn][Ss][Ww][Ee][Rr]:")) then
          (.content | sub("^[Aa][Nn][Ss][Ww][Ee][Rr]:[[:space:]]*"; "") | clean) as $ans
          | if $ans == "" then . + {kind: "non_answer", answer: ""}
            elif $ans == "reconcile" then . + {kind: "reconcile", answer: $ans}
            else . + {kind: "answer", answer: $ans} end
        else
          . + {kind: "non_answer", answer: ""}
        end
      )
    ' <<<"$unseen_json")

    while IFS= read -r task_id; do
      [ -n "$task_id" ] || continue
      count_for_task=$(jq --arg tid "$task_id" '[.[] | select(.task_id == $tid and .kind == "answer")] | length' <<<"$sorted_json")
      if [ "$count_for_task" -gt 1 ]; then
        while IFS= read -r cid; do
          [ -n "$cid" ] || continue
          say "multiple answer comments for task $task_id: comment $cid requires manual review"
          non_answer_ids=$(jq -c --arg id "$cid" '. + [$id] | unique' <<<"$non_answer_ids")
        done < <(jq -r --arg tid "$task_id" '.[] | select(.task_id == $tid and .kind == "answer") | .id' <<<"$sorted_json")
        failed=1
      elif [ "$count_for_task" -eq 1 ]; then
        cid=$(jq -r --arg tid "$task_id" '.[] | select(.task_id == $tid and .kind == "answer") | .id' <<<"$sorted_json")
        ctxt=$(jq -r --arg tid "$task_id" '.[] | select(.task_id == $tid and .kind == "answer") | .answer' <<<"$sorted_json")
        created_at=$(jq -r --arg id "$cid" '.[] | select(.id == $id) | .created_at' <<<"$unseen_json")
        hold_rc=0
        hold_ident=$("$SCRIPT_DIR/fm-captain-hold.sh" open "$task_id" --identity 2>/dev/null) || hold_rc=$?
        if [ "$hold_rc" -eq 0 ]; then
          opened_at=${hold_ident%%#*}
          created_epoch=$(date -u -d "$created_at" +%s 2>/dev/null) || created_epoch=''
          opened_epoch=$(date -u -d "$opened_at" +%s 2>/dev/null) || opened_epoch=''
          if [ -z "$created_at" ] || [ -z "$created_epoch" ] || [ -z "$opened_epoch" ] || [ "$created_epoch" -le "$opened_epoch" ]; then
            say "stale answer comment $cid for task $task_id rejected"
            accepted_json=$(jq -c --arg comment_id "$cid" '. + [$comment_id] | unique' <<<"$accepted_json")
            continue
          fi
        elif [ "$hold_rc" -ge 2 ]; then
          say "failed to verify current captain hold for task $task_id"
          failed=1
          continue
        fi
        if [ "${#ctxt}" -gt 512 ]; then
          say "warning: answer comment $cid for task $task_id exceeds 512 chars and will be truncated"
        fi
        single_answers=$(jq -c --arg id "$cid" --arg tid "$task_id" --arg ans "$ctxt" \
          '. + [{id: $id, task_id: $tid, answer: $ans}]' <<<"$single_answers")
      fi
    done < <(jq -r '[.[].task_id] | unique[]' <<<"$sorted_json")

    while IFS=$'\t' read -r cid task_id result_line; do
      [ -n "$cid" ] || continue
      say "non-closing captain comment on task $task_id: comment $cid ($result_line)"
      non_answer_ids=$(jq -c --arg id "$cid" '. + [$id] | unique' <<<"$non_answer_ids")
      failed=1
    done < <(jq -r '.[] | select(.kind == "non_answer" or .kind == "reconcile") | "\(.id)\t\(.task_id)\t\(.kind)"' <<<"$sorted_json")

    if [ "$(jq 'length' <<<"$non_answer_ids")" -gt 0 ]; then
      accepted_json=$(jq -c --argjson extra "$non_answer_ids" '. + $extra | unique' <<<"$accepted_json")
    fi

    if [ "$(jq 'length' <<<"$single_answers")" -gt 0 ]; then
      lines=$(jq -r '.[] | "\(.task_id)\t\(.answer)\t"' <<<"$single_answers")
      answers_out=$(printf '%s\n' "$lines" | "$SCRIPT_DIR/fm-captain-hold.sh" answers --source macro 2>&1) || answers_rc=$?
      while IFS=$'\t' read -r result_line outcome_task; do
        [ -n "$result_line" ] || continue
        comment_ids+=("$result_line")
        comment_tasks+=("$outcome_task")
        consumed+=(0)
      done < <(jq -r '.[] | "\(.id)\t\(.task_id)"' <<<"$single_answers")

      while IFS= read -r result_line; do
        outcome_kind=''
        outcome_task=''
        outcome_reason=''
        case "$result_line" in
          closed:*)
            outcome_kind=closed
            outcome_task=${result_line#closed: }
            ;;
          skipped:*)
            outcome_kind=skipped
            outcome_task=${result_line#skipped: }
            outcome_task=${outcome_task%% (*}
            outcome_reason=${result_line#* (}
            outcome_reason=${outcome_reason%)}
            ;;
          refused:*)
            outcome_kind=refused
            outcome_task=${result_line#refused: }
            outcome_task=${outcome_task%% (*}
            ;;
          answers:*) continue ;;
          *) continue ;;
        esac
        index=-1
        for i in "${!comment_tasks[@]}"; do
          if [ "${consumed[i]}" = 0 ] && [ "${comment_tasks[i]}" = "$outcome_task" ]; then
            index=$i
            consumed[i]=1
            break
          fi
        done
        if [ "$index" -lt 0 ]; then
          failed=1
          continue
        fi
        if [ "$outcome_kind" = closed ] \
          || { [ "$outcome_kind" = skipped ] \
            && { [ "$outcome_reason" = 'already closed' ] \
              || [ "$outcome_reason" = 'not held for the captain' ]; }; }; then
          accepted_json=$(jq -c --arg comment_id "${comment_ids[index]}" '. + [$comment_id] | unique' <<<"$accepted_json")
        elif [ "$outcome_kind" = refused ]; then
          accepted_json=$(jq -c --arg comment_id "${comment_ids[index]}" '. + [$comment_id] | unique' <<<"$accepted_json")
          failed=1
        else
          failed=1
        fi
      done <<<"$answers_out"

      for i in "${!consumed[@]}"; do
        [ "${consumed[i]}" = 1 ] || failed=1
      done
      if [ "$answers_rc" -ge 2 ]; then failed=1; fi
    fi

    if [ "$(jq 'length' <<<"$accepted_json")" -gt 0 ] \
      && ! record_seen_ids "$accepted_json"; then
      say "failed to record seen comments"
      return 1
    fi
    if [ "$failed" = 1 ]; then
      say "macro comment batch requires captain/firstmate attention on task(s)"
      return 1
    fi
  fi

  "$SCRIPT_DIR/fm-procevent.sh" handled "$id" "$seq" >/dev/null
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  arm) shift; cmd_arm "$@" ;;
  poll) shift; cmd_poll "$@" ;;
  classify) shift; cmd_classify "$@" ;;
  answers) shift; cmd_answers "$@" ;;
  autohandle|handle) shift; cmd_handle "$@" ;;
  self-announcing) exit 0 ;;
  silent) shift; cmd_silent "$@" ;;
  terminal) exit 1 ;;
  relisten) exit 0 ;;
  source-id) printf '%s\n' "$SOURCE_ID" ;;
  retire) shift; [ "$#" -eq 0 ] || fail 2 "retire takes no arguments"; "$SCRIPT_DIR/fm-procevent.sh" retire "$SOURCE_ID" ;;
  *) usage >&2; exit 2 ;;
esac
