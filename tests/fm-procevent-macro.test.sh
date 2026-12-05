#!/usr/bin/env bash
# Behavior tests for bin/fm-procevent-macro.sh: listening for Macro comments on
# mirrored held tasks via SSE and periodic re-read, deduplicating seen
# comments, and feeding answers to bin/fm-captain-hold.sh answers --source macro.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MACRO_ADAPTER="$ROOT/bin/fm-procevent-macro.sh"
MIRROR="$ROOT/bin/fm-macro-mirror.sh"
PROCEVENT="$ROOT/bin/fm-procevent.sh"
AXI="$ROOT/bin/fm-tasks-axi.sh"
HOLD="$ROOT/bin/fm-captain-hold.sh"
TMP_ROOT=$(fm_test_tmproot fm-procevent-macro)
SECRET_KEY="mak_TESTsecret0123456789abcdef"

unset TASKS_AXI_FILE TASKS_AXI_BACKEND FM_HOME FM_ROOT_OVERRIDE \
  FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE \
  FM_MACRO_API_BASE MACRO_API_KEY FM_MACRO_POLL_INTERVAL

echo "1..14"

# Loopback fake Macro server supporting:
# - mirror endpoints (POST /documents/create_task, PUT /properties/...)
# - SSE stream (GET /webhook/events/stream) reading queued SSE JSON lines from sse_queue.jsonl
# - comment re-read (GET /messages/document/<id> and /messages/document/<id>/threads/<tid>)
#   reading per-document messages from messages.json
cat > "$TMP_ROOT/stub.py" <<'PY'
import http.server, json, os, re, sys, threading, time, urllib.parse

port_file, dir_path = sys.argv[1], sys.argv[2]
log_file = os.path.join(dir_path, 'requests.jsonl')
sse_file = os.path.join(dir_path, 'sse_queue.jsonl')
msg_file = os.path.join(dir_path, 'messages.json')
thread_file = os.path.join(dir_path, 'threads.json')
sse_hold_file = os.path.join(dir_path, 'sse_hold_secs')
counter, lock = [0], threading.Lock()

class H(http.server.ThreadingHTTPServer):
    daemon_threads = True

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, *a): pass
    def reply(self, code, value):
        data = json.dumps(value).encode()
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def handle_any(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        length = int(self.headers.get('Content-Length') or 0)
        raw = self.rfile.read(length) if length else b''
        key = self.headers.get('x-macro-user-api-key')
        with lock, open(log_file, 'a') as fh:
            fh.write(json.dumps({
                'method': self.command,
                'path': path,
                'query': parsed.query,
                'key_ok': key == os.environ['EXPECT_KEY'],
            }) + '\n')
        if key != os.environ['EXPECT_KEY']:
            return self.reply(401, {'error': 'unauthorized key %s' % key})

        if self.command == 'POST' and path == '/documents/create_task':
            with lock:
                counter[0] += 1
                doc = 'doc-%d' % counter[0]
            return self.reply(200, {'documentId': doc, 'documentMetadata': {}, 'initialSnapshot': ''})

        if self.command == 'PUT' and re.fullmatch(r'/properties/entities/DOCUMENT/[A-Za-z0-9-]+/[0-9a-f-]+', path):
            return self.reply(200, {})

        if self.command == 'GET' and path == '/webhook/events/stream':
            self.send_response(200)
            self.send_header('Content-Type', 'text/event-stream')
            self.send_header('Cache-Control', 'no-cache')
            self.send_header('Connection', 'close')
            self.end_headers()
            hold = float(open(sse_hold_file).read().strip()) if os.path.exists(sse_hold_file) else 0.1
            deadline = time.time() + hold
            sent = 0
            while time.time() < deadline:
                if os.path.exists(sse_file):
                    with lock:
                        lines = open(sse_file).read().splitlines()
                    if sent < len(lines):
                        for ln in lines[sent:]:
                            if ln.strip():
                                self.wfile.write(('data: ' + ln + '\n\n').encode())
                                self.wfile.flush()
                        sent = len(lines)
                time.sleep(0.03)
            return

        m = re.fullmatch(r'/messages/document/([A-Za-z0-9-]+)', path)
        if self.command == 'GET' and m:
            doc_id = m.group(1)
            data = json.load(open(msg_file)) if os.path.exists(msg_file) else {}
            items = data.get(doc_id, [])
            if isinstance(items, dict) and 'pages' in items:
                selection = json.loads(urllib.parse.parse_qs(parsed.query).get('selection', ['{}'])[0])
                page = items['pages'].get(selection.get('cursor') or 'first', {})
                return self.reply(200, page)
            return self.reply(200, {'items': items, 'next_cursor': None, 'previous_cursor': None})

        m = re.fullmatch(r'/messages/document/([A-Za-z0-9-]+)/threads/([A-Za-z0-9-]+)', path)
        if self.command == 'GET' and m:
            doc_id, tid = m.group(1), m.group(2)
            data = json.load(open(thread_file)) if os.path.exists(thread_file) else {}
            entry = data.get(f'{doc_id}:{tid}', {'root': None, 'replies': [], 'state': {}})
            return self.reply(200, entry)

        self.reply(404, {'error': 'no route'})
    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = handle_any

server = H(('127.0.0.1', 0), Handler)
open(port_file, 'w').write(str(server.server_address[1]))
threading.Timer(float(os.environ.get('LIFETIME', '120')), server.shutdown).start()
server.serve_forever()
PY

STUB_PID=''
STUB_DIR=''
stub_start() {
  local dir=$1 i
  mkdir -p "$dir"
  : > "$dir/requests.jsonl"
  : > "$dir/sse_queue.jsonl"
  printf '{}' > "$dir/messages.json"
  printf '{}' > "$dir/threads.json"
  rm -f "$dir/port" "$dir/sse_hold_secs"
  EXPECT_KEY="$SECRET_KEY" python3 "$TMP_ROOT/stub.py" "$dir/port" "$dir" &
  STUB_PID=$!
  STUB_DIR=$dir
  for i in $(seq 1 100); do [ -s "$dir/port" ] && break; sleep 0.05; done
  [ -s "$dir/port" ] || fail "Macro stand-in did not start"
}
stub_stop() { [ -z "$STUB_PID" ] || { kill "$STUB_PID" 2>/dev/null; wait "$STUB_PID" 2>/dev/null; STUB_PID=''; }; }
trap 'stub_stop; fm_test_cleanup' EXIT

make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/data" "$home/state" "$home/config"
  printf '  # configured Macro users\n\n captain-user  \n' > "$home/config/macro-commenters"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  printf 'alpha\n' > "$home/config/macro-mirror"
  [ "${2:-}" != with-key ] || printf 'MACRO_API_KEY="%s"\n' "$SECRET_KEY" > "$home/.env"
  printf '%s\n' "$home"
}

setup_backlog_and_mirror() {
  local home=$1 port=$2
  FM_HOME="$home" bash -c '
    set -eu
    "$2" hold t-held --reason "Ship PR 3?" --title "Held decision" --repo alpha >/dev/null
    "$2" hold t-held-2 --reason "Keep port 8080?" --title "Second held decision" --repo alpha >/dev/null
    "$1" add t-flight "In flight work" --repo alpha >/dev/null
    "$1" start t-flight >/dev/null
    FM_MACRO_API_BASE="http://127.0.0.1:$3" "$4" --push >/dev/null
  ' _ "$AXI" "$HOLD" "$port" "$MIRROR"
}

run_in_home() {
  local home=$1; shift
  FM_HOME="$home" "$@"
}

# 1. Missing key and untrusted endpoint refusals
home=$(make_home missing-key)
rc=0
err=$(run_in_home "$home" bash "$MACRO_ADAPTER" arm 2>&1) || rc=$?
[ "$rc" -eq 3 ] || fail "expected exit 3 for missing key, got $rc: $err"
[[ "$err" == *"Macro key not configured"* ]] || fail "unexpected missing-key message: $err"

rc=0
err=$(FM_MACRO_API_BASE="https://evil.example.com/dss" run_in_home "$home" bash "$MACRO_ADAPTER" arm 2>&1) || rc=$?
[ "$rc" -eq 2 ] || fail "expected exit 2 for untrusted endpoint, got $rc: $err"

home=$(make_home bot-key)
printf 'MACRO_API_KEY="mbot_testtoken"\n' > "$home/.env"
rc=0
err=$(FM_MACRO_API_BASE="http://127.0.0.1:9999" run_in_home "$home" bash "$MACRO_ADAPTER" arm 2>&1) || rc=$?
[ "$rc" -eq 2 ] || fail "expected exit 2 for bot token, got $rc: $err"
pass "missing key, bot token, and untrusted endpoints are refused before any network call"

# 2. SSE stream comment -> autohandle -> captain hold closed with --source macro
stub_start "$TMP_ROOT/stub-sse"
port=$(cat "$STUB_DIR/port")
home=$(make_home sse with-key)
setup_backlog_and_mirror "$home" "$port"
doc_held=$(jq -r '.tasks["t-held"].macro_id' "$home/state/macro-mirror/tasks.json")
doc_flight=$(jq -r '.tasks["t-flight"].macro_id' "$home/state/macro-mirror/tasks.json")
[ -n "$doc_held" ] && [ -n "$doc_flight" ] || fail "mirror did not record macro ids"

now_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
later_utc=$(date -u -d '+10 seconds' +%Y-%m-%dT%H:%M:%SZ)

printf '3\n' > "$STUB_DIR/sse_hold_secs"
# Queue a comment on an unmapped doc, a comment on an in-flight (non-held) doc,
# and finally a real comment on the mirrored held doc.
cat > "$STUB_DIR/sse_queue.jsonl" <<EOF
{"event_type":"message.posted","metadata":{"message_id":"msg-unmapped","content":"answer: ignore me","created_at":"$now_utc","parent":{"type":"document","id":"doc-unknown"}}}
{"event_type":"message.posted","metadata":{"message_id":"msg-flight","content":"answer: ignore flight","created_at":"$now_utc","parent":{"type":"document","id":"$doc_flight"}}}
{"event_type":"message.posted","metadata":{"message_id":"msg-sse-unknown","content":"answer: UNKNOWN_AUTHOR_SECRET","created_at":"$now_utc","sender":{"type":"user","id":"unknown-user"},"parent":{"type":"document","id":"$doc_held"}}}
{"event_type":"message.posted","metadata":{"message_id":"msg-sse-bot","content":"answer: BOT_AUTHOR_SECRET","created_at":"$now_utc","sender":{"type":"bot","id":"captain-user"},"parent":{"type":"document","id":"$doc_held"}}}
{"event_type":"message.posted","metadata":{"message_id":"msg-sse-1","content":"ANSWER: Ship it!\nWith tests.","created_at":"$later_utc","sender":{"type":"user","id":"captain-user"},"parent":{"type":"document","id":"$doc_held"}}}
EOF

poll_out=$(FM_MACRO_API_BASE="http://127.0.0.1:$port" run_in_home "$home" bash "$MACRO_ADAPTER" poll --interval 5 --once 2>"$TMP_ROOT/sse-rejected.log") \
  || fail "poll failed on SSE stream"
jq -e '.schema == "fm-macro-comments.v1" and (.comments | length) == 1 and .comments[0].id == "msg-sse-1" and .comments[0].task_id == "t-held" and .comments[0].content == "ANSWER: Ship it! With tests."' <<<"$poll_out" >/dev/null \
  || fail "unexpected poll output from SSE: $poll_out"
grep -q 'msg-sse-unknown' "$TMP_ROOT/sse-rejected.log" || fail "unknown SSE author was not logged"
grep -q 'msg-sse-bot' "$TMP_ROOT/sse-rejected.log" || fail "bot SSE author was not logged"
[[ "$(cat "$TMP_ROOT/sse-rejected.log")" != *UNKNOWN_AUTHOR_SECRET* ]] || fail "unknown SSE comment text was logged"
[[ "$(cat "$TMP_ROOT/sse-rejected.log")" != *BOT_AUTHOR_SECRET* ]] || fail "bot SSE comment text was logged"

# Feed through autohandle (simulating fm-procevent capture + autohandle).
mkdir -p "$home/state/procevent-inbox"
printf '%s\n' "$poll_out" > "$home/state/procevent-inbox/macro.1.result"
printf 'macro\n' > "$home/state/procevent-inbox/macro.1.adapter"

# Verify `answers` strips the prefix, uses an empty label, and never emits a 4th release field.
ans_line=$(bash "$MACRO_ADAPTER" answers "$home/state/procevent-inbox/macro.1.result")
[ "$ans_line" = $'t-held\tShip it! With tests.\t' ] || fail "unexpected answers line: $ans_line"

run_in_home "$home" bash "$MACRO_ADAPTER" autohandle macro 1 "$home/state/procevent-inbox/macro.1.result" \
  || fail "autohandle failed"

# Captain hold must now be closed with source macro, and not released.
run_in_home "$home" bash "$HOLD" open t-held >/dev/null 2>&1 && fail "t-held should be closed after answer"
show_out=$(run_in_home "$home" bash "$AXI" show t-held)
[[ "$show_out" == *"macro"* ]] || fail "expected --source macro provenance in task body: $show_out"
jq -e '.seen["msg-sse-1"] == true' "$home/state/macro-mirror/seen-comments.json" >/dev/null \
  || fail "msg-sse-1 not recorded in seen-comments.json"
pass "SSE comment on mirrored held task closes captain hold with --source macro and ignores non-held docs"

# 3. Missing and empty commenter allowlists admit no answers.
home_no_allow=$(make_home no-commenters with-key)
setup_backlog_and_mirror "$home_no_allow" "$port"
doc_no_allow=$(jq -r '.tasks["t-held"].macro_id' "$home_no_allow/state/macro-mirror/tasks.json")
printf '0.1\n' > "$STUB_DIR/sse_hold_secs"
printf '{}' > "$STUB_DIR/messages.json"
cat > "$STUB_DIR/sse_queue.jsonl" <<EOF
{"event_type":"message.posted","metadata":{"message_id":"msg-no-allow","content":"answer: NO_ALLOW_SECRET","created_at":"$later_utc","sender":{"type":"user","id":"captain-user"},"parent":{"type":"document","id":"$doc_no_allow"}}}
EOF
for allow_state in absent empty; do
  if [ "$allow_state" = absent ]; then rm "$home_no_allow/config/macro-commenters"; else : > "$home_no_allow/config/macro-commenters"; fi
  rm -f "$home_no_allow/state/macro-mirror/seen-comments.json"
  no_allow_out=$(FM_MACRO_API_BASE="http://127.0.0.1:$port" run_in_home "$home_no_allow" bash "$MACRO_ADAPTER" poll --interval 1 --once 2>"$TMP_ROOT/no-allow-$allow_state.log") \
    || fail "poll failed with $allow_state commenter allowlist"
  jq -e '.comments == []' <<<"$no_allow_out" >/dev/null || fail "$allow_state commenter allowlist admitted a comment"
  grep -q 'msg-no-allow' "$TMP_ROOT/no-allow-$allow_state.log" || fail "$allow_state commenter rejection was not logged"
  [[ "$(cat "$TMP_ROOT/no-allow-$allow_state.log")" != *NO_ALLOW_SECRET* ]] || fail "$allow_state commenter log exposed comment text"
done
pass "missing and empty commenter allowlists reject comments without logging their text"

# 4. A terminally skipped answer is seen, while an unresolved task stays retryable.
home3=$(make_home answer-failure)
FM_HOME="$home3" bash "$HOLD" hold t-terminal --reason "Already resolved?" --title "Terminal answer" --repo alpha >/dev/null
printf 't-terminal\tpreclosed\ttest\n' | run_in_home "$home3" bash "$HOLD" answers --source test >/dev/null
mkdir -p "$home3/state/procevent-inbox"
cat > "$home3/state/procevent-inbox/macro.3.result" <<'EOF'
{"schema":"fm-macro-comments.v1","comments":[{"id":"msg-terminal","task_id":"t-terminal","content":"answer: Late answer","created_at":"2026-12-05T14:00:00Z"},{"id":"msg-retry","task_id":"t-missing","content":"answer: Retry this answer","created_at":"2026-12-05T14:00:01Z"}]}
EOF
rc=0
run_in_home "$home3" bash "$MACRO_ADAPTER" handle macro 3 "$home3/state/procevent-inbox/macro.3.result" >/dev/null 2>&1 || rc=$?
[ "$rc" -ne 0 ] || fail "handle accepted a batch containing an unresolved task"
jq -e '.seen["msg-terminal"] == true and (.seen["msg-retry"] // false) == false' \
  "$home3/state/macro-mirror/seen-comments.json" >/dev/null \
  || fail "handle did not keep per-comment seen state for mixed answer outcomes"
pass "handle records terminal skips individually and leaves failed answers unseen"

# 5. Periodic re-read deduplicates already-ingested comments and ingests missed + thread replies
printf '0.1\n' > "$STUB_DIR/sse_hold_secs"
: > "$STUB_DIR/sse_queue.jsonl"
doc_held2=$(jq -r '.tasks["t-held-2"].macro_id' "$home/state/macro-mirror/tasks.json")
cat > "$STUB_DIR/messages.json" <<EOF
{
  "$doc_held": [
    {"id": "msg-sse-1", "content": "ANSWER: Ship it!\nWith tests.", "created_at": "$later_utc", "deleted_at": null, "sender_id": "captain-user", "bot_profile": null, "thread": {"reply_count": 0, "preview": []}}
  ],
  "$doc_held2": [
    {"id": "msg-reread-unknown", "content": "answer: REREAD_UNKNOWN_SECRET", "created_at": "$later_utc", "deleted_at": null, "sender_id": "unknown-user", "bot_profile": null, "thread": {"reply_count": 0, "preview": []}},
    {"id": "msg-reread-bot", "content": "answer: REREAD_BOT_SECRET", "created_at": "$later_utc", "deleted_at": null, "sender_id": "captain-user", "bot_profile": {"id": "bot-1"}, "thread": {"reply_count": 0, "preview": []}},
    {"id": "msg-deleted", "content": "answer: Ignore deleted", "created_at": "$later_utc", "deleted_at": "$later_utc", "sender_id": "captain-user", "bot_profile": null, "thread": {"reply_count": 0, "preview": []}},
    {"id": "msg-root-2", "content": "answer: Yes, keep 8080", "created_at": "$later_utc", "deleted_at": null, "sender_id": "captain-user", "bot_profile": null, "thread": {"reply_count": 2, "preview": []}}
  ]
}
EOF
cat > "$STUB_DIR/threads.json" <<EOF
{
  "$doc_held2:msg-root-2": {
    "root": {"id": "msg-root-2", "content": "answer: Yes, keep 8080", "created_at": "$later_utc", "deleted_at": null, "sender_id": "captain-user", "bot_profile": null},
    "replies": [
      {"id": "msg-reply-2", "content": "answer: Confirmed", "created_at": "$later_utc", "deleted_at": null, "sender_id": "unknown-user", "bot_profile": null}
    ],
    "state": {}
  }
}
EOF

reread_out=$(FM_MACRO_API_BASE="http://127.0.0.1:$port" run_in_home "$home" bash "$MACRO_ADAPTER" poll --interval 1 --once 2>"$TMP_ROOT/reread-rejected.log") \
  || fail "periodic re-read poll failed"
# msg-sse-1 must NOT be returned again; msg-deleted and non-allowlisted reply skipped; msg-root-2 returned.
jq -e '(.comments | map(.id)) == ["msg-root-2"]' <<<"$reread_out" >/dev/null \
  || fail "unexpected re-read output (dedup or thread expansion failed): $reread_out"
grep -q 'msg-reread-unknown' "$TMP_ROOT/reread-rejected.log" || fail "unknown re-read author was not logged"
grep -q 'msg-reread-bot' "$TMP_ROOT/reread-rejected.log" || fail "bot re-read author was not logged"
[[ "$(cat "$TMP_ROOT/reread-rejected.log")" != *REREAD_UNKNOWN_SECRET* ]] || fail "unknown re-read comment text was logged"
[[ "$(cat "$TMP_ROOT/reread-rejected.log")" != *REREAD_BOT_SECRET* ]] || fail "bot re-read comment text was logged"

printf '%s\n' "$reread_out" > "$home/state/procevent-inbox/macro.2.result"
printf 'macro\n' > "$home/state/procevent-inbox/macro.2.adapter"
run_in_home "$home" bash "$MACRO_ADAPTER" autohandle macro 2 "$home/state/procevent-inbox/macro.2.result" \
  || fail "autohandle failed on re-read batch"
run_in_home "$home" bash "$HOLD" open t-held-2 >/dev/null 2>&1 && fail "t-held-2 should be closed"

# Subsequent re-read with no new comments returns empty and classifies as silent.
empty_out=$(FM_MACRO_API_BASE="http://127.0.0.1:$port" run_in_home "$home" bash "$MACRO_ADAPTER" poll --interval 1 --once) \
  || fail "empty re-read poll failed"
printf '%s\n' "$empty_out" > "$TMP_ROOT/empty.result"
[ "$(bash "$MACRO_ADAPTER" classify "$TMP_ROOT/empty.result")" = "empty" ] || fail "expected empty classify"
bash "$MACRO_ADAPTER" silent "$TMP_ROOT/empty.result" || fail "expected silent exit 0 on empty result"
pass "periodic re-read deduplicates seen comments, expands threads, skips deleted, and stays silent when empty"

# 6. Listing pagination survives thread expansion overwriting the response buffer.
home_pages=$(make_home reread-pagination with-key)
FM_HOME="$home_pages" bash "$HOLD" hold t-page --reason "Pagination check" --title "Pagination" --repo alpha >/dev/null
mkdir -p "$home_pages/state/macro-mirror"
printf '{"schema":"fm-macro-mirror.v1","tasks":{"t-page":{"macro_id":"doc-pages","pushed":null}}}\n' \
  > "$home_pages/state/macro-mirror/tasks.json"
page_timestamp=$(date -u -d '+60 seconds' +%Y-%m-%dT%H:%M:%SZ)
cat > "$STUB_DIR/messages.json" <<EOF
{
  "doc-pages": {
    "pages": {
      "first": {"items":[{"id":"msg-page-thread","content":"Thread root","created_at":"$page_timestamp","deleted_at":null,"sender_id":"captain-user","bot_profile":null,"thread":{"reply_count":1,"preview":[]}}],"next_cursor":"cursor-2"},
      "cursor-2": {"items":[{"id":"msg-later-page","content":"answer: Page two approval","created_at":"$page_timestamp","deleted_at":null,"sender_id":"captain-user","bot_profile":null,"thread":{"reply_count":0,"preview":[]}}],"next_cursor":null}
    }
  }
}
EOF
printf '{}' > "$STUB_DIR/threads.json"
pages_out=$(FM_MACRO_API_BASE="http://127.0.0.1:$port" run_in_home "$home_pages" bash "$MACRO_ADAPTER" poll --interval 1 --once) \
  || fail "paginated re-read poll failed"
jq -e '.comments | any(.id == "msg-later-page")' <<<"$pages_out" >/dev/null \
  || fail "re-read missed the next page after expanding a thread: $pages_out"
pass "periodic re-read retains listing cursor across thread expansion"

# 7. Full fm-procevent.sh integration: arm + start + autohandle + self-announcing + retire
home2=$(make_home procevent-e2e with-key)
setup_backlog_and_mirror "$home2" "$port"
# Use a short-lived single-task hold for e2e: close t-held-2 first so only t-held is open.
printf 't-held-2\tn/a\ttest\n' | run_in_home "$home2" bash "$HOLD" answers --source test >/dev/null
doc_e2e=$(jq -r '.tasks["t-held"].macro_id' "$home2/state/macro-mirror/tasks.json")
e2e_utc=$(date -u -d '+10 seconds' +%Y-%m-%dT%H:%M:%SZ)
cat > "$STUB_DIR/messages.json" <<EOF
{
  "$doc_e2e": [
    {"id": "msg-e2e-1", "content": "answer: Approved via procevent", "created_at": "$e2e_utc", "deleted_at": null, "sender_id": "captain-user", "bot_profile": null, "thread": {"reply_count": 0, "preview": []}}
  ]
}
EOF

FM_MACRO_API_BASE="http://127.0.0.1:$port" run_in_home "$home2" bash "$MACRO_ADAPTER" arm --interval 1 >/dev/null \
  || fail "arm failed"
list_out=$(run_in_home "$home2" bash "$PROCEVENT" list)
[[ "$list_out" == *"macro"* ]] || fail "macro source not registered: $list_out"

# Start fm-procevent in background; it should capture msg-e2e-1, autohandle it (closing t-held),
# emit NO check wake (self-announcing), and relisten.
FM_MACRO_API_BASE="http://127.0.0.1:$port" run_in_home "$home2" bash "$PROCEVENT" start macro >"$TMP_ROOT/procevent.out" 2>"$TMP_ROOT/procevent.err" &
pe_pid=$!
for _ in $(seq 1 60); do
  if ! run_in_home "$home2" bash "$HOLD" open t-held >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done
run_in_home "$home2" bash "$MACRO_ADAPTER" retire >/dev/null 2>&1 || true
kill "$pe_pid" 2>/dev/null || true
wait "$pe_pid" 2>/dev/null || true

run_in_home "$home2" bash "$HOLD" open t-held >/dev/null 2>&1 \
  && fail "t-held should be closed by fm-procevent autohandle: $(cat "$TMP_ROOT/procevent.err")"
[ ! -e "$home2/state/checks.pending" ] || ! grep -q "procevent:macro:" "$home2/state/checks.pending" \
  || fail "self-announcing autohandled capture should not leave a procevent:macro check wake"
pass "fm-procevent.sh arm, start, autohandle, and retire work end-to-end"

# 7. Key redaction: a 401/500 error echoing the key is redacted
wrong_home=$(make_home wrong-key)
printf 'MACRO_API_KEY="mak_WRONGsecret999"\n' > "$wrong_home/.env"
FM_HOME="$wrong_home" bash "$HOLD" hold t-redact --reason "Redact test" --title "Redact" --repo alpha >/dev/null
mkdir -p "$wrong_home/state/macro-mirror"
printf '{"schema":"fm-macro-mirror.v1","tasks":{"t-redact":{"macro_id":"doc-redact","pushed":null}}}\n' \
  > "$wrong_home/state/macro-mirror/tasks.json"
err_out=$(FM_MACRO_API_BASE="http://127.0.0.1:$port" FM_HOME="$wrong_home" timeout 15 bash "$MACRO_ADAPTER" poll --interval 1 --once 2>&1 >/dev/null || true)
[[ "$err_out" != *"mak_WRONGsecret999"* ]] || fail "API key leaked into stderr: $err_out"
pass "MACRO_API_KEY is never leaked in error output"

# 8. R1 (P1-1): Pre-hold comment is rejected, logged once, and never closes a later hold.
home_r1=$(make_home r1-prehold with-key)
FM_HOME="$home_r1" bash "$AXI" add t-later "Pre-hold task" --repo alpha >/dev/null
FM_HOME="$home_r1" bash "$HOLD" hold t-later --reason "Spend 500 GBP on X?" --title "Pre-hold task" --repo alpha >/dev/null
mkdir -p "$home_r1/state/macro-mirror"
printf '{"schema":"fm-macro-mirror.v1","tasks":{"t-later":{"macro_id":"doc-r1","pushed":null}}}\n' \
  > "$home_r1/state/macro-mirror/tasks.json"
cat > "$STUB_DIR/messages.json" <<'EOF'
{
  "doc-r1": [
    {"id": "old-1", "content": "answer: looks fine so far", "created_at": "2026-12-01T00:00:00Z", "deleted_at": null, "sender_id": "captain-user", "bot_profile": null, "thread": {"reply_count": 0, "preview": []}}
  ]
}
EOF
r1_out=$(FM_MACRO_API_BASE="http://127.0.0.1:$port" run_in_home "$home_r1" bash "$MACRO_ADAPTER" poll --interval 1 --once 2>"$TMP_ROOT/r1-1.log") \
  || fail "R1 poll 1 failed"
jq -e '.comments == []' <<<"$r1_out" >/dev/null || fail "R1 pre-hold comment was admitted: $r1_out"
grep -q 'old-1' "$TMP_ROOT/r1-1.log" || fail "R1 pre-hold rejection was not logged"
run_in_home "$home_r1" bash "$HOLD" open t-later >/dev/null 2>&1 || fail "R1 hold should still be open"
# P3-3: Second poll must not re-log old-1 because it was marked seen.
FM_MACRO_API_BASE="http://127.0.0.1:$port" run_in_home "$home_r1" bash "$MACRO_ADAPTER" poll --interval 1 --once 2>"$TMP_ROOT/r1-2.log" >/dev/null
! grep -q 'old-1' "$TMP_ROOT/r1-2.log" || fail "R1 rejected comment was re-logged on second poll"
pass "R1: pre-hold comment is rejected, logged once, and never closes a later hold"

# 9. R4 (P2-1): Captain comment without answer: prefix becomes a non-closing wake.
home_r4=$(make_home r4-non-answer with-key)
FM_HOME="$home_r4" bash "$HOLD" hold t-q --reason "Discard branch X?" --title "Question hold" --repo alpha >/dev/null
mkdir -p "$home_r4/state/macro-mirror" "$home_r4/state/procevent-inbox"
printf '{"schema":"fm-macro-mirror.v1","tasks":{"t-q":{"macro_id":"doc-r4","pushed":null}}}\n' \
  > "$home_r4/state/macro-mirror/tasks.json"
r4_utc=$(date -u -d '+10 seconds' +%Y-%m-%dT%H:%M:%SZ)
cat > "$STUB_DIR/messages.json" <<EOF
{
  "doc-r4": [
    {"id": "msg-q-1", "content": "what is on that branch?", "created_at": "$r4_utc", "deleted_at": null, "sender_id": "captain-user", "bot_profile": null, "thread": {"reply_count": 0, "preview": []}}
  ]
}
EOF
r4_out=$(FM_MACRO_API_BASE="http://127.0.0.1:$port" run_in_home "$home_r4" bash "$MACRO_ADAPTER" poll --interval 1 --once) \
  || fail "R4 poll failed"
printf '%s\n' "$r4_out" > "$home_r4/state/procevent-inbox/macro.1.result"
printf 'macro\n' > "$home_r4/state/procevent-inbox/macro.1.adapter"
rc=0
run_in_home "$home_r4" bash "$MACRO_ADAPTER" autohandle macro 1 "$home_r4/state/procevent-inbox/macro.1.result" 2>"$TMP_ROOT/r4-handle.log" || rc=$?
[ "$rc" -ne 0 ] || fail "R4 non-answer comment should exit non-zero to wake firstmate"
grep -q 't-q' "$TMP_ROOT/r4-handle.log" || fail "R4 log missing task id: $(cat "$TMP_ROOT/r4-handle.log")"
grep -q 'msg-q-1' "$TMP_ROOT/r4-handle.log" || fail "R4 log missing comment id: $(cat "$TMP_ROOT/r4-handle.log")"
[[ "$(cat "$TMP_ROOT/r4-handle.log")" != *"what is on that branch?"* ]] || fail "R4 log leaked comment text"
run_in_home "$home_r4" bash "$HOLD" open t-q >/dev/null 2>&1 || fail "R4 hold must stay open"
jq -e '.seen["msg-q-1"] == true' "$home_r4/state/macro-mirror/seen-comments.json" >/dev/null || fail "R4 comment not marked seen"
pass "R4: non-answer captain comment raises non-closing wake without comment text"

# 10. R2 (P2-2): Multiple unseen answer: comments for one task sort by created_at and do not auto-close.
home_r2=$(make_home r2-multi with-key)
FM_HOME="$home_r2" bash "$HOLD" hold t-two --reason "Spend 100?" --title "Multi answer" --repo alpha >/dev/null
mkdir -p "$home_r2/state/macro-mirror" "$home_r2/state/procevent-inbox"
printf '{"schema":"fm-macro-mirror.v1","tasks":{"t-two":{"macro_id":"doc-r2","pushed":null}}}\n' \
  > "$home_r2/state/macro-mirror/tasks.json"
t_later1=$(date -u -d '+10 seconds' +%Y-%m-%dT%H:%M:%SZ)
t_later2=$(date -u -d '+20 seconds' +%Y-%m-%dT%H:%M:%SZ)
cat > "$STUB_DIR/messages.json" <<EOF
{
  "doc-r2": [
    {"id": "zzz-first", "content": "answer: yes spend it", "created_at": "$t_later1", "deleted_at": null, "sender_id": "captain-user", "bot_profile": null, "thread": {"reply_count": 0, "preview": []}},
    {"id": "aaa-second", "content": "answer: NO wait, cancel that", "created_at": "$t_later2", "deleted_at": null, "sender_id": "captain-user", "bot_profile": null, "thread": {"reply_count": 0, "preview": []}}
  ]
}
EOF
r2_out=$(FM_MACRO_API_BASE="http://127.0.0.1:$port" run_in_home "$home_r2" bash "$MACRO_ADAPTER" poll --interval 1 --once) \
  || fail "R2 poll failed"
jq -e '(.comments | map(.id)) == ["zzz-first", "aaa-second"]' <<<"$r2_out" >/dev/null \
  || fail "R2 comments not sorted by created_at: $r2_out"
printf '%s\n' "$r2_out" > "$home_r2/state/procevent-inbox/macro.1.result"
printf 'macro\n' > "$home_r2/state/procevent-inbox/macro.1.adapter"
rc=0
run_in_home "$home_r2" bash "$MACRO_ADAPTER" autohandle macro 1 "$home_r2/state/procevent-inbox/macro.1.result" 2>"$TMP_ROOT/r2-handle.log" || rc=$?
[ "$rc" -ne 0 ] || fail "R2 multiple answers should not auto-close"
run_in_home "$home_r2" bash "$HOLD" open t-two >/dev/null 2>&1 || fail "R2 hold must stay open"
jq -e '.seen["zzz-first"] == true and .seen["aaa-second"] == true' "$home_r2/state/macro-mirror/seen-comments.json" >/dev/null \
  || fail "R2 comments not marked seen"
pass "R2: multiple answer comments sort by created_at and wake firstmate without auto-closing"

# 11. P3-1 / P3-3 / P3-4: reconcile filtered, >512 char warning, firstmate marker ignored.
home_p3=$(make_home p3-guards with-key)
FM_HOME="$home_p3" bash "$HOLD" hold t-p3 --reason "P3 check" --title "P3 check" --repo alpha >/dev/null
mkdir -p "$home_p3/state/macro-mirror" "$home_p3/state/procevent-inbox"
printf '{"schema":"fm-macro-mirror.v1","tasks":{"t-p3":{"macro_id":"doc-p3","pushed":null}}}\n' \
  > "$home_p3/state/macro-mirror/tasks.json"
long_ans=$(python3 -c 'print("answer: " + "x"*520)')
p3_utc1=$(date -u -d '+10 seconds' +%Y-%m-%dT%H:%M:%SZ)
p3_utc2=$(date -u -d '+20 seconds' +%Y-%m-%dT%H:%M:%SZ)
cat > "$STUB_DIR/messages.json" <<EOF
{
  "doc-p3": [
    {"id": "msg-marker", "content": "answer: Mirrored one way from Firstmate; edits here are not read back.", "created_at": "$p3_utc1", "deleted_at": null, "sender_id": "captain-user", "bot_profile": null, "thread": {"reply_count": 0, "preview": []}},
    {"id": "msg-rec", "content": "answer: reconcile", "created_at": "$p3_utc1", "deleted_at": null, "sender_id": "captain-user", "bot_profile": null, "thread": {"reply_count": 0, "preview": []}},
    {"id": "msg-long", "content": "$long_ans", "created_at": "$p3_utc2", "deleted_at": null, "sender_id": "captain-user", "bot_profile": null, "thread": {"reply_count": 0, "preview": []}}
  ]
}
EOF
p3_out=$(FM_MACRO_API_BASE="http://127.0.0.1:$port" run_in_home "$home_p3" bash "$MACRO_ADAPTER" poll --interval 1 --once 2>"$TMP_ROOT/p3-poll.log") \
  || fail "P3 poll failed"
! jq -e '.comments[] | select(.id == "msg-marker")' <<<"$p3_out" >/dev/null || fail "firstmate marker comment was ingested"
printf '%s\n' "$p3_out" > "$home_p3/state/procevent-inbox/macro.1.result"
printf 'macro\n' > "$home_p3/state/procevent-inbox/macro.1.adapter"
p3_ans=$(bash "$MACRO_ADAPTER" answers "$home_p3/state/procevent-inbox/macro.1.result")
[[ "$p3_ans" != *"reconcile"* ]] || fail "reconcile was not filtered from answers"
rc=0
run_in_home "$home_p3" bash "$MACRO_ADAPTER" autohandle macro 1 "$home_p3/state/procevent-inbox/macro.1.result" 2>"$TMP_ROOT/p3-handle.log" || rc=$?
[ "$rc" -ne 0 ] || fail "P3 batch with reconcile should exit non-zero to surface once"
grep -q 'exceeds 512 chars' "$TMP_ROOT/p3-handle.log" || fail "missing >512 char warning"
jq -e '.seen["msg-marker"] == true and .seen["msg-rec"] == true and .seen["msg-long"] == true' "$home_p3/state/macro-mirror/seen-comments.json" >/dev/null \
  || fail "P3 comments not marked seen"
pass "P3: firstmate marker ignored, reconcile filtered, and >512 char answer warned"

# 12. A comment captured under an earlier hold lifecycle cannot close a reopened hold.
home_stale=$(make_home stale-hold-identity)
FM_HOME="$home_stale" bash "$HOLD" hold t-stale --reason "Stale identity check" --title "Stale" --repo alpha >/dev/null
old_identity=$(run_in_home "$home_stale" bash "$HOLD" open t-stale --identity)
old_opened_at=${old_identity%%#*}
printf 'answer from earlier hold\n' > "$home_stale/old-answer.txt"
sleep 1
run_in_home "$home_stale" bash "$HOLD" answer t-stale --decision-file "$home_stale/old-answer.txt" --release >/dev/null
FM_HOME="$home_stale" bash "$HOLD" hold t-stale --reason "Reopened identity check" >/dev/null
mkdir -p "$home_stale/state/macro-mirror" "$home_stale/state/procevent-inbox"
printf '{"schema":"fm-macro-mirror.v1","tasks":{"t-stale":{"macro_id":"doc-stale","pushed":null}}}\n' \
  > "$home_stale/state/macro-mirror/tasks.json"
cat > "$home_stale/state/procevent-inbox/macro.1.result" <<EOF
{"schema":"fm-macro-comments.v1","comments":[{"id":"msg-stale","task_id":"t-stale","content":"answer: stale approval","created_at":"$old_opened_at"}]}
EOF
printf 'macro\n' > "$home_stale/state/procevent-inbox/macro.1.adapter"
run_in_home "$home_stale" bash "$MACRO_ADAPTER" autohandle macro 1 "$home_stale/state/procevent-inbox/macro.1.result" 2>"$TMP_ROOT/stale-hold.log" \
  || fail "stale comment should be safely consumed: $(cat "$TMP_ROOT/stale-hold.log")"
run_in_home "$home_stale" bash "$HOLD" open t-stale >/dev/null 2>&1 \
  || fail "stale comment closed the reopened hold"
jq -e '.seen["msg-stale"] == true' "$home_stale/state/macro-mirror/seen-comments.json" >/dev/null \
  || fail "stale comment was not marked seen"
grep -q 'stale answer comment msg-stale' "$TMP_ROOT/stale-hold.log" \
  || fail "stale comment rejection was not logged"
pass "stale hold identity is revalidated before applying Macro answers"

# 13. Hold timestamps are second-resolution: same-second comments are rejected, next-second comments are accepted.
home_subsec=$(make_home subsecond-hold-identity)
FM_HOME="$home_subsec" bash "$HOLD" hold t-subsec --reason "Subsecond identity check" --title "Subsecond" --repo alpha >/dev/null
subsec_identity=$(run_in_home "$home_subsec" bash "$HOLD" open t-subsec --identity)
subsec_opened_at=${subsec_identity%%#*}
subsec_opened_epoch=$(date -u -d "$subsec_opened_at" +%s)
subsec_same_at=${subsec_opened_at%Z}.200Z
subsec_next_at=$(date -u -d "@$((subsec_opened_epoch + 1))" +%Y-%m-%dT%H:%M:%SZ)
mkdir -p "$home_subsec/state/macro-mirror" "$home_subsec/state/procevent-inbox"
printf '{"schema":"fm-macro-mirror.v1","tasks":{"t-subsec":{"macro_id":"doc-subsec","pushed":null}}}\n' \
  > "$home_subsec/state/macro-mirror/tasks.json"
cat > "$home_subsec/state/procevent-inbox/macro.1.result" <<EOF
{"schema":"fm-macro-comments.v1","comments":[{"id":"msg-same-second","task_id":"t-subsec","content":"answer: same-second approval","created_at":"$subsec_same_at"}]}
EOF
printf 'macro\n' > "$home_subsec/state/procevent-inbox/macro.1.adapter"
run_in_home "$home_subsec" bash "$MACRO_ADAPTER" autohandle macro 1 "$home_subsec/state/procevent-inbox/macro.1.result" 2>"$TMP_ROOT/subsec-same.log" \
  || fail "same-second comment should be safely consumed"
run_in_home "$home_subsec" bash "$HOLD" open t-subsec >/dev/null 2>&1 \
  || fail "same-second comment closed the hold"
jq -e '.seen["msg-same-second"] == true' "$home_subsec/state/macro-mirror/seen-comments.json" >/dev/null \
  || fail "same-second comment was not marked seen"

cat > "$home_subsec/state/procevent-inbox/macro.2.result" <<EOF
{"schema":"fm-macro-comments.v1","comments":[{"id":"msg-next-second","task_id":"t-subsec","content":"answer: next-second approval","created_at":"$subsec_next_at"}]}
EOF
printf 'macro\n' > "$home_subsec/state/procevent-inbox/macro.2.adapter"
run_in_home "$home_subsec" bash "$MACRO_ADAPTER" autohandle macro 2 "$home_subsec/state/procevent-inbox/macro.2.result" 2>"$TMP_ROOT/subsec-next.log" \
  || fail "next-second comment should be applied: $(cat "$TMP_ROOT/subsec-next.log")"
run_in_home "$home_subsec" bash "$HOLD" open t-subsec >/dev/null 2>&1 \
  && fail "next-second comment did not close the hold"
pass "same-second Macro answer rejected and next-second answer accepted"

stub_stop
printf 'FM_TEST_COMPLETE\n'
