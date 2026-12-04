#!/usr/bin/env bash
# fm-macro-mirror.sh - push this home's Macro export one way into Macro tasks.
#
# Usage: fm-macro-mirror.sh [--dry-run] [--input <file>]
#        fm-macro-mirror.sh --push [--input <file>]
#        fm-macro-mirror.sh --help
#
# Input is the JSON document bin/fm-macro-export.sh prints (schema
# fm-macro-export.v1); the script runs the exporter itself unless --input names
# a saved export (`-` reads stdin). Only items whose project is in the export's
# own `projects` allowlist and this home's config/macro-mirror allowlist are
# both required; blank lines, # comments, and surrounding whitespace in the
# configured list are ignored. Missing or empty config plans nothing.
#
# --dry-run (the default) prints the planned creates and updates and sends
# nothing; it neither reads the API key nor touches the network. --push sends
# them to Macro's HTTP API as the captain's user API key.
#
# Each item maps to one Macro task:
#   name      the item title (the item id when the title is empty)
#   body      a short Markdown body naming the item, project, and state, plus
#             the hold question verbatim and any hold-until date when held
#   status    queued -> not_started, in_flight -> in_progress, a held captain
#             call -> in_review, any other hold -> not_started,
#             done -> completed
# A push creates a task for an item with no mapping (POST
# /documents/create_task, then the Status property when it is not
# not_started) and updates a mapped item whose name, body, or status changed
# since the last push (PATCH /documents/{id} for the name, GET then PUT
# /documents/{id}/markdown at the read revision for the body, and PUT
# /properties/entities/DOCUMENT/{id}/<status property> for the status). An
# item whose last pushed name, body, and status still match is not sent, so a
# repeat run with nothing changed makes no API call. The script never deletes,
# cancels, or moves a Macro task, never reads anything back into Firstmate, and
# leaves a mapped task alone once its item drops out of the export.
#
# Id mapping: $STATE/macro-mirror/tasks.json, where $STATE is
# FM_STATE_OVERRIDE, else $FM_HOME/state. It is
#   {"schema":"fm-macro-mirror.v1",
#    "tasks":{"<item id>":{"macro_id","pushed":{"name","status","markdown"}|null}}}
# A new task's id is recorded as soon as Macro returns it, before its status is
# set, so a failure part way never creates a duplicate on the next run; its
# `pushed` stays null until every call for the item succeeded, which makes the
# next run finish the update. A push holds the $STATE/macro-mirror/push.lock
# directory for its duration and refuses to start while another push holds it.
#
# API key: read at run time only from MACRO_API_KEY in $FM_HOME/.env (never the
# process environment), only by --push. It must be a Macro user API key
# (`mak_`). It lives in an unexported variable, reaches curl through fd 3 as the
# x-macro-user-api-key header, never argv, a log, a file, or a child
# environment, and every error line has it replaced by [redacted]. With no key,
# --push prints "Macro key not configured" and sends nothing.
#
# Endpoint: FM_MACRO_API_BASE, default https://gateway.macro.com/dss. Only
# that exact Macro base (optionally with one trailing slash) or a loopback host
# over http or https is accepted.
# FM_MACRO_API_TIMEOUT bounds each request in seconds (default 30).
#
# Exit status: 0 when every planned item was pushed (or, for --dry-run,
# planned); 1 when the export could not be read or any item failed, with each
# failure on stderr; 2 for a usage error or an unusable input, key, or
# endpoint; 3 when --push finds no Macro key configured.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
MIRROR_DIR="$STATE/macro-mirror"
MAP_FILE="$MIRROR_DIR/tasks.json"
LOCK_DIR="$MIRROR_DIR/push.lock"
ENV_FILE="$FM_HOME/.env"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
ALLOWLIST="$CONFIG/macro-mirror"
BASE="${FM_MACRO_API_BASE:-https://gateway.macro.com/dss}"
TIMEOUT="${FM_MACRO_API_TIMEOUT:-30}"
EXPORT_SCHEMA=fm-macro-export.v1
MAP_SCHEMA=fm-macro-mirror.v1
STATUS_PROPERTY_ID=00000001-0000-0000-0000-000000000002

# shellcheck source=bin/fm-env-lib.sh
. "$SCRIPT_DIR/fm-env-lib.sh"

# Drop any export attribute a caller set on KEY, so the key never reaches a
# child environment.
export -n KEY
KEY=''
WORK=''
LOCKED=0

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

redact() {  # <text>: the text with the key replaced
  local text=$1
  [ -z "$KEY" ] || text=${text//"$KEY"/[redacted]}
  printf '%s' "$text"
}

say() { printf 'fm-macro-mirror: %s\n' "$(redact "$*")" >&2; }

fail() {  # <exit-code> <message>
  say "$2"
  exit "$1"
}

cleanup() {
  [ "$LOCKED" = 1 ] && rmdir "$LOCK_DIR" 2>/dev/null
  [ -z "$WORK" ] || rm -rf "$WORK"
}
trap cleanup EXIT

MODE=dry-run
INPUT=''
while [ "$#" -gt 0 ]; do
  case $1 in
    -h|--help) usage; exit 0 ;;
    --dry-run) MODE=dry-run ;;
    --push) MODE=push ;;
    --input)
      [ "$#" -ge 2 ] || fail 2 "--input needs a file (see --help)"
      INPUT=$2
      shift
      ;;
    *) fail 2 "unknown argument: $1 (see --help)" ;;
  esac
  shift
done

command -v jq >/dev/null 2>&1 || fail 2 "jq is required"

if [ "$MODE" = push ]; then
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
  command -v curl >/dev/null 2>&1 || fail 2 "curl is required for --push"
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-macro-mirror.XXXXXX") || fail 1 "cannot create a work directory"

if [ -z "$INPUT" ]; then
  bash "$SCRIPT_DIR/fm-macro-export.sh" > "$WORK/export.json" 2> "$WORK/export.err" \
    || fail 1 "export failed: $(sed -n '1p' "$WORK/export.err")"
elif [ "$INPUT" = - ]; then
  cat > "$WORK/export.json"
else
  [ -f "$INPUT" ] && [ -r "$INPUT" ] || fail 2 "cannot read $INPUT"
  cat -- "$INPUT" > "$WORK/export.json"
fi
jq -e --arg schema "$EXPORT_SCHEMA" \
  '.schema == $schema and (.projects | type) == "array" and (.items | type) == "array"' \
  "$WORK/export.json" >/dev/null 2>&1 || fail 2 "input is not an $EXPORT_SCHEMA export"

PROJECTS=()
if [ -e "$ALLOWLIST" ]; then
  [ -f "$ALLOWLIST" ] && [ -r "$ALLOWLIST" ] || fail 2 "cannot read $ALLOWLIST"
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [ -n "$line" ] && PROJECTS+=("$line")
  done < "$ALLOWLIST"
fi
projects_json=$(printf '%s\n' "${PROJECTS[@]+"${PROJECTS[@]}"}" | jq -R . | jq -sc 'map(select(. != "")) | unique')

if [ "$MODE" = push ]; then
  mkdir -p "$MIRROR_DIR" || fail 1 "cannot create $MIRROR_DIR"
  mkdir "$LOCK_DIR" 2>/dev/null \
    || fail 1 "another push holds $LOCK_DIR; remove it only if no push is running"
  LOCKED=1
fi

if [ -e "$MAP_FILE" ]; then
  jq -e --arg schema "$MAP_SCHEMA" '.schema == $schema and (.tasks | type) == "object"' \
    "$MAP_FILE" >/dev/null 2>&1 || fail 2 "unreadable id mapping $MAP_FILE"
  cp "$MAP_FILE" "$WORK/map.json"
else
  jq -n --arg schema "$MAP_SCHEMA" '{schema:$schema, tasks:{}}' > "$WORK/map.json"
fi

# One JSON line per allowlisted item: its desired Macro task and the action.
jq -c --argjson configured "$projects_json" --slurpfile map "$WORK/map.json" '
  def status:
    if .state == "queued" then "not_started"
    elif .state == "in_flight" then "in_progress"
    elif .state == "held" then (if .hold.captain == true then "in_review" else "not_started" end)
    elif .state == "done" then "completed"
    else error("item \(.id) has unknown state \(.state)") end;
  def body:
    "Mirrored one way from Firstmate; edits here are not read back.\n\n"
    + "- Item: `\(.id)`\n- Project: `\(.project)`\n- State: \(.state)\n"
    + (if .hold == null then "" else
         "\n## " + (if .hold.captain == true then "Captain decision needed" else "On hold" end) + "\n\n"
         + ((.hold.question // "") | if . == "" then "(no question recorded)" else . end) + "\n"
         + (if .hold.until then "\nHeld until \(.hold.until).\n" else "" end)
       end);
  ($map[0].tasks) as $m
  | .projects as $allow
  | .items[]
  | select(.project as $p | $p != null and ($allow | index($p)) != null and ($configured | index($p)) != null)
  | {id, desired:{name:((.title // "") | if . == "" then null else . end), status:status, markdown:body}}
  | .desired.name //= .id
  | .macro_id = ($m[.id].macro_id // null)
  | .pushed = ($m[.id].pushed // null)
  | .action = (if .macro_id == null then "create" elif .pushed == .desired then "unchanged" else "update" end)
' "$WORK/export.json" > "$WORK/plan.jsonl" 2> "$WORK/plan.err" \
  || fail 1 "could not plan the push: $(sed -n '1p' "$WORK/plan.err")"

skipped=$(jq --argjson configured "$projects_json" '.projects as $a | [.items[] | select(.project as $p | $p == null or ($a | index($p)) == null or ($configured | index($p)) == null)] | length' "$WORK/export.json")
creates=$(jq -s '[.[] | select(.action == "create")] | length' "$WORK/plan.jsonl")
updates=$(jq -s '[.[] | select(.action == "update")] | length' "$WORK/plan.jsonl")
unchanged=$(jq -s '[.[] | select(.action == "unchanged")] | length' "$WORK/plan.jsonl")

if [ "$MODE" = dry-run ]; then
  jq -r 'select(.action != "unchanged")
    | if .action == "create" then "create \(.id) [\(.desired.status)] \(.desired.name)"
      else "update \(.id) -> \(.macro_id) [\(.desired.status)] \(.desired.name)" end' "$WORK/plan.jsonl"
  printf 'dry run: %s create, %s update, %s unchanged, %s not allowlisted; nothing sent\n' \
    "$creates" "$updates" "$unchanged" "$skipped"
  exit 0
fi

# macro_call <method> <path> [<json body>]: sets HTTP and leaves the response
# body in $WORK/resp and curl's own stderr in $WORK/curl.err.
macro_call() {
  local method=$1 path=$2 body=${3-}
  local args=(--globoff -sS --max-time "$TIMEOUT" -o "$WORK/resp" -w '%{http_code}'
              -X "$method" "$BASE$path" -H @/dev/fd/3)
  [ -z "$body" ] || args+=(-H 'Content-Type: application/json' --data-binary @-)
  : > "$WORK/resp"
  HTTP=$(printf '%s' "$body" | curl "${args[@]}" \
    3< <(printf 'x-macro-user-api-key: %s\n' "$KEY") 2> "$WORK/curl.err") || HTTP=000
  case $HTTP in 2??) return 0 ;; esac
  return 1
}

call_error() {  # <what>: one redacted line describing the last failed call
  local detail
  # Redact the whole text before shortening it: a cut through the key would
  # leave a partial key that redact can no longer match.
  if [ "$HTTP" = 000 ]; then
    detail=$(redact "$(tr '\n' ' ' < "$WORK/curl.err")")
  else
    detail="HTTP $HTTP: $(redact "$(tr '\n' ' ' < "$WORK/resp")")"
  fi
  say "$1 failed: ${detail:0:300}"
}

save_map() {  # <item id> <macro id> <pushed json or null>
  jq --arg id "$1" --arg mid "$2" --argjson pushed "$3" \
    '.tasks[$id] = {macro_id:$mid, pushed:$pushed}' "$WORK/map.json" > "$WORK/map.next" \
    && mv "$WORK/map.next" "$WORK/map.json" \
    && cp "$WORK/map.json" "$MIRROR_DIR/tasks.json.tmp" \
    && mv "$MIRROR_DIR/tasks.json.tmp" "$MAP_FILE"
}

set_status() {  # <macro id> <status>
  local option
  case $2 in
    not_started) option=00000001-0000-0000-0002-000000000001 ;;
    in_progress) option=00000001-0000-0000-0002-000000000002 ;;
    in_review) option=00000001-0000-0000-0002-000000000003 ;;
    completed) option=00000001-0000-0000-0002-000000000004 ;;
    *) return 1 ;;
  esac
  macro_call PUT "/properties/entities/DOCUMENT/$1/$STATUS_PROPERTY_ID" \
    "$(jq -cn --arg o "$option" '{value:{type:"select_option", option_id:$o}}')"
}

push_create() {  # <plan line>
  local line=$1 id desired mid
  id=$(jq -r .id <<<"$line")
  desired=$(jq -c .desired <<<"$line")
  macro_call POST /documents/create_task \
    "$(jq -c '{taskName:.name, markdown:.markdown}' <<<"$desired")" \
    || { call_error "create $id"; return 1; }
  mid=$(jq -r '.documentId // empty' "$WORK/resp" 2>/dev/null)
  [[ $mid =~ ^[A-Za-z0-9-]+$ ]] || { say "create $id failed: no usable documentId in the response"; return 1; }
  save_map "$id" "$mid" null || { say "create $id: could not record Macro task $mid in $MAP_FILE"; return 1; }
  if [ "$(jq -r .status <<<"$desired")" != not_started ]; then
    set_status "$mid" "$(jq -r .status <<<"$desired")" || { call_error "status for $id"; return 1; }
  fi
  save_map "$id" "$mid" "$desired" || { say "create $id: could not record the push in $MAP_FILE"; return 1; }
  printf 'created %s -> %s\n' "$id" "$mid"
}

push_update() {  # <plan line>
  local line=$1 id desired mid revision
  id=$(jq -r .id <<<"$line")
  mid=$(jq -r .macro_id <<<"$line")
  desired=$(jq -c .desired <<<"$line")
  [[ $mid =~ ^[A-Za-z0-9-]+$ ]] || { say "update $id failed: unusable Macro id in $MAP_FILE"; return 1; }
  # Forget the last pushed snapshot before the first write, so an update that
  # fails part way is planned again even if the item reverts to that snapshot.
  save_map "$id" "$mid" null || { say "update $id: could not clear the recorded push in $MAP_FILE"; return 1; }
  macro_call PATCH "/documents/$mid" "$(jq -c '{documentName:.name}' <<<"$desired")" \
    || { call_error "rename $id"; return 1; }
  macro_call GET "/documents/$mid/markdown" || { call_error "read body of $id"; return 1; }
  if [ "$(jq -r .markdown "$WORK/resp" 2>/dev/null)" != "$(jq -r .markdown <<<"$desired")" ]; then
    revision=$(jq -r '.revision // empty' "$WORK/resp" 2>/dev/null)
    [ -n "$revision" ] || { say "update $id failed: the body read returned no revision"; return 1; }
    macro_call PUT "/documents/$mid/markdown" \
      "$(jq -c --arg r "$revision" '{expectedRevision:$r, markdown:.markdown}' <<<"$desired")" \
      || { call_error "write body of $id"; return 1; }
  fi
  set_status "$mid" "$(jq -r .status <<<"$desired")" || { call_error "status for $id"; return 1; }
  save_map "$id" "$mid" "$desired" || { say "update $id: could not record the push in $MAP_FILE"; return 1; }
  printf 'updated %s -> %s\n' "$id" "$mid"
}

failed=0
while IFS= read -r line; do
  [ -n "$line" ] || continue
  case $(jq -r .action <<<"$line") in
    create) push_create "$line" || failed=$((failed + 1)) ;;
    update) push_update "$line" || failed=$((failed + 1)) ;;
  esac
done < "$WORK/plan.jsonl"

printf 'push: %s create, %s update, %s unchanged, %s not allowlisted, %s failed\n' \
  "$creates" "$updates" "$unchanged" "$skipped" "$failed"
[ "$failed" -eq 0 ]
