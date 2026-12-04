#!/usr/bin/env bash
# Behavior tests for bin/fm-macro-mirror.sh: the one-way push of the Macro
# export into Macro tasks.
#
# Every push goes to a loopback stand-in for Macro's HTTP API that records each
# request (method, path, body, and whether the key header matched) and never to
# Macro itself. The suite proves that the default dry run sends nothing, that a
# push creates and then updates tasks through the stored id mapping, that a
# repeat run sends nothing, that a missing key stops before anything is sent,
# that the key is redacted from error output and written nowhere, and that an
# item from a project outside the allowlist never reaches the API.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MIRROR="$ROOT/bin/fm-macro-mirror.sh"
AXI="$ROOT/bin/fm-tasks-axi.sh"
HOLD="$ROOT/bin/fm-captain-hold.sh"
TMP_ROOT=$(fm_test_tmproot fm-macro-mirror)
SECRET_KEY="mak_TESTsecret0123456789abcdef"
STATUS_PATH=/properties/entities/DOCUMENT
IN_PROGRESS=00000001-0000-0000-0002-000000000002
IN_REVIEW=00000001-0000-0000-0002-000000000003
COMPLETED=00000001-0000-0000-0002-000000000004

# The developer shell may pin any of these; each case states its own layout.
unset TASKS_AXI_FILE TASKS_AXI_BACKEND FM_HOME FM_ROOT_OVERRIDE \
  FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE \
  FM_MACRO_API_BASE MACRO_API_KEY

# The loopback Macro stand-in. EXPECT_KEY is the key it accepts; a file named
# `fail` beside the log makes every request answer 500 with the received key
# echoed in the body, as a misbehaving server might; `fail_prefix` holding a
# number N does the same after N filler bytes, so the key can straddle any
# display limit; `fail_get` makes only the body read answer 500.
cat > "$TMP_ROOT/stub.py" <<'PY'
import http.server, json, os, re, sys, threading
port_file, log = sys.argv[1], sys.argv[2]
fail_flag = os.path.join(os.path.dirname(log), 'fail')
prefix_flag = os.path.join(os.path.dirname(log), 'fail_prefix')
get_flag = os.path.join(os.path.dirname(log), 'fail_get')
bodies, counter, lock = {}, [0], threading.Lock()
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, code, value):
        data = json.dumps(value).encode()
        self.send_response(code); self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data))); self.end_headers(); self.wfile.write(data)
    def handle_any(self):
        length = int(self.headers.get('Content-Length') or 0)
        raw = self.rfile.read(length) if length else b''
        key = self.headers.get('x-macro-user-api-key')
        with lock, open(log, 'a') as fh:
            fh.write(json.dumps({'method': self.command, 'path': self.path,
                                 'key_ok': key == os.environ['EXPECT_KEY'],
                                 'body': json.loads(raw) if raw else None}) + '\n')
        if os.path.exists(fail_flag):
            return self.reply(500, {'error': 'rejected key %s' % key})
        if os.path.exists(prefix_flag):
            return self.reply(500, {'error': 'x' * int(open(prefix_flag).read()) + str(key)})
        if os.path.exists(get_flag) and self.command == 'GET':
            return self.reply(500, {'error': 'body read unavailable'})
        if key != os.environ['EXPECT_KEY']:
            return self.reply(401, {'error': 'unauthorized'})
        body = json.loads(raw) if raw else None
        # Independent oracle: macro-inc/macro at ee29d2da6127fb1b04fdf05b3478db5faae24737,
        # packages/sdk/generated/storage/types.gen.ts (CreateTaskRequest,
        # EditDocumentServiceArgs, WriteDocumentMarkdownRequest),
        # packages/sdk/generated/properties/types.gen.ts (SetEntityPropertyRequest,
        # SetPropertyValue), packages/sdk/src/utils/client.ts (x-macro-user-api-key),
        # and packages/sdk/src/entities/tasks/task.ts (five status option ids).
        def exact(value, keys): return isinstance(value, dict) and set(value) == set(keys)
        json_type = self.headers.get_content_type() == 'application/json'
        create = self.command == 'POST' and self.path == '/documents/create_task'
        rename = self.command == 'PATCH' and re.fullmatch(r'/documents/[A-Za-z0-9-]+', self.path)
        read_body = self.command == 'GET' and re.fullmatch(r'/documents/[A-Za-z0-9-]+/markdown', self.path)
        write_body = self.command == 'PUT' and re.fullmatch(r'/documents/[A-Za-z0-9-]+/markdown', self.path)
        status = self.command == 'PUT' and re.fullmatch(r'/properties/entities/DOCUMENT/[A-Za-z0-9-]+/00000001-0000-0000-0000-000000000002', self.path)
        status_ids = {'00000001-0000-0000-0002-00000000000%d' % n for n in range(1, 6)}
        if create and (not json_type or not exact(body, ['taskName', 'markdown']) or not isinstance(body['taskName'], str) or not body['taskName'] or not isinstance(body['markdown'], str)):
            return self.reply(400, {'error': 'invalid CreateTaskRequest'})
        if rename and (not json_type or not exact(body, ['documentName']) or not isinstance(body['documentName'], str)):
            return self.reply(400, {'error': 'invalid EditDocumentServiceArgs'})
        if write_body and (not json_type or not exact(body, ['expectedRevision', 'markdown']) or not isinstance(body['expectedRevision'], str) or not isinstance(body['markdown'], str)):
            return self.reply(400, {'error': 'invalid WriteDocumentMarkdownRequest'})
        if status and (not json_type or not exact(body, ['value']) or not exact(body['value'], ['type', 'option_id']) or body['value']['type'] != 'select_option' or body['value']['option_id'] not in status_ids):
            return self.reply(400, {'error': 'invalid SetEntityPropertyRequest'})
        if not (create or rename or read_body or write_body or status):
            return self.reply(404, {'error': 'no route'})
        if create:
            with lock:
                counter[0] += 1
                doc = 'task-%d' % counter[0]
                bodies[doc] = body['markdown']
            return self.reply(200, {'documentId': doc, 'documentMetadata': {}, 'initialSnapshot': ''})
        m = re.fullmatch(r'/documents/([A-Za-z0-9-]+)/markdown', self.path)
        if m and self.command == 'GET':
            return self.reply(200, {'markdown': bodies.get(m.group(1), ''), 'revision': 'rev-1'})
        if m and self.command == 'PUT':
            if body.get('expectedRevision') != 'rev-1':
                return self.reply(409, {'error': 'stale'})
            bodies[m.group(1)] = body['markdown']
            return self.reply(200, {})
        if rename:
            return self.reply(200, {})
        if status:
            return self.reply(200, {})
        self.reply(404, {'error': 'no route'})
    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = handle_any
server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
open(port_file, 'w').write(str(server.server_address[1]))
threading.Timer(float(os.environ.get('LIFETIME', '120')), server.shutdown).start()
server.serve_forever()
PY

STUB_PID=''
STUB_DIR=''
stub_start() {  # <dir>
  local dir=$1 i
  mkdir -p "$dir"
  : > "$dir/requests.jsonl"
  rm -f "$dir/port" "$dir/fail" "$dir/fail_prefix" "$dir/fail_get"
  EXPECT_KEY="$SECRET_KEY" python3 "$TMP_ROOT/stub.py" "$dir/port" "$dir/requests.jsonl" &
  STUB_PID=$!
  STUB_DIR=$dir
  for i in $(seq 1 100); do [ -s "$dir/port" ] && break; sleep 0.05; done
  [ -s "$dir/port" ] || fail "Macro stand-in did not start"
}
stub_stop() { [ -z "$STUB_PID" ] || { kill "$STUB_PID" 2>/dev/null; wait "$STUB_PID" 2>/dev/null; STUB_PID=''; }; }
trap 'stub_stop; fm_test_cleanup' EXIT

requests() { jq -s length "$STUB_DIR/requests.jsonl"; }

make_home() {  # <name> [with-key]; prints the home directory
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/data" "$home/state" "$home/config"
  printf '  alpha  # allowed project\n' > "$home/config/macro-mirror"
  [ "${2:-}" != with-key ] || printf 'OTHER=1\nMACRO_API_KEY="%s"\n' "$SECRET_KEY" > "$home/.env"
  printf '%s\n' "$home"
}

# A saved export: alpha is allowlisted, beta is not but is present anyway.
write_export() {  # <file> [<al-flight state>] [<al-flight title>]
  jq -n --arg state "${2:-in_flight}" --arg title "${3:-alpha in flight}" '{
    schema: "fm-macro-export.v1",
    projects: ["alpha"],
    items: [
      {id:"al-queued", title:"alpha queued", project:"alpha", state:"queued", hold:null},
      {id:"al-flight", title:$title, project:"alpha", state:$state, hold:null},
      {id:"al-call", title:"alpha captain call", project:"alpha", state:"held",
       hold:{kind:"captain", question:"Which database? (a) postgres\n(b) sqlite", until:null, captain:true}},
      {id:"al-done", title:"alpha done", project:"alpha", state:"done", hold:null},
      {id:"be-secret", title:"beta confidential", project:"beta", state:"held",
       hold:{kind:"captain", question:"beta client question", until:null, captain:true}}
    ]}' > "$1"
}

mirror() {  # <home> <args...>
  local home=$1
  shift
  FM_HOME="$home" FM_MACRO_API_BASE="http://127.0.0.1:$(cat "$STUB_DIR/port")" bash "$MIRROR" "$@"
}

test_dry_run_sends_nothing() {
  local home out rc
  home=$(make_home dry with-key)
  write_export "$home/export.json"
  stub_start "$TMP_ROOT/dry-stub"
  out=$(mirror "$home" --input "$home/export.json")
  rc=$?
  expect_code 0 "$rc" "default dry run"
  assert_contains "$out" "create al-call [in_review] alpha captain call" "planned captain call"
  assert_contains "$out" "create al-done [completed] alpha done" "planned done item"
  assert_contains "$out" "4 create, 0 update, 0 unchanged, 1 not allowlisted; nothing sent" "dry-run summary"
  assert_equals 0 "$(requests)" "a dry run must send nothing"
  [ ! -e "$home/state/macro-mirror" ] || fail "a dry run must write no mapping"
  stub_stop
  pass "the default dry run prints planned creates and sends nothing"
}

test_missing_key_pushes_nothing() {
  local home err rc
  home=$(make_home nokey)
  write_export "$home/export.json"
  stub_start "$TMP_ROOT/nokey-stub"
  err=$(mirror "$home" --push --input "$home/export.json" 2>&1 >/dev/null)
  rc=$?
  expect_code 3 "$rc" "push without a key"
  assert_contains "$err" "Macro key not configured" "missing-key message"
  assert_equals 0 "$(requests)" "a push without a key must send nothing"
  [ ! -e "$home/state/macro-mirror/tasks.json" ] || fail "a push without a key must write no mapping"
  printf 'MACRO_API_KEY=\n' > "$home/.env"
  err=$(MACRO_API_KEY="$SECRET_KEY" mirror "$home" --push --input "$home/export.json" 2>&1 >/dev/null)
  rc=$?
  expect_code 3 "$rc" "push with an empty .env key and a process-environment key"
  assert_equals 0 "$(requests)" "the key must come only from .env"
  stub_stop
  pass "a push with no key in .env says Macro key not configured and sends nothing"
}

test_create_then_idempotent_repeat() {
  local home out rc log
  home=$(make_home create with-key)
  write_export "$home/export.json"
  stub_start "$TMP_ROOT/create-stub"
  out=$(mirror "$home" --push --input "$home/export.json")
  rc=$?
  expect_code 0 "$rc" "first push"
  assert_contains "$out" "push: 4 create, 0 update, 0 unchanged, 1 not allowlisted, 0 failed" "first push summary"
  log=$(cat "$STUB_DIR/requests.jsonl")
  assert_equals 4 "$(jq -s '[.[] | select(.method == "POST" and .path == "/documents/create_task")] | length' <<<"$log")" \
    "one create per allowlisted item"
  assert_equals true "$(jq -s 'all(.key_ok)' <<<"$log")" "every request must carry the key header"
  assert_equals 'alpha captain call' \
    "$(jq -rs '.[] | select(.body.taskName? == "alpha captain call") | .body.taskName' <<<"$log")" "task name"
  assert_contains "$(jq -rs '.[] | select(.body.taskName? == "alpha captain call") | .body.markdown' <<<"$log")" \
    $'Which database? (a) postgres\n(b) sqlite' "the hold question must be in the task body"
  assert_equals "$IN_PROGRESS $IN_REVIEW $COMPLETED" \
    "$(jq -rs '[.[] | select(.method == "PUT" and (.path | startswith("'"$STATUS_PATH"'"))) | .body.value.option_id] | join(" ")' <<<"$log")" \
    "status set for each item that does not start as not_started"
  assert_equals 'al-queued al-flight al-call al-done' \
    "$(jq -r '.tasks | keys_unsorted | join(" ")' "$home/state/macro-mirror/tasks.json")" "mapped item ids"
  assert_equals 'task-3' "$(jq -r '.tasks["al-call"].macro_id' "$home/state/macro-mirror/tasks.json")" "stored Macro id"

  : > "$STUB_DIR/requests.jsonl"
  out=$(mirror "$home" --push --input "$home/export.json")
  rc=$?
  expect_code 0 "$rc" "repeat push"
  assert_contains "$out" "push: 0 create, 0 update, 4 unchanged, 1 not allowlisted, 0 failed" "repeat summary"
  assert_equals 0 "$(requests)" "a repeat push with nothing changed must send nothing"
  stub_stop
  pass "a push creates one task per item, stores the id mapping, and a repeat sends nothing"
}

test_held_push_lock_refuses_before_mapping_or_request() {
  local home err rc
  home=$(make_home held-lock with-key)
  write_export "$home/export.json"
  mkdir -p "$home/state/macro-mirror/push.lock"
  stub_start "$TMP_ROOT/held-lock-stub"
  err=$(mirror "$home" --push --input "$home/export.json" 2>&1 >/dev/null)
  rc=$?
  expect_code 1 "$rc" "push while another process holds the lock"
  assert_contains "$err" "another push holds" "held-lock refusal"
  assert_equals 0 "$(requests)" "a rejected concurrent push must send nothing"
  [ ! -e "$home/state/macro-mirror/tasks.json" ] || fail "a rejected concurrent push must not write mapping state"
  [ -d "$home/state/macro-mirror/push.lock" ] || fail "the mirror removed a lock it did not acquire"
  stub_stop
  pass "a held push lock blocks mapping work and API requests"
}

test_update_changed_item_only() {
  local home out rc log
  home=$(make_home update with-key)
  write_export "$home/export.json"
  stub_start "$TMP_ROOT/update-stub"
  mirror "$home" --push --input "$home/export.json" >/dev/null || fail "seed push failed"
  write_export "$home/export.json" "done" "alpha in flight, renamed"
  : > "$STUB_DIR/requests.jsonl"
  out=$(mirror "$home" --input "$home/export.json")
  assert_contains "$out" "update al-flight -> task-2 [completed] alpha in flight, renamed" "planned update"
  assert_equals 0 "$(requests)" "the dry run before the update must send nothing"
  out=$(mirror "$home" --push --input "$home/export.json")
  rc=$?
  expect_code 0 "$rc" "update push"
  assert_contains "$out" "push: 0 create, 1 update, 3 unchanged, 1 not allowlisted, 0 failed" "update summary"
  log=$(cat "$STUB_DIR/requests.jsonl")
  assert_equals 'PATCH /documents/task-2|GET /documents/task-2/markdown|PUT /documents/task-2/markdown|PUT '"$STATUS_PATH"'/task-2/00000001-0000-0000-0000-000000000002' \
    "$(jq -rs 'map("\(.method) \(.path)") | join("|")' <<<"$log")" "update calls"
  assert_equals 'alpha in flight, renamed' "$(jq -rs '.[0].body.documentName' <<<"$log")" "new name"
  assert_equals rev-1 "$(jq -rs '.[2].body.expectedRevision' <<<"$log")" "body written at the read revision"
  assert_equals "$COMPLETED" "$(jq -rs '.[3].body.value.option_id' <<<"$log")" "new status"
  assert_not_contains "$log" "DELETE" "the mirror must never delete"
  : > "$STUB_DIR/requests.jsonl"
  mirror "$home" --push --input "$home/export.json" >/dev/null || fail "repeat after update failed"
  assert_equals 0 "$(requests)" "a repeat after an update must send nothing"
  stub_stop
  pass "a changed item is updated in place through its stored id and nothing else is sent"
}

test_key_redacted_and_never_written() {
  local home err rc
  home=$(make_home redact with-key)
  write_export "$home/export.json"
  stub_start "$TMP_ROOT/redact-stub"
  : > "$STUB_DIR/fail"
  err=$(mirror "$home" --push --input "$home/export.json" 2>&1 >/dev/null)
  rc=$?
  expect_code 1 "$rc" "push against a failing server"
  assert_contains "$err" "create al-queued failed: HTTP 500" "the failure must be reported"
  assert_contains "$err" "[redacted]" "the echoed key must be replaced"
  assert_not_contains "$err" "$SECRET_KEY" "the key leaked into error output"
  assert_not_contains "$err" "TESTsecret" "part of the key leaked into error output"
  if grep -rlF "$SECRET_KEY" "$home" --exclude=.env >/dev/null 2>&1; then
    fail "the key was written under the home: $(grep -rlF "$SECRET_KEY" "$home" --exclude=.env)"
  fi
  [ ! -e "$home/state/macro-mirror/tasks.json" ] \
    || assert_equals '{}' "$(jq -c .tasks "$home/state/macro-mirror/tasks.json")" "a failed create must map nothing"
  stub_stop
  pass "the key is redacted from error output and written nowhere"
}

test_key_redacted_across_display_limit() {
  local home err n
  home=$(make_home redact-limit with-key)
  write_export "$home/export.json"
  stub_start "$TMP_ROOT/redact-limit-stub"
  # The error line keeps a bounded slice of the response; place the echoed key
  # at every offset around that bound so no cut can leave a partial key behind.
  for n in $(seq 270 305); do
    printf '%s' "$n" > "$STUB_DIR/fail_prefix"
    err=$(mirror "$home" --push --input "$home/export.json" 2>&1 >/dev/null)
    assert_contains "$err" "create al-queued failed: HTTP 500" "the failure must be reported (prefix $n)"
    assert_not_contains "$err" "mak_" "part of the key leaked at prefix $n"
    assert_not_contains "$err" "TESTsec" "part of the key leaked at prefix $n"
  done
  stub_stop
  pass "an echoed key is redacted even when the display limit would cut it"
}

test_failed_update_is_retried() {
  local home out log
  home=$(make_home retry-update with-key)
  write_export "$home/export.json"
  stub_start "$TMP_ROOT/retry-update-stub"
  mirror "$home" --push --input "$home/export.json" >/dev/null || fail "seed push failed"
  write_export "$home/export.json" in_flight "alpha renamed once"
  : > "$STUB_DIR/fail_get"
  mirror "$home" --push --input "$home/export.json" >/dev/null 2>&1 && fail "a push whose body read fails must report failure"
  unlink "$STUB_DIR/fail_get"
  # The rename reached Macro before the failure; going back to the original
  # title must still be sent, or Macro would keep the half-applied name.
  write_export "$home/export.json"
  out=$(mirror "$home" --input "$home/export.json")
  assert_contains "$out" "update al-flight -> task-2 [in_progress] alpha in flight" "a half-applied update must be planned again"
  : > "$STUB_DIR/requests.jsonl"
  mirror "$home" --push --input "$home/export.json" >/dev/null || fail "retry push failed"
  log=$(cat "$STUB_DIR/requests.jsonl")
  assert_equals 'alpha in flight' "$(jq -rs '[.[] | select(.method == "PATCH")][0].body.documentName' <<<"$log")" \
    "the retry must restore the name"
  : > "$STUB_DIR/requests.jsonl"
  mirror "$home" --push --input "$home/export.json" >/dev/null || fail "repeat after retry failed"
  assert_equals 0 "$(requests)" "a repeat after a completed retry must send nothing"
  stub_stop
  pass "an update that fails part way is sent again on the next push"
}

test_exported_key_variable_not_inherited() {
  local home real fakebin
  home=$(make_home inherit with-key)
  write_export "$home/export.json"
  real=$(command -v curl) || fail "curl not found"
  fakebin="$TMP_ROOT/inherit-bin"
  mkdir -p "$fakebin"
  # The probe script must expand KEY and "$@" itself, so they stay literal here.
  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "${KEY-unset}" >> %q\nexec %q "$@"\n' \
    "$fakebin/seen" "$real" > "$fakebin/curl"
  chmod +x "$fakebin/curl"
  stub_start "$TMP_ROOT/inherit-stub"
  KEY=caller-value PATH="$fakebin:$PATH" mirror "$home" --push --input "$home/export.json" >/dev/null \
    || fail "push with an exported KEY failed"
  [ -s "$fakebin/seen" ] || fail "the curl probe never ran"
  assert_not_contains "$(cat "$fakebin/seen")" "$SECRET_KEY" "the key reached a child environment"
  stub_stop
  pass "the key never reaches a child environment even when the caller exported KEY"
}

test_excluded_project_never_sent() {
  local home out log
  home=$(make_home exclude with-key)
  write_export "$home/export.json"
  stub_start "$TMP_ROOT/exclude-stub"
  out=$(mirror "$home" --input "$home/export.json")
  assert_not_contains "$out" "be-secret" "a dry run printed an excluded item"
  assert_not_contains "$out" "beta" "a dry run printed an excluded project"
  mirror "$home" --push --input "$home/export.json" >/dev/null || fail "push failed"
  log=$(cat "$STUB_DIR/requests.jsonl")
  assert_not_contains "$log" "beta" "an excluded project reached the API"
  assert_not_contains "$log" "be-secret" "an excluded item reached the API"
  assert_equals null "$(jq -c '.tasks["be-secret"]' "$home/state/macro-mirror/tasks.json")" "an excluded item was mapped"
  stub_stop
  pass "an item from a project outside the allowlist never reaches the API"
}

test_missing_allowlist_blocks_handmade_input() {
  local home out
  home=$(make_home missing-allowlist with-key)
  rm "$home/config/macro-mirror"
  write_export "$home/export.json"
  stub_start "$TMP_ROOT/missing-allowlist-stub"
  out=$(mirror "$home" --input "$home/export.json")
  assert_not_contains "$out" "alpha" "dry run printed a project absent from config"
  assert_contains "$out" "0 create, 0 update, 0 unchanged, 5 not allowlisted" "empty config summary"
  mirror "$home" --push --input "$home/export.json" >/dev/null || fail "empty-config push failed"
  assert_equals 0 "$(requests)" "an empty config allowlist must send nothing"
  stub_stop
  pass "a hand-made export cannot bypass a missing config allowlist"
}

test_stand_in_rejects_wrong_create_shape() {
  local home code
  home=$(make_home wrong-shape with-key)
  stub_start "$TMP_ROOT/wrong-shape-stub"
  code=$(python3 - "$STUB_DIR/port" "$SECRET_KEY" <<'PY'
import http.client, json, sys
c = http.client.HTTPConnection('127.0.0.1', int(open(sys.argv[1]).read()))
c.request('POST', '/documents/create_task', json.dumps({'name':'wrong field','markdown':''}),
          {'Content-Type':'application/json','x-macro-user-api-key':sys.argv[2]})
r = c.getresponse(); r.read(); print(r.status)
PY
)
  assert_equals 400 "$code" "the published CreateTaskRequest contract rejects name in place of taskName"
  stub_stop
  pass "the Macro contract stand-in rejects a plausible wrong payload"
}

test_excluded_project_through_export() {
  local home log
  home=$(make_home through-export with-key)
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  FM_HOME="$home" bash "$AXI" add al-one "alpha one" --repo alpha >/dev/null || fail "seed al-one"
  FM_HOME="$home" bash "$AXI" add be-secret "beta confidential" --repo beta >/dev/null || fail "seed be-secret"
  FM_HOME="$home" bash "$HOLD" hold be-secret --reason "beta client question" >/dev/null || fail "hold be-secret"
  printf 'alpha\n' > "$home/config/macro-mirror"
  stub_start "$TMP_ROOT/through-export-stub"
  mirror "$home" --push >/dev/null || fail "push from the live export failed"
  log=$(cat "$STUB_DIR/requests.jsonl")
  assert_contains "$log" "alpha one" "the allowlisted item must be pushed"
  assert_not_contains "$log" "beta" "an excluded project reached the API through the export"
  stub_stop
  pass "a push from the live export sends only allowlisted projects"
}

test_refuses_plain_http_remote() {
  local home err rc
  home=$(make_home plain-http with-key)
  write_export "$home/export.json"
  err=$(FM_HOME="$home" FM_MACRO_API_BASE="http://example.invalid" bash "$MIRROR" --push \
    --input "$home/export.json" 2>&1 >/dev/null)
  rc=$?
  expect_code 2 "$rc" "plain http to a remote host"
  assert_contains "$err" "refusing other endpoints" "plain-http refusal"
  assert_not_contains "$err" "$SECRET_KEY" "the key leaked into the refusal"
  pass "a push refuses plain http to a non-loopback host"
}

test_refuses_non_macro_https_before_reading_key() {
  local home err rc base
  home=$(make_home attacker with-key)
  write_export "$home/export.json"
  stub_start "$TMP_ROOT/attacker-stub"
  for base in \
    "https://attacker.example" \
    "https://gateway.macro.com.attacker.example" \
    "https://gateway.macro.com@attacker.example" \
    "https://gateway.macro.com:444/collect" \
    "https://gateway.macro.com/collect" \
    "https://gateway.macro.com/dss?x=1" \
    "https://127.0.0.1.attacker.example:$(cat "$STUB_DIR/port")"; do
    err=$(FM_HOME="$home" FM_MACRO_API_BASE="$base" bash "$MIRROR" --push \
      --input "$home/export.json" 2>&1 >/dev/null)
    rc=$?
    expect_code 2 "$rc" "untrusted API base $base"
    assert_contains "$err" "refusing other endpoints" "untrusted-endpoint refusal"
    assert_not_contains "$err" "$SECRET_KEY" "the key leaked into the refusal"
    assert_not_contains "$err" "Macro key not configured" "endpoint validation must precede key lookup"
  done
  assert_equals 0 "$(requests)" "untrusted hosts must be rejected before any request"
  stub_stop
  pass "untrusted API hosts are refused before reading the key or sending a request"
}

command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found; Macro stand-in cases not run"; fm_test_run test_refuses_plain_http_remote; exit 0; }

if command -v tasks-axi >/dev/null 2>&1; then
  fm_test_run test_dry_run_sends_nothing test_missing_key_pushes_nothing \
    test_create_then_idempotent_repeat test_held_push_lock_refuses_before_mapping_or_request test_update_changed_item_only \
    test_key_redacted_and_never_written test_key_redacted_across_display_limit \
    test_failed_update_is_retried test_exported_key_variable_not_inherited \
    test_excluded_project_never_sent \
    test_missing_allowlist_blocks_handmade_input test_stand_in_rejects_wrong_create_shape \
    test_excluded_project_through_export test_refuses_plain_http_remote \
    test_refuses_non_macro_https_before_reading_key
else
  echo "skip: tasks-axi not found; live-export case not run"
  fm_test_run test_dry_run_sends_nothing test_missing_key_pushes_nothing \
    test_create_then_idempotent_repeat test_held_push_lock_refuses_before_mapping_or_request test_update_changed_item_only \
    test_key_redacted_and_never_written test_key_redacted_across_display_limit \
    test_failed_update_is_retried test_exported_key_variable_not_inherited \
    test_excluded_project_never_sent test_missing_allowlist_blocks_handmade_input \
    test_stand_in_rejects_wrong_create_shape \
    test_refuses_plain_http_remote test_refuses_non_macro_https_before_reading_key
fi
