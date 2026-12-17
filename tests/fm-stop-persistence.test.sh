#!/usr/bin/env bash
# tests/fm-stop-persistence.test.sh - a deliberately stopped secondmate stays
# stopped across a session start and a Herdr server restart.
#
# The gap under test: the session-start liveness sweep runs the remote
# readiness gate in full mode, whose unattended `--fix --automatic` repair
# starts a stopped Herdr server, and Herdr restores and resumes every saved
# pane in that session - a deliberately stopped mate and every finished worker
# beside it. The sweep also relaunched a mate the watcher had parked behind its
# relaunch-bound marker.
#
# The fake host behind a fake ssh models exactly that: a doctor that reports
# the stopped server as fixable, a `--fix` that starts it and resumes every
# saved pane (recorded in remote/resumed), and a `state` verb that reads alive
# only for a resumed pane. A passing run proves nothing was resumed.
#
# The guarantees under test (bin/fm-secondmate-liveness-lib.sh owns the stop
# contract; bin/fm-remote-readiness-lib.sh owns the repair hold):
#   - Session start: a stopped mate is not probed, repaired, or relaunched, and
#     a mate sharing its host gets no automatic repair either.
#   - Session start: a mate parked behind the relaunch-bound marker gets no
#     automatic repair and no relaunch.
#   - Herdr restart: once the server is back and a stopped mate's pane reads
#     missing, the watcher's poll probe still leaves it stopped, and the
#     readiness gate every relaunch passes through never sends `--fix` while a
#     stop is recorded for that host.
#   - Lifting the stop restores the ordinary repair.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
fm_git_identity fmtest fmtest@example.com
command -v perl >/dev/null 2>&1 || { echo "skip: perl not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-stop-persistence)

# make_toolchain <dir>: the stubs bin/fm-bootstrap.sh's network phase needs.
make_toolchain() {
  local fakebin
  fakebin=$(fm_fakebin "$1")
  fm_fake_exit0 "$fakebin" gh gh-axi tmux
  printf '%s\n' "$fakebin"
}

# make_world <name> <id>...: a parent home with one remote herdr secondmate
# per id, all on lab-host, and a fake ssh fronting a host whose Herdr server
# is stopped and whose saved session holds every mate pane plus two finished
# worker panes.
make_world() {
  local name=$1 w fakebin id
  shift
  w="$TMP_ROOT/$name"
  fakebin=$(fm_fakebin "$w")
  mkdir -p "$w/home/state" "$w/home/data" "$w/home/config" "$w/remote"
  touch "$w/home/state/.last-watcher-beat"
  : > "$w/home/data/secondmates.md"
  for id in "$@"; do
    cat > "$w/home/state/$id.meta" <<EOF
window=remote:$id
kind=secondmate
harness=claude
remote_host=lab-host
remote_backend=herdr
remote_herdr_session=fm-remote
remote_target=fm-remote:w1:$id
home=/remote/$id-home
EOF
    printf -- '- %s - Remote mate (host: lab-host; root: /remote/root; home: /remote/%s-home; scope: remote work; projects: alpha; added 2026-01-01)\n' \
      "$id" "$id" >> "$w/home/data/secondmates.md"
    printf '%s\n' "$id" >> "$w/remote/saved-panes"
  done
  printf '%s\n' finished-worker-1 finished-worker-2 >> "$w/remote/saved-panes"
  : > "$w/remote/resumed"
  cat > "$fakebin/ssh" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
[ "${1:-}" = lab-host ] || exit 91
[ "${2:-}" = fm-remote-entrypoint.sh ] || exit 92
fields=$(perl -MMIME::Base64=decode_base64 -e '
  my @args=split(/\0/, decode_base64($ARGV[0]));
  print join("\t", map { defined $_ ? $_ : "" } @args);
' "${6:-}")
IFS=$'\t' read -r -a argv <<EOF
$fields
EOF
remote=${FM_FAKE_REMOTE:?}
printf '%s\n' "${argv[*]}" >> "$remote/ssh.log"
case "${argv[0]}" in
  fm-remote-doctor.sh)
    case " ${argv[*]} " in
      *' --fix '*)
        if [ ! -e "$remote/herdr-running" ]; then
          : > "$remote/herdr-running"
          # Herdr restores the saved session and resumes every agent in it.
          cat "$remote/saved-panes" >> "$remote/resumed"
          printf '%s\n' 'fix herdr-server=applied: started the herdr server for session fm-remote'
        fi
        ;;
    esac
    if [ -e "$remote/herdr-running" ]; then
      printf '%s\n' 'check herdr-server=ok: running'
      exit 0
    fi
    printf '%s\n' 'check herdr-server=fixable: the herdr server for session fm-remote is not running'
    printf '%s\n' 'action: herdr-server: rerun this command with --fix to start it'
    exit 1
    ;;
  fm-remote-secondmate-control.sh)
    case "${argv[1]}" in
      state)
        if [ -e "$remote/herdr-running" ] && grep -Fqx -- "${argv[2]}" "$remote/resumed"; then
          printf 'alive\n'
        else
          printf 'missing\n'
        fi
        exit 0
        ;;
      route)
        printf 'backend=herdr\n'
        exit 0
        ;;
    esac
    exit 1
    ;;
esac
exit 1
SH
  chmod +x "$fakebin/ssh"
  printf '%s\n' "$w"
}

# run_sweep <w>: the session-start network phase, where the liveness sweep runs.
run_sweep() {
  local w=$1 fb
  fb=$(make_toolchain "$w")
  PATH="$fb:$BASE_PATH" FM_HOME="$w/home" FM_DATA_OVERRIDE="$w/home/data" \
    FM_SSH_BIN="$w/fakebin/ssh" FM_FAKE_REMOTE="$w/remote" FM_BACKEND=tmux TMUX='' \
    FM_BOOTSTRAP_NETWORK=only "$ROOT/bin/fm-bootstrap.sh" 2>&1
}

# probe <w> <id> <mode> -> "<status>|<reason>"
probe() {
  local w=$1 id=$2 mode=$3
  # shellcheck disable=SC2016 # positional params expand in the child shell.
  env STATE="$w/home/state" FM_HOME="$w/home" FM_DATA_OVERRIDE="$w/home/data" \
    FM_SSH_BIN="$w/fakebin/ssh" FM_FAKE_REMOTE="$w/remote" PATH="$BASE_PATH" \
    bash -c '
      . "$0/bin/fm-secondmate-liveness-lib.sh"
      fm_secondmate_liveness_probe "$1" "$2" "$3"
      printf "%s|%s\n" "$FM_SM_LIVE_STATUS" "$FM_SM_LIVE_REASON"
    ' "$ROOT" "$w/home/state/$id.meta" "$id" "$mode"
}

# readiness <w> <id> -> "<rc>|<last output>"
readiness() {
  local w=$1 id=$2
  # shellcheck disable=SC2016 # positional params expand in the child shell.
  env STATE="$w/home/state" FM_HOME="$w/home" FM_DATA_OVERRIDE="$w/home/data" \
    FM_SSH_BIN="$w/fakebin/ssh" FM_FAKE_REMOTE="$w/remote" PATH="$BASE_PATH" \
    bash -c '
      . "$0/bin/fm-remote-readiness-lib.sh"
      rc=0
      fm_remote_readiness_ensure "$0/bin" "$1" herdr || rc=$?
      printf "%s|%s\n" "$rc" "$FM_REMOTE_READINESS_OUT"
    ' "$ROOT" "$id"
}

assert_nothing_resumed() {  # <w> <message>
  [ ! -s "$1/remote/resumed" ] || fail "$2: Herdr resumed $(tr '\n' ' ' < "$1/remote/resumed")"
  if grep -q -- '--fix' "$1/remote/ssh.log" 2>/dev/null; then
    fail "$2: automatic repair was sent: $(cat "$1/remote/ssh.log")"
  fi
}

test_session_start_keeps_a_stopped_mate_and_its_host_stopped() {
  local w out
  w=$(make_world sweep-stopped sma smb)
  printf 'stop order\n' > "$w/home/state/.secondmate-stopped-sma"

  out=$(run_sweep "$w")

  assert_nothing_resumed "$w" "a session start over a stopped mate restarted its Herdr server"
  if grep -Eq '^fm-remote-secondmate-control.sh (state|route) sma' "$w/remote/ssh.log" 2>/dev/null; then
    fail "a stopped mate's endpoint was probed: $(cat "$w/remote/ssh.log")"
  fi
  assert_contains "$out" "SECONDMATE_LIVENESS: secondmate sma: skipped: deliberately stopped" \
    "the sweep must report the stopped mate as held"
  assert_contains "$out" "SECONDMATE_LIVENESS: secondmate smb: skipped: remote readiness failed on lab-host" \
    "the mate sharing the stopped mate's host must report its repair as held"
  assert_contains "$out" "automatic repair is held" \
    "the held repair must say why it was not attempted"
  [ ! -e "$w/home/state/.secondmate-relaunch-sma" ] || fail "a stopped mate got a relaunch attempt"
  [ ! -e "$w/home/state/.secondmate-relaunch-smb" ] || fail "a held host's mate got a relaunch attempt"
  pass "session start: a stopped mate and its host's Herdr server stay stopped"
}

test_session_start_keeps_a_home_wide_stop() {
  local w out
  w=$(make_world sweep-stop-all smc)
  printf 'stop all\n' > "$w/home/state/.secondmate-stopped"

  out=$(run_sweep "$w")

  assert_nothing_resumed "$w" "a session start under a home-wide stop restarted Herdr"
  if grep -Eq '^fm-remote-doctor.sh|^fm-remote-secondmate-control.sh (state|route) ' "$w/remote/ssh.log" 2>/dev/null; then
    fail "a home-wide stop still probed or repaired the host: $(cat "$w/remote/ssh.log")"
  fi
  assert_contains "$out" "SECONDMATE_LIVENESS: secondmate smc: skipped: deliberately stopped" \
    "the sweep must report a home-wide stop per mate"
  pass "session start: a home-wide stop holds every mate"
}

test_session_start_honors_the_relaunch_bound_marker() {
  local w out
  w=$(make_world sweep-bound smd)
  printf '1\tmissing\n' > "$w/home/state/.secondmate-relaunch-bound-smd"

  out=$(run_sweep "$w")

  assert_nothing_resumed "$w" "a session start over a parked mate restarted its Herdr server"
  assert_contains "$out" "SECONDMATE_LIVENESS: secondmate smd: skipped: auto-relaunch is parked" \
    "the sweep must report the parked mate instead of relaunching it"
  [ ! -e "$w/home/state/.secondmate-relaunch-smd" ] || fail "a parked mate got a relaunch attempt"
  pass "session start: the watcher's relaunch-bound marker holds the sweep"
}

test_herdr_restart_keeps_a_stopped_mate_stopped() {
  local w out
  w=$(make_world restart sme smf)
  printf 'stop order\n' > "$w/home/state/.secondmate-stopped-sme"
  # Herdr came back by itself (a reboot), and the stopped mate's pane did not.
  : > "$w/remote/herdr-running"

  out=$(probe "$w" sme poll)
  case "$out" in
    'skipped|deliberately stopped'*) : ;;
    *) fail "the watcher's poll probe must leave a stopped mate stopped, got: $out" ;;
  esac
  [ ! -s "$w/remote/ssh.log" ] || fail "a stopped mate's endpoint was probed: $(cat "$w/remote/ssh.log")"

  # The server is down again: the readiness gate every relaunch passes through
  # must not start it while a mate on that host is stopped.
  rm -f "$w/remote/herdr-running"
  out=$(readiness "$w" smf)
  case "$out" in
    '1|'*'automatic repair is held'*) : ;;
    *) fail "the readiness gate must hold its repair for a stopped host, got: $out" ;;
  esac
  assert_nothing_resumed "$w" "a relaunch of the stopped mate's neighbour restarted Herdr"
  pass "Herdr restart: a stopped mate stays stopped and its host gets no automatic restart"
}

test_lifting_the_stop_restores_repair() {
  local w out
  w=$(make_world lifted smg)

  out=$(readiness "$w" smg)
  [ "${out%%|*}" = 0 ] || fail "with no stop recorded the readiness gate must repair the host, got: $out"
  assert_grep 'smg' "$w/remote/resumed" "the ordinary repair path should still start the server"
  pass "no stop recorded: automatic readiness repair is unchanged"
}

test_session_start_keeps_a_stopped_mate_and_its_host_stopped
test_session_start_keeps_a_home_wide_stop
test_session_start_honors_the_relaunch_bound_marker
test_herdr_restart_keeps_a_stopped_mate_stopped
test_lifting_the_stop_restores_repair
