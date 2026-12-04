#!/usr/bin/env bash
# fm-macro-export.sh - print this home's backlog and open captain holds as one
# JSON document for an external view, limited to allowlisted projects.
#
# Usage: fm-macro-export.sh
#        fm-macro-export.sh --help
#
# The allowlist is the local, gitignored `config/macro-mirror` file under the
# effective config directory (FM_CONFIG_OVERRIDE, else $FM_HOME/config, else the
# code root's config/). It names one project per line, matched exactly against
# a backlog row's repo. Blank lines and text after `#` are ignored, and
# surrounding whitespace is trimmed. Nothing is exported by default: a project
# that is not listed is never exported, a row with no repo is never exported,
# and a missing or empty file exports nothing without reading the backlog.
#
# Output (stdout, one JSON object):
#   {"schema":"fm-macro-export.v1",
#    "projects":[<allowlisted project>...],
#    "items":[{"id","title","project","state","hold"}...]}
# Items keep the backlog's order. `state` is one of queued, in_flight, held,
# or done; a held row that is not done reports held. `hold` is null unless the
# row is held, and is then {"kind","question","until","captain"}: `question`
# is the decoded hold reason verbatim, which is where a captain hold records
# its question and options; `until` is the hold deferral date or null;
# `captain` is true only when bin/fm-captain-hold.sh `open` confirms the row is
# an open captain call.
#
# Reads go through bin/fm-tasks-axi.sh `list` and bin/fm-captain-hold.sh
# `open`, never the backlog file itself. The script makes no network calls and
# writes no file.
#
# Exit status: 0 with the document printed; 1 when the backlog or a hold could
# not be read, with nothing printed on stdout; 2 for a usage error or an
# unreadable allowlist.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
ALLOWLIST="$CONFIG/macro-mirror"
SCHEMA=fm-macro-export.v1

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

fail() {  # <exit-code> <message>
  printf 'fm-macro-export: %s\n' "$2" >&2
  exit "$1"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  '') ;;
  *) fail 2 "unknown argument: $1 (see --help)" ;;
esac
[ "$#" -le 1 ] || fail 2 "unexpected arguments (see --help)"

command -v jq >/dev/null 2>&1 || fail 2 "jq is required"

PROJECTS=()
if [ -e "$ALLOWLIST" ]; then
  [ -f "$ALLOWLIST" ] && [ -r "$ALLOWLIST" ] || fail 2 "cannot read $ALLOWLIST"
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [ -n "$line" ] && PROJECTS+=("$line")
  done < "$ALLOWLIST"
fi

projects_json=$(printf '%s\n' "${PROJECTS[@]+"${PROJECTS[@]}"}" | jq -R . | jq -sc 'map(select(. != "")) | unique')

if [ "$projects_json" = "[]" ]; then
  jq -n --arg schema "$SCHEMA" '{schema:$schema,projects:[],items:[]}'
  exit 0
fi

listing=$(bash "$SCRIPT_DIR/fm-tasks-axi.sh" list --fields held,hold_kind,hold_reason,hold_until 2>&1) \
  || fail 1 "backlog read failed: $(printf '%s\n' "$listing" | sed -n '1p')"

# tasks-axi prints TOON: a `count: N` line, then either a `tasks: 0 ...` line
# or a `tasks[N]{fields}:` header followed by one indented row per task.
# Quoted fields use JSON string syntax; the decoded hold reason relies on that.
rows=$(printf '%s\n' "$listing" | perl -MJSON::PP -e '
  use strict;
  use warnings;
  binmode STDIN, ":encoding(UTF-8)";
  binmode STDOUT, ":encoding(UTF-8)";
  my $json = JSON::PP->new->allow_nonref->canonical;
  my ($count, @names, $in, @rows);
  while (my $line = <STDIN>) {
    chomp $line;
    if ($line =~ /^count: (\d+)$/) { $count = $1; next }
    if ($line =~ /^tasks\[(\d+)\]\{([^}]*)\}:$/) { @names = split /,/, $2; $in = 1; next }
    if ($in && $line =~ /^  (.*)$/) {
      my @fields = $1 =~ /\G("(?:[^"\\]|\\.)*"|[^,]*)(?:,|$)/g;
      pop @fields if @fields > @names && $fields[-1] eq "";
      die "row has " . scalar(@fields) . " fields, header has " . scalar(@names) . "\n"
        unless @fields == @names;
      my %row;
      @row{@names} = map { /^"/ ? $json->decode($_) : $_ } @fields;
      push @rows, \%row;
      next;
    }
    $in = 0;
  }
  die "no count line in the backlog listing\n" unless defined $count;
  die "listing count $count does not match " . scalar(@rows) . " rows\n" unless $count == @rows;
  print $json->encode($_), "\n" for @rows;
') || fail 1 "could not parse the backlog listing"

items=()
while IFS= read -r row; do
  [ -n "$row" ] || continue
  printf '%s' "$row" | jq -e --argjson allow "$projects_json" \
    '.repo as $r | $allow | index($r) != null' >/dev/null || continue
  captain=false
  if [ "$(printf '%s' "$row" | jq -r '.held')" = yes ] \
     && [ "$(printf '%s' "$row" | jq -r '.state')" != "done" ]; then
    id=$(printf '%s' "$row" | jq -r '.id')
    bash "$SCRIPT_DIR/fm-captain-hold.sh" open "$id" >/dev/null 2>&1
    case $? in
      0) captain=true ;;
      1) captain=false ;;
      *) fail 1 "could not establish whether $id is an open captain hold" ;;
    esac
  fi
  items+=("$(printf '%s' "$row" | jq -c --argjson captain "$captain" '
    def nodash: if . == "-" or . == "" or . == null then null else . end;
    (.held == "yes" and .state != "done") as $held
    | {id, title, project:.repo,
       state:(if $held then "held" else .state end),
       hold:(if $held then
               {kind:(.hold_kind | nodash), question:(.hold_reason | nodash),
                until:(.hold_until | nodash), captain:$captain}
             else null end)}')")
done <<< "$rows"

printf '%s\n' "${items[@]+"${items[@]}"}" \
  | jq -s --arg schema "$SCHEMA" --argjson projects "$projects_json" \
      '{schema:$schema, projects:$projects, items:map(select(. != null))}'
