#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
adapter="$root/bin/fm-procevent-remote-reply.sh"
scratch=$(mktemp -d)
result="$scratch/result"
export FM_HOME="$scratch" FM_STATE_OVERRIDE="$scratch/state"
mkdir "$FM_STATE_OVERRIDE"
trap 'rm -f -- "$result"; rmdir -- "$FM_STATE_OVERRIDE" "$scratch"' EXIT
printf '1..1\n'
printf 'schema=fm-remote-delta.v1\nstatus=continuity-broken\n\n' > "$result"
if ! bash "$adapter" terminal "$result"; then
  printf 'not ok - continuity-break control was rejected\n' >&2
  exit 2
fi
printf 'schema=fm-remote-delta.v1\nstatus=delta\n\nworking: fictional result\n' > "$result"
if [ "$(bash "$adapter" classify "$result")" != delta ]; then
  printf 'not ok - native fixture did not classify as a delta\n' >&2
  exit 2
fi
code=0
bash "$adapter" terminal "$result" || code=$?
case "$code" in
  0) printf 'not ok - a recoverable delta was treated as terminal\n' >&2; exit 1 ;;
  1) printf 'ok - a recoverable delta keeps its registration\nFM_TEST_COMPLETE\n' ;;
  *) printf 'not ok - terminal predicate failed unexpectedly\n' >&2; exit 2 ;;
esac
