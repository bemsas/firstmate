#!/usr/bin/env bash
# fm-fleet-status.sh - generate the live fleet status file from native sources.
#
# Usage:
#   fm-fleet-status.sh generate            collect now and replace the file
#   fm-fleet-status.sh generate --if-due   the same, unless this 30-minute slot
#                                          already has a file (the timer's form)
#   fm-fleet-status.sh -h|--help
#
# Output: data/fleet-status.md under FM_HOME (FM_DATA_OVERRIDE honoured),
# replaced atomically with mode 0600. When data/nerve-centre-input/ is a real
# directory, the same report is first staged there as fleet-status.json (schema
# fm-fleet-status.v1). Nothing is sent anywhere. No manager or parent status
# message is a source.
#
# Sources and the fields each one supplies:
#   VM lanes           bin/fm-fleet-snapshot.sh --json: tasks[].current_state.state
#                      and .endpoint.exists for this home; for each registered
#                      second mate secondmate_current.records[] id, host,
#                      freshness, provenance, counts.endpoints and
#                      endpoints[].{state,endpoint.exists}. "Working" means a
#                      task whose current state is working AND whose endpoint is
#                      present. Topology and hosts come from data/secondmates.md
#                      through that snapshot.
#   Open captain calls the same snapshot: backlog.records[] captain holds with
#                      captain_actionable (hold_bucket live) for this home, other
#                      buckets counted; decisions_open[] captain-hold rows for
#                      each second mate. bin/fm-captain-hold.sh owns the holds.
#                      Only owner, task id, repo, age, and reading time appear.
#   GitHub merges      gh-axi api search/issues, one bounded query per GitHub
#                      origin of the code root and of each data/projects.md
#                      project with its own clone under projects/: total_count,
#                      incomplete_results, number, pull_request.merged_at.
#   Production health  data/nerve-centre-input/monitor.json (nn-monitor/v1),
#                      the existing read-only collector's output: source_at,
#                      stale_after_seconds, targets[].{id,project,status,
#                      checked_at} and an "HTTP nnn" reason. This command never
#                      probes a site.
#   Quota              quota-axi --json --no-credential-refresh on this host,
#                      accepted by bin/fm-quota-axi-lib.sh's snapshot check:
#                      generatedAt, provider, accountKey, state.{status,stale,
#                      refreshedAt,reused}, effectiveAvailability[], windows[].
#
# Snapshot reuse: a cached state/fleet-snapshot.json for this home no older than
# FM_FLEET_STATUS_SNAPSHOT_MAX_AGE is used as is; otherwise the native snapshot
# runs once; when that fails, an older valid cache is used and labelled STALE.
# This command never writes that cache.
#
# States: every section is OK, PARTIAL, STALE, or UNAVAILABLE and carries its
# source, as-of time, and errors. A value that could not be read prints as
# "unknown" and an incomplete total as "at least N"; neither becomes zero. A
# failing source never removes another section. A file that is unwritable fails
# the command; an unavailable source does not.
#
# Privacy: only ids, enumerated states, counts, times, percentages, repository
# names, and pull request numbers are published. Titles, hold reasons, task
# detail, command error text, and any value failing its shape check are dropped.
#
# Overlap and restart: state/.fleet-status.lock is held without waiting, so a
# second run reports that it skipped and exits 0. The kernel releases the lock
# when a run dies; the next run removes that run's temporary file.
#
# Exit status: 0 written or skipped; 1 an output could not be written (a failed
# feed staging still writes the Markdown, which says so); 2 usage.
#
# Bounds (seconds unless noted), all overridable:
#   FM_FLEET_STATUS_SNAPSHOT_MAX_AGE    900
#   FM_FLEET_STATUS_SNAPSHOT_TIMEOUT    600
#   FM_FLEET_STATUS_HOME_MAX_AGE        1800
#   FM_FLEET_STATUS_QUOTA_TIMEOUT       90
#   FM_FLEET_STATUS_QUOTA_MAX_AGE       900
#   FM_FLEET_STATUS_GH_TIMEOUT          30  per repository
#   FM_FLEET_STATUS_GH_BUDGET           180 for all repositories
#   FM_FLEET_STATUS_MERGE_WINDOW_HOURS  24  hours
# Source overrides (tests and non-default layouts):
#   FM_FLEET_STATUS_SNAPSHOT_CACHE  cached snapshot path
#   FM_FLEET_STATUS_SNAPSHOT_BIN    snapshot command
#   FM_FLEET_STATUS_MONITOR         monitor snapshot path
#   FM_FLEET_STATUS_NOW             fixed ISO 8601 clock
#
# The 30-minute schedule is bin/fm-fleet-status-schedule.sh.
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
FM_HOME=${FM_HOME:-${FM_ROOT_OVERRIDE:-$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd -P)}}

case "${1:-}" in
  -h|--help)
    awk 'NR == 1 { next } !/^#/ { exit } { sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"
    exit 0
    ;;
esac

for tool in python3 jq; do
  command -v "$tool" >/dev/null 2>&1 || { printf 'error: fm-fleet-status.sh requires %s\n' "$tool" >&2; exit 1; }
done

export FM_HOME
exec python3 -B "$SCRIPT_DIR/fm-fleet-status.py" "$@"
