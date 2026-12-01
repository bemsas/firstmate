#!/usr/bin/env bash
# Check the focused reply fixture's Bash capability at the test runner boundary.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RUNNER="$ROOT/bin/fm-test-run.sh"

test_remote_reply_resume_requires_nul_mapfile() {
  local dir real_bash out
  dir=$(fm_test_tmproot resume-bash)
  mkdir -p "$dir/bin"
  real_bash=$(command -v bash)
  cat > "$dir/bin/bash" <<SH
#!$real_bash
if [ "\${1-}" = -c ]; then
  mapfile() { return 2; }
  export -f mapfile
fi
if [ "\${1##*/}" = fm-remote-reply-resume.test.sh ]; then
  printf 'fixture started without NUL mapfile\n' >&2
  exit 1
fi
exec "$real_bash" "\$@"
SH
  chmod +x "$dir/bin/bash"
  if out=$(PATH="$dir/bin:$PATH" "$RUNNER" tests/fm-remote-reply-resume.test.sh 2>&1); then
    fail "runner accepted a Bash without mapfile -d"
  fi
  assert_contains "$out" "fm-remote-reply-resume.test.sh requires Bash 4.4 or newer on PATH" \
    "runner did not explain the resume fixture's Bash requirement"
  pass "runner refuses an interpreter without NUL mapfile before launching the resume fixture"
}

fm_test_run test_remote_reply_resume_requires_nul_mapfile
