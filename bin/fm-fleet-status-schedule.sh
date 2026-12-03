#!/usr/bin/env bash
# fm-fleet-status-schedule.sh - systemd user timer templates for the 30-minute
# fleet status.
#
# Usage:
#   fm-fleet-status-schedule.sh print-service
#   fm-fleet-status-schedule.sh print-timer
#   fm-fleet-status-schedule.sh install --unit-dir <absolute-dir>
#   fm-fleet-status-schedule.sh status --unit-dir <absolute-dir>
#   fm-fleet-status-schedule.sh uninstall --unit-dir <absolute-dir>
#
# print-service and print-timer write one unit to stdout.
# install writes fm-fleet-status.service and fm-fleet-status.timer into
# --unit-dir and does not enable, start, or reload anything; it never calls
# systemctl. Repeating it replaces the same two files. status reports whether
# each file matches what install would write now. uninstall deletes only those
# two files and stops nothing.
# A real systemd unit directory (the user's or the system's) is refused unless
# FM_FLEET_STATUS_SCHEDULE_ALLOW_USER_UNIT=1. Firstmate sets that only when
# installing after the change has landed.
#
# The timer fires at minute 00 and 30. Persistent=true runs one missed slot after
# downtime, and the service uses `generate --if-due`, so a restart or catch-up
# never regenerates a finished slot. systemd does not start a second instance of
# an active oneshot service, and the generator's own lock covers manual runs.
# The service start bound is 18 minutes, below the 30-minute period.
#
# The unit pins FM_HOME and PATH; nothing sources a shell profile or a
# credential file. PATH is the caller's PATH, or
# FM_FLEET_STATUS_SCHEDULE_PATH; a required tool that does not resolve on it is
# refused and nothing is written.
set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
FM_ROOT=${FM_ROOT_OVERRIDE:-$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd -P)}
FM_HOME=${FM_HOME:-$FM_ROOT}
SERVICE=fm-fleet-status.service
TIMER=fm-fleet-status.timer
REQUIRED_TOOLS="bash python3 jq git gh-axi quota-axi"

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() {
  awk 'NR == 1 { next } !/^#/ { exit } { sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}" >&2
  exit 2
}

# systemd splits and expands unit values, so only plain absolute paths pass.
require_plain() {  # <label> <value>
  case "$2" in
    /*) ;;
    *) die "$1 must be absolute: $2" ;;
  esac
  case "$2" in
    *[[:space:]\"\'\\%\$]*) die "$1 has a character a systemd unit cannot carry: $2" ;;
  esac
}

render_service() {
  local path tool entry
  path=${FM_FLEET_STATUS_SCHEDULE_PATH:-$PATH}
  local -a entries kept=()
  IFS=':' read -r -a entries <<< "$path"
  for entry in "${entries[@]}"; do
    case "$entry" in
      ''|[!/]*|*[[:space:]\"\'\\%\$]*) continue ;;
    esac
    kept+=("$entry")
  done
  [ "${#kept[@]}" -gt 0 ] || die "schedule PATH has no usable absolute directory"
  path=$(IFS=':'; printf '%s' "${kept[*]}")
  for tool in $REQUIRED_TOOLS; do
    PATH="$path" command -v "$tool" >/dev/null 2>&1 \
      || die "schedule PATH does not resolve $tool"
  done
  require_plain FM_HOME "$FM_HOME"
  require_plain FM_ROOT "$FM_ROOT"
  [ -d "$FM_HOME" ] || die "FM_HOME is not a directory: $FM_HOME"
  cat <<EOF
[Unit]
Description=Generate the Firstmate fleet status file

[Service]
Type=oneshot
Environment=FM_HOME=$FM_HOME
Environment=PATH=$path
ExecStart=$FM_ROOT/bin/fm-fleet-status.sh generate --if-due
TimeoutStartSec=18min
Nice=10
IOSchedulingClass=idle
EOF
}

render_timer() {
  cat <<EOF
[Unit]
Description=Generate the Firstmate fleet status every 30 minutes

[Timer]
OnCalendar=*-*-* *:00/30:00
AccuracySec=30s
Persistent=true
Unit=$SERVICE

[Install]
WantedBy=timers.target
EOF
}

resolve_unit_dir() {  # <dir>
  local dir=$1 real config
  require_plain --unit-dir "$dir"
  [ -d "$dir" ] || die "unit directory does not exist: $dir"
  real=$(CDPATH='' cd -- "$dir" && pwd -P)
  if [ "${FM_FLEET_STATUS_SCHEDULE_ALLOW_USER_UNIT:-0}" != 1 ]; then
    for config in "${HOME:-/nonexistent}/.config" "${XDG_CONFIG_HOME:-}" "${HOME:-/nonexistent}/.local/share" \
      "${XDG_DATA_HOME:-}" "${XDG_RUNTIME_DIR:-}" /etc /run /usr /lib; do
      [ -n "$config" ] || continue
      config=$(CDPATH='' cd -- "$config" 2>/dev/null && pwd -P) || continue
      case "$real/" in
        "$config/systemd/"*) die "refusing the real systemd unit directory: $dir" ;;
      esac
    done
  fi
  printf '%s\n' "$real"
}

write_unit() {  # <destination> <content>
  local tmp
  [ ! -L "$1" ] || die "refusing to replace a symlinked unit: $1"
  tmp=$(mktemp "$1.XXXXXX")
  printf '%s\n' "$2" > "$tmp"
  chmod 0644 "$tmp"
  mv -f -- "$tmp" "$1"
}

[ "$#" -ge 1 ] || usage
command=$1
shift
case "$command" in
  -h|--help) usage ;;
  print-service) [ "$#" -eq 0 ] || usage; render_service ;;
  print-timer) [ "$#" -eq 0 ] || usage; render_timer ;;
  install|status|uninstall)
    [ "$#" -eq 2 ] && [ "$1" = --unit-dir ] || usage
    unit_dir=$(resolve_unit_dir "$2")
    case "$command" in
      install)
        service_text=$(render_service)
        timer_text=$(render_timer)
        write_unit "$unit_dir/$SERVICE" "$service_text"
        write_unit "$unit_dir/$TIMER" "$timer_text"
        printf 'installed (not enabled): %s %s\n' "$unit_dir/$SERVICE" "$unit_dir/$TIMER"
        ;;
      status)
        service_text=$(render_service)
        timer_text=$(render_timer)
        rc=0
        for pair in "$SERVICE" "$TIMER"; do
          want=$timer_text
          [ "$pair" != "$SERVICE" ] || want=$service_text
          if [ ! -f "$unit_dir/$pair" ]; then
            printf '%s: absent\n' "$pair"; rc=1
          elif [ "$(cat "$unit_dir/$pair")" = "$want" ]; then
            printf '%s: current\n' "$pair"
          else
            printf '%s: differs\n' "$pair"; rc=1
          fi
        done
        exit "$rc"
        ;;
      uninstall)
        rm -f -- "$unit_dir/$SERVICE" "$unit_dir/$TIMER"
        printf 'removed: %s %s\n' "$unit_dir/$SERVICE" "$unit_dir/$TIMER"
        ;;
    esac
    ;;
  *) usage ;;
esac
