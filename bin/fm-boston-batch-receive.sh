#!/usr/bin/env bash
# Receive one Boston request or case result over fm-on.sh --stdin.
# Usage: fm-boston-batch-receive.sh <request|result> <correlation> <sha256>
# The relay validates all bytes and publishes an immutable receipt before the
# native check wake points at it. The queue lock spans wake and marker writes.
# Retrying a partial publication reuses the receipt and any still-queued wake.
set -euo pipefail

die() { printf 'Boston receiver: %s\n' "$1" >&2; exit 2; }

[ "$#" -eq 3 ] || die 'usage: fm-boston-batch-receive.sh <request|result> <correlation> <sha256>'
case "$1" in
  request|result) ;;
  *) die 'invalid batch kind' ;;
esac
HEX='[0123456789abcdef]'
[[ $2 =~ ^${HEX}{16}$ ]] || die 'invalid correlation'
[[ $3 =~ ^${HEX}{64}$ ]] || die 'invalid digest'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RECEIPT=$(python3 "$SCRIPT_DIR/fm-boston-batch-relay.py" receive -- "$@")
RECEIPT_PATTERN="^data/boston-batch-relay/inbox/$1-$2"
if [ "$1" = result ]; then
  RECEIPT_PATTERN+="-${HEX}{64}"
fi
RECEIPT_PATTERN+="\.md$"
[[ $RECEIPT =~ $RECEIPT_PATTERN ]] && [ -f "$FM_HOME/$RECEIPT" ] && [ ! -L "$FM_HOME/$RECEIPT" ] \
  || die 'invalid receipt from Boston parser'
KEY="boston-batch:${RECEIPT##*/}"
MARKER="$FM_HOME/$RECEIPT.woken"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK"
trap 'fm_lock_release "$FM_WAKE_QUEUE_LOCK"' EXIT
if [ ! -d "$MARKER" ] || [ -L "$MARKER" ]; then
  queued=0
  fm_wake_queue_has_key_locked check "$KEY" || queued=$?
  case "$queued" in
    0) ;;
    1) fm_wake_append_locked check "$KEY" "check: Boston batch $1 $2 at $RECEIPT" ;;
    *) exit 1 ;;
  esac
  mkdir "$MARKER"
fi
printf 'received: %s\n' "$RECEIPT"
