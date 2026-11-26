#!/usr/bin/env bash
# Two sandbox homes, real fm-on and remote job worker, simulated SSH boundary.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-remote-job-lib.sh
. "$ROOT/bin/fm-remote-job-lib.sh"

fixture=$(fm_test_tmproot fm-boston-relay)
code="$fixture/code"
vm="$fixture/vm-build"
ops="$fixture/ops"
request="$fixture/request.md"
result_one="$fixture/result-one.md"
result_two="$fixture/result-two.md"
corr=a0123456789bcdef
head=1111111111111111111111111111111111111111
base=2222222222222222222222222222222222222222
request_path="data/boston-batch-relay/inbox/request-$corr.md"
queue=state/.wake-queue
export FM_REMOTE_JOB_STATE_ROOT="$fixture/jobs" FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux
export FM_BOSTON_TEST_ENTRYPOINT="$code/bin/fm-remote-entrypoint.sh"
export FM_SSH_BIN="$fixture/fake-ssh"

cleanup() {
  if [ -f "$FM_REMOTE_JOB_STATE_ROOT/worker.pid" ]; then
    fm_remote_job_stop_worker_tree "$(cat "$FM_REMOTE_JOB_STATE_ROOT/worker.pid")" || true
  fi
  fm_test_cleanup
}
trap cleanup EXIT

mkdir -p "$code/bin" "$vm/config" "$vm/data" "$vm/state" "$ops/config" "$ops/data" "$ops/state"
for tool in fm-boston-batch-relay.py fm-boston-batch-receive.sh fm-on.sh \
  fm-remote-entrypoint.sh fm-remote-job-lib.sh fm-remote-job-worker.sh \
  fm-secondmate-registry-lib.sh fm-wake-lib.sh fm-path-lib.sh; do
  cp "$ROOT/bin/$tool" "$code/bin/"
done
printf 'fixture\n' > "$code/AGENTS.md"
git -C "$code" init -q
git -C "$code" add AGENTS.md bin
# The remote worker builds its own PATH with fixture bin first.
ln -s "$(command -v python3)" "$code/bin/python3"

cat > "$FM_SSH_BIN" <<'SH'
#!/usr/bin/env bash
while [ "$1" = -o ]; do shift 2; done
[ "$1" = -- ] || exit 90
shift
case "$1" in ops-host|vm-host) ;; *) exit 91 ;; esac
[ "$2" = fm-remote-entrypoint.sh ] || exit 92
shift 2
case "${FM_BOSTON_TEST_LINK:-up}" in
  down) exit 255 ;;
  drop-receipt) "$FM_BOSTON_TEST_ENTRYPOINT" "$@" || exit "$?"; exit 255 ;;
  up) exec "$FM_BOSTON_TEST_ENTRYPOINT" "$@" ;;
esac
SH
chmod +x "$FM_SSH_BIN"

config() {
  printf '%s\n- %s - Boston (host: %s; root: %s; home: %s; scope: Boston; projects: none; added 2026-11-26)\n' \
    "$2" "$3" "$4" "$code" "$5" > "$1/config/boston-batch-relay"
}
# Preserve the existing shape, distinct rows, and a shell-shaped suite string.
# The transport must never execute the text even in an authenticated request.
# shellcheck disable=SC2016
printf -v row_one -- '- https://github.com/example/widget/pull/7 head %s base %s | make test $(touch %s) | from widget-7' \
  "$head" "$base" "$fixture/suite-executed"
printf -v row_two -- '- https://github.com/example/gadget/pull/3 head %s | make all | from gadget-3' "$base"
printf '%s\n\n%s\n%s\n' '# Boston test requests from vm-build-mate (report PASS/FAIL with head)' \
  "$row_one" "$row_two" > "$request"
result_header='# Boston test results for vm-build-mate'
printf '%s\n\n%s | PASS\nCounts: 24 passed, 1 skipped\n' "$result_header" "$row_one" > "$result_one"
# shellcheck disable=SC2016
printf '%s\n\n%s | INFRA\nEvidence: setup failed $(touch %s)\n' "$result_header" "$row_two" \
  "$fixture/evidence-executed" > "$result_two"

digest_input() {
  python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'
}
result_one_name="result-$corr-$(printf '%s' "$row_one" | digest_input)"
result_two_name="result-$corr-$(printf '%s' "$row_two" | digest_input)"
result_inbox=data/boston-batch-relay/inbox
result_outbox=data/boston-batch-relay/outbox

relay() {
  local home=$1
  shift
  FM_HOME="$home" python3 "$code/bin/fm-boston-batch-relay.py" "$@"
}

wire() {
  local home=$1 peer=$2 kind=$3 id=$4 file=$5 digest
  digest=${6-$(digest_input < "$file")}
  FM_HOME="$home" "$code/bin/fm-on.sh" --stdin "$peer" fm-boston-batch-receive.sh \
    "$kind" "$id" "$digest" < "$file"
}

reject() {
  if "$@" > "$fixture/refused.out" 2> "$fixture/refused.err"; then
    fail "unexpected success for $1"
  fi
}

test_default_local_vm_work() {
  printf 'working: owning VM test slot admitted widget-7\n' > "$vm/state/widget-7.status"
  reject relay "$vm" send "$corr" "$request"
  assert_grep 'Boston peer route is disabled' "$fixture/refused.err" "sender did not require opt-in"
  assert_absent "$vm/data/boston-batch-relay" "default VM work staged a Boston request"
  assert_absent "$ops/$request_path" "default VM work reached Boston"
  assert_absent "$ops/$queue" "default VM work woke Boston"
  pass "default owning-VM work stays local with no Boston route configured"
}

test_round_trip() {
  local prior_worker request_staged="$vm/data/boston-batch-relay/outbox/request-$corr.md"
  local request_sent="${request_staged%.md}.sent"
  config "$vm" vm-build-mate ops ops-host "$ops"
  config "$ops" ops vm-build-mate vm-host "$vm"
  FM_BOSTON_TEST_LINK=down reject relay "$vm" send "$corr" "$request"
  cmp "$request" "$request_staged"
  assert_absent "$request_sent" "disconnected request recorded as confirmed"
  assert_absent "$ops/$request_path" "disconnected request reached Ops"
  assert_absent "$ops/$queue" "disconnected request woke Ops"

  # The recipient stored its receipt, but the wake queue was unreadable.
  # Restart the fixture worker and retry without supplying the original file.
  mkdir "$ops/$queue"
  reject relay "$vm" retry
  cmp "$request" "$ops/$request_path"
  assert_absent "$request_sent" "request without a wake recorded as confirmed"
  rmdir "$ops/$queue"
  prior_worker=$(cat "$FM_REMOTE_JOB_STATE_ROOT/worker.pid")
  fm_remote_job_stop_worker_tree "$prior_worker" || true
  relay "$vm" retry
  assert_equals delivered "$(cat "$request_sent")" "request retry not confirmed"
  assert_not_equals "$prior_worker" "$(cat "$FM_REMOTE_JOB_STATE_ROOT/worker.pid")" "worker did not restart"
  wire "$vm" ops request "$corr" "$request"
  assert_equals 1 "$(wc -l < "$ops/$queue" | tr -d ' ')" "duplicate request wakes"
  assert_grep "check: Boston batch request $corr at $request_path" "$ops/$queue" "missing Ops check wake"

  FM_BOSTON_TEST_LINK=drop-receipt reject relay "$ops" send "$corr" "$result_two"
  cmp "$result_two" "$vm/$result_inbox/$result_two_name.md"
  assert_absent "$vm/$result_inbox/$result_one_name.md" "unfinished case gained a receipt"
  assert_absent "$ops/$result_outbox/$result_two_name.sent" "lost reply recorded as confirmed"
  assert_equals 1 "$(wc -l < "$vm/$queue" | tr -d ' ')" "infrastructure result waited for the batch"
  assert_grep "check: Boston batch result $corr at $result_inbox/$result_two_name.md" "$vm/$queue" "missing first case wake"

  relay "$ops" send "$corr" "$result_one"
  cmp "$result_one" "$vm/$result_inbox/$result_one_name.md"
  assert_present "$ops/$result_outbox/$result_one_name.sent" "later case blocked by the unconfirmed case"
  sed -n '2p' "$vm/$queue" > "$fixture/second-wake"
  assert_grep "check: Boston batch result $corr at $result_inbox/$result_one_name.md" "$fixture/second-wake" "missing second case wake"

  relay "$ops" retry
  FM_BOSTON_TEST_LINK=down relay "$ops" retry
  assert_present "$ops/$result_outbox/$result_two_name.sent" "reply retry not confirmed"
  assert_equals 2 "$(wc -l < "$vm/$queue" | tr -d ' ')" "duplicate result wakes"
  assert_absent "$fixture/suite-executed" "suite text executed"
  assert_absent "$fixture/evidence-executed" "evidence text executed"
  pass "out-of-order case results arrive independently and replay after a lost acknowledgement"
}

test_receiver_validation() {
  local bad=a0999999999bcdef digest receipt mock_bin="$fixture/mock-parser"
  digest=$(digest_input < "$request")
  reject wire "$vm" ops --help "$bad" "$request" "$digest"
  assert_grep 'invalid batch kind' "$fixture/refused.err" "receiver accepted a parser option as a kind"
  reject wire "$vm" ops request --help "$request" "$digest"
  assert_grep 'invalid correlation' "$fixture/refused.err" "receiver accepted a parser option as a correlation"
  reject wire "$vm" ops request "$bad" "$request" --help
  assert_grep 'invalid digest' "$fixture/refused.err" "receiver accepted a parser option as a digest"
  reject wire "$vm" ops request "$bad" "$request" ''
  assert_grep 'invalid digest' "$fixture/refused.err" "receiver accepted an empty digest"
  FM_HOME="$ops" reject "$code/bin/fm-boston-batch-receive.sh" request "$bad"
  assert_grep 'Boston receiver: usage:' "$fixture/refused.err" "receiver accepted too few arguments"

  mkdir "$mock_bin"
  cat > "$mock_bin/python3" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$FM_BOSTON_TEST_RECEIPT"
SH
  chmod +x "$mock_bin/python3"
  for receipt in '' $'usage: parser\nexit status 0' "$request_path" "data/boston-batch-relay/inbox/request-$bad.md"; do
    FM_HOME="$ops" PATH="$mock_bin:$PATH" FM_BOSTON_TEST_RECEIPT="$receipt" \
      reject "$code/bin/fm-boston-batch-receive.sh" request "$bad" "$digest" < "$request"
    assert_grep 'invalid receipt' "$fixture/refused.err" "receiver accepted invalid parser output"
  done
  assert_absent "$ops/data/boston-batch-relay/inbox/request-$bad.md" "invalid receiver input stored a receipt"
  assert_equals 1 "$(wc -l < "$ops/$queue" | tr -d ' ')" "invalid receiver input recorded a wake"
  pass "native receiver requires valid arguments and a correlated receipt before waking Ops"
}

test_rejections() {
  local invalid="$fixture/invalid.md" bad=a0999999999bcdef digest different
  printf 'working: Boston batch data/batch.md\n' > "$vm/state/ordinary.status"
  FM_HOME="$vm" reject "$code/bin/fm-on.sh" ops fm-remote-entrypoint.sh
  assert_grep 'no safe secondmate registry' "$fixture/refused.err" "Boston record grants an ordinary route"
  config "$vm" vm-build-mate ops ops-host "$vm"
  reject wire "$vm" ops request "$bad" "$request"
  assert_grep 'wrong role' "$fixture/refused.err" "misrouted wire did not reach role check"
  config "$vm" vm-build-mate ops ops-host "$ops"
  assert_absent "$vm/data/boston-batch-relay/inbox/request-$bad.md" "misrouted request stored by VM Build"

  mv "$ops/config/boston-batch-relay" "$ops/config/disabled"
  reject wire "$vm" ops request "$bad" "$request"
  assert_grep 'Boston peer route is disabled' "$fixture/refused.err" "recipient did not require opt-in"
  mv "$ops/config/disabled" "$ops/config/boston-batch-relay"

  printf '%s\n%s\n%s\n' '# Boston test requests from vm-build-mate (report PASS/FAIL with head)' \
    "$row_one" '- malformed second row' > "$invalid"
  reject wire "$vm" ops request "$bad" "$invalid"
  assert_grep 'invalid Boston row' "$fixture/refused.err" "invalid row was not rejected"
  python3 -c 'print("x" * 65537, end="")' > "$invalid"
  reject wire "$vm" ops request "$bad" "$invalid"
  assert_grep 'batch must be 1 to 65536 bytes' "$fixture/refused.err" "oversized batch was accepted"
  digest=$(digest_input < "$request")
  sed '$d' "$request" > "$invalid"
  reject wire "$vm" ops request "$bad" "$invalid" "$digest"
  assert_grep 'digest mismatch' "$fixture/refused.err" "a truncated batch with a valid prefix was accepted"
  assert_absent "$ops/data/boston-batch-relay/inbox/request-$bad.md" "invalid request stored by Ops"
  sed 's/make all/make other/' "$request" > "$invalid"
  reject wire "$vm" ops request "$corr" "$invalid"
  assert_grep 'conflicting Boston record' "$fixture/refused.err" "duplicate id with different bytes was accepted"
  cmp "$request" "$ops/$request_path"

  for different in 's@/pull/7@/pull/9@' "s/$head/$base/" "s/base $base/base $head/" 's/make test/make other/' 's/from widget-7/from other/'; do
    sed "$different" "$result_one" > "$invalid"
    reject wire "$ops" vm-build-mate result "$corr" "$invalid"
    assert_grep 'result row is absent from the correlated request' "$fixture/refused.err" "modified case row was accepted"
  done
  sed 's/ | PASS$/ | PENDING/' "$result_one" > "$invalid"
  reject wire "$ops" vm-build-mate result "$corr" "$invalid"
  assert_grep 'result needs PASS, FAIL or INFRA' "$fixture/refused.err" "a nonterminal result was accepted"
  printf '%s\n%s | PASS\n%s | FAIL\n' "$result_header" "$row_one" "$row_two" > "$invalid"
  reject wire "$ops" vm-build-mate result "$corr" "$invalid"
  assert_grep 'one row and optional Evidence and Counts' "$fixture/refused.err" "multi-case result was accepted"
  sed 's/ | PASS$/ | FAIL/' "$result_one" > "$invalid"
  reject wire "$ops" vm-build-mate result "$corr" "$invalid"
  assert_grep 'conflicting Boston record' "$fixture/refused.err" "terminal outcome was overwritten"
  sed 's/24 passed/25 passed/' "$result_one" > "$invalid"
  reject relay "$ops" send "$corr" "$invalid"
  assert_grep 'conflicting Boston record' "$fixture/refused.err" "terminal counts were overwritten"

  reject wire "$ops" vm-build-mate result "$bad" "$result_one"
  assert_grep 'no matching Boston request' "$fixture/refused.err" "uncorrelated result was accepted"
  assert_equals 2 "$(find "$vm/$result_inbox" -name 'result-*.md' | wc -l | tr -d ' ')" "extra result receipt"
  cmp "$result_one" "$vm/$result_inbox/$result_one_name.md"
  cmp "$result_two" "$vm/$result_inbox/$result_two_name.md"
  assert_equals 1 "$(wc -l < "$ops/$queue" | tr -d ' ')" "unexpected Ops wake"
  assert_equals 2 "$(wc -l < "$vm/$queue" | tr -d ' ')" "unexpected VM Build wake"
  assert_equals 'working: Boston batch data/batch.md' "$(cat "$vm/state/ordinary.status")" "ordinary status changed"
  assert_equals 'working: owning VM test slot admitted widget-7' "$(cat "$vm/state/widget-7.status")" "owning-VM status changed"
  pass "a sibling route cannot carry other commands, and malformed or mismatched batches leave no receipt"
}

fm_test_run test_default_local_vm_work test_round_trip test_receiver_validation test_rejections
