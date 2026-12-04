#!/usr/bin/env bash
# Credentialed, token-spending guard for Claude's background-task exit picker.
# Opt in with FM_CLAUDE_EXIT_PICKER_LIVE=1; FM_CLAUDE_EXIT_PICKER_MODEL picks the
# model (default haiku). One turn starts a background shell in a private tmux
# server. The guard then types /exit and answers the picker through the same
# readers and key plane bin/fm-control.sh uses on relaunch: the picker must be
# named, its "Move to background and exit" option found by its text, the
# selection moved onto it with Down, and Enter there must end Claude while the
# background shell keeps running.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_live_gate opt-in FM_CLAUDE_EXIT_PICKER_LIVE claude tmux
VERSION="Claude Code $(claude --version 2>/dev/null)"
MODEL=${FM_CLAUDE_EXIT_PICKER_MODEL:-haiku}
REAL_TMUX=$(command -v tmux)
fail() { printf 'not ok - %s: %s\n' "$VERSION" "$1" >&2; exit 1; }
TMP_ROOT=$(fm_test_tmproot fm-claude-exit-picker-live)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
SOCKET="$TMP_ROOT/tmux.sock"
case "$SOCKET" in "$PWD"/*) SOCKET=${SOCKET#"$PWD"/} ;; esac
cleanup() {
  local pid
  pid=$(cat "$TMP_ROOT/wt/bg.pid" 2>/dev/null || true)
  case "$pid" in ''|*[!0-9]*) ;; *) kill "$pid" 2>/dev/null || true ;; esac
  "$REAL_TMUX" -S "$SOCKET" kill-server >/dev/null 2>&1 || true
  fm_test_cleanup
}
trap cleanup EXIT
# shellcheck source=bin/fm-backend.sh
. "$ROOT/bin/fm-backend.sh"
# shellcheck source=bin/fm-composer-lib.sh
. "$ROOT/bin/fm-composer-lib.sh"

PROJ="$TMP_ROOT/project"
WT="$TMP_ROOT/wt"
fm_git_worktree "$PROJ" "$WT" exit-picker-live
"$ROOT/bin/fm-claude-trust.sh" "$WT" "$PROJ" >/dev/null || fail 'could not pre-register workspace trust'
cat > "$WT/bg.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" > bg.pid
exec sleep 900
SH
mkdir -p "$TMP_ROOT/bin"
printf '#!/bin/sh\nexec "%s" -S "%s" "$@"\n' "$REAL_TMUX" "$SOCKET" > "$TMP_ROOT/bin/tmux"
chmod +x "$TMP_ROOT/bin/tmux"
export PATH="$TMP_ROOT/bin:$PATH"
TARGET=picker:fm-picker
"$REAL_TMUX" -S "$SOCKET" new-session -d -s picker -n fm-picker -x 120 -y 40 -c "$WT" \
  "env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT -u CLAUDE_CODE_SESSION_ID claude --model '$MODEL' --allowedTools Bash --strict-mcp-config --mcp-config '{\"mcpServers\":{}}'; exec /bin/bash --noprofile --norc" \
  || fail 'could not start the private tmux pane'
screen() { fm_backend_visible_capture tmux "$TARGET" 2>/dev/null; }
wait_for() {  # <description> <command...>
  local what=$1 i
  shift
  for i in $(seq 1 240); do
    "$@" && return 0
    sleep 0.5
  done
  fail "timed out waiting for $what; screen: $(screen)"
}
composer_empty() { [ "$(fm_backend_composer_state tmux "$TARGET" 2>/dev/null)" = empty ]; }
picker_named() { [ "$(fm_composer_blocking_dialog "$(screen)")" = "$FM_COMPOSER_EXIT_PICKER_DIALOG" ]; }
offset_is() { [ "$(fm_composer_exit_picker_background_offset "$(screen)")" = "$1" ]; }
verdict=
agent_dead() { [ "$(fm_backend_agent_state tmux "$TARGET")" = dead ]; }

wait_for 'the idle composer' composer_empty
verdict=$(fm_backend_send_text_submit tmux "$TARGET" \
  'Run the shell command "bash bg.sh" in the background (run_in_background true), then reply only "ok". Do nothing else.' \
  5 0.5 1.2)
[ "$verdict" = empty ] || fail "the prompt was not submitted (verdict '$verdict'); screen: $(screen)"
wait_for 'the background shell to start' test -s "$WT/bg.pid"
BG_PID=$(cat "$WT/bg.pid")
wait_for 'the turn to end' composer_empty
# The submitting Enter opens the picker, so the submit reports unknown there
# and sends no further Enter; the picker itself is the proof it went through.
fm_backend_send_text_submit tmux "$TARGET" /exit 5 0.5 1.2 >/dev/null \
  || fail "the exit command could not be sent; screen: $(screen)"
wait_for 'the background-task exit picker' picker_named
offset_is 1 || fail "the opened picker should read one row above Move to background and exit, got '$(fm_composer_exit_picker_background_offset "$(screen)")'; screen: $(screen)"
pass "$VERSION: /exit with a background shell running opens the picker, named and read by its option text"
fm_backend_send_key tmux "$TARGET" Down || fail 'Down was not delivered'
wait_for 'the selection to reach Move to background and exit' offset_is 0
picker_named || fail "the moved picker should still be named; screen: $(screen)"
pass "$VERSION: Down moves the selection onto Move to background and exit"
fm_backend_send_key tmux "$TARGET" Enter || fail 'Enter was not delivered'
wait_for 'Claude to exit' agent_dead
kill -0 "$BG_PID" 2>/dev/null || fail 'the background shell did not survive Move to background and exit'
pass "$VERSION: Enter on Move to background and exit ends Claude and keeps its background shell running"
