#!/usr/bin/env python3
"""Collector and renderer behind bin/fm-fleet-status.sh.

The shell wrapper's header owns the command line, sources, source-to-field
contract, states, bounds, and delivery contract.
Every source is read independently: one that fails or is old is labelled and
never replaced with a zero.
Only identifiers, enumerated states, counts, timestamps, percentages, and
pull request numbers leave a source; titles, reasons, bodies, command error
text, and any value that fails its shape check are dropped.
"""

from __future__ import annotations

import datetime as dt
import fcntl
import json
import os
import re
import signal
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SCHEMA = "fm-fleet-status.v1"
SLOT_SECONDS = 1800
UTC = dt.timezone.utc

OK, PARTIAL, STALE, UNAVAILABLE = "OK", "PARTIAL", "STALE", "UNAVAILABLE"

NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,119}")
LABEL = re.compile(r"[A-Za-z0-9][A-Za-z0-9 ._-]{0,79}")
WORD = re.compile(r"[a-z][a-z0-9_-]{0,39}")
GITHUB_ORIGIN = re.compile(
    r"(?:https://(?:[^@/\s]+@)?github\.com/|ssh://git@github\.com/|git@github\.com:)"
    r"([A-Za-z0-9][A-Za-z0-9-]{0,38})/([A-Za-z0-9._-]{1,100}?)(?:\.git)?/?"
)
SEARCH_HEAD = re.compile(r"fmfs total=(\d+) incomplete=(true|false)((?: pr=\d+ at=[0-9T:-]+Z)*)")
SEARCH_ROW = re.compile(r"pr=(\d+) at=([0-9T:-]+Z)")
MARKER = re.compile(r"<!-- " + re.escape(SCHEMA) + r" slot=([0-9T:-]+Z) ")

SNAPSHOT_LIMIT = 64 * 1024 * 1024
MONITOR_LIMIT = 256 * 1024
QUOTA_LIMIT = 4 * 1024 * 1024
GITHUB_LIMIT = 256 * 1024
REGISTRY_LIMIT = 512 * 1024
CALL_ROWS = 50
MERGE_ROWS = 5
REPO_ROWS = 60
CLOCK_SKEW = 300


class SourceError(Exception):
    """A source could not be read; the message is safe to publish."""


class Interrupted(BaseException):
    pass


def setting(name: str, default: int, low: int = 1, high: int = 86400) -> int:
    raw = os.environ.get(name, "")
    if not raw:
        return default
    if not raw.isdigit() or not low <= int(raw) <= high:
        raise SystemExit(f"error: {name} must be a whole number from {low} to {high}")
    return int(raw)


def parse_time(value: object) -> float | None:
    if not isinstance(value, str) or len(value) > 40:
        return None
    try:
        parsed = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    if parsed.tzinfo is None:
        return None
    return parsed.timestamp()


def iso(epoch: float | None) -> str | None:
    if epoch is None:
        return None
    return dt.datetime.fromtimestamp(epoch, UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def stamp(value: object) -> str | None:
    return iso(parse_time(value))


def shaped(value: object, pattern: re.Pattern, fallback: str = "(withheld)") -> str:
    return value if isinstance(value, str) and pattern.fullmatch(value) else fallback


def whole(value: object) -> int | None:
    return value if isinstance(value, int) and not isinstance(value, bool) and value >= 0 else None


def number(value: object, low: float, high: float) -> float | None:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not low <= value <= high:
        return None
    return value


def as_dict(value: object) -> dict:
    return value if isinstance(value, dict) else {}


def rows_of(value: object) -> list[dict]:
    return [row for row in value if isinstance(row, dict)] if isinstance(value, list) else []


def read_regular(path: Path, limit: int, what: str) -> bytes:
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    except FileNotFoundError:
        raise SourceError(f"{what} is missing") from None
    except OSError:
        raise SourceError(f"{what} cannot be opened") from None
    with os.fdopen(fd, "rb") as handle:
        if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
            raise SourceError(f"{what} is not a regular file")
        data = handle.read(limit + 1)
    if len(data) > limit:
        raise SourceError(f"{what} exceeds {limit} bytes")
    return data


def load_json(data: bytes, what: str) -> object:
    try:
        return json.loads(data.decode("utf-8"))
    except (UnicodeDecodeError, ValueError, RecursionError):
        raise SourceError(f"{what} is not valid JSON") from None


def stop_group(child: subprocess.Popen) -> None:
    """TERM then KILL the whole group, so no helper of a bounded command outlives its bound."""
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(child.pid, sig)
        except ProcessLookupError:
            pass
        try:
            child.wait(timeout=5)
        except subprocess.TimeoutExpired:
            pass


def run_bounded(argv: list[str], timeout: float, limit: int, what: str, stdin: bytes | None = None) -> bytes:
    """Run one read command with a hard time bound and a captured-size bound."""
    with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as source:
        if stdin is not None:
            source.write(stdin)
            source.seek(0)
        try:
            child = subprocess.Popen(
                argv,
                stdin=source if stdin is not None else subprocess.DEVNULL,
                stdout=out,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
        except OSError:
            raise SourceError(f"{what} could not be started") from None
        try:
            code = child.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            stop_group(child)
            raise SourceError(f"{what} timed out after {int(timeout)}s") from None
        except BaseException:
            stop_group(child)
            raise
        if code != 0:
            raise SourceError(f"{what} exited {code}")
        if os.fstat(out.fileno()).st_size > limit:
            raise SourceError(f"{what} output exceeds {limit} bytes")
        out.seek(0)
        return out.read()


def section(state: str, source: str, as_of: str | None = None, errors: list[str] | None = None, **data) -> dict:
    return {"state": state, "source": source, "as_of": as_of, "errors": errors or [], "data": data}


class Context:
    def __init__(self) -> None:
        def place(name: str, default: Path) -> Path:
            return Path(os.environ.get(name) or default).resolve()

        self.root = place("FM_ROOT_OVERRIDE", Path(__file__).resolve().parent.parent)
        self.home = place("FM_HOME", self.root)
        self.data = place("FM_DATA_OVERRIDE", self.home / "data")
        self.state = place("FM_STATE_OVERRIDE", self.home / "state")
        self.projects = place("FM_PROJECTS_OVERRIDE", self.home / "projects")
        fixed = os.environ.get("FM_FLEET_STATUS_NOW", "")
        self.fixed_now = parse_time(fixed) if fixed else None
        if fixed and self.fixed_now is None:
            raise SystemExit("error: FM_FLEET_STATUS_NOW must be an ISO 8601 time with a zone")
        self.now = self.fixed_now if self.fixed_now is not None else float(int(time.time()))

    def clock(self) -> float:
        return self.fixed_now if self.fixed_now is not None else time.time()


# --- native fleet snapshot ---------------------------------------------------


def valid_snapshot(ctx: Context, raw: bytes, what: str) -> tuple[dict, float]:
    doc = load_json(raw, what)
    if not isinstance(doc, dict) or doc.get("schema") != "fm-fleet-snapshot.v1":
        raise SourceError(f"{what} is not an fm-fleet-snapshot.v1 document")
    home = doc.get("fm_home")
    if not isinstance(home, str) or os.path.realpath(home) != str(ctx.home):
        raise SourceError(f"{what} belongs to a different home")
    generated = parse_time(doc.get("generated"))
    if generated is None or generated > ctx.clock() + CLOCK_SKEW:
        raise SourceError(f"{what} has no usable generation time")
    current = as_dict(doc.get("secondmate_current"))
    if not isinstance(doc.get("tasks"), list) or not isinstance(current.get("records"), list) \
            or not isinstance(as_dict(doc.get("backlog")).get("records"), list):
        raise SourceError(f"{what} is missing required fields")
    return doc, generated


def collect_snapshot(ctx: Context) -> dict:
    """The cached snapshot when current, else one native collection, else the old cache labelled stale."""
    max_age = setting("FM_FLEET_STATUS_SNAPSHOT_MAX_AGE", 900)
    cache = Path(os.environ.get("FM_FLEET_STATUS_SNAPSHOT_CACHE") or ctx.state / "fleet-snapshot.json")
    errors: list[str] = []
    cached = None
    if os.path.lexists(cache):
        try:
            cached = valid_snapshot(ctx, read_regular(cache, SNAPSHOT_LIMIT, "cached snapshot"), "cached snapshot")
        except SourceError as error:
            errors.append(str(error))
    if cached and ctx.now - cached[1] <= max_age:
        return dict(doc=cached[0], generated=cached[1], stale=False, origin="cached snapshot", errors=errors)
    command = os.environ.get("FM_FLEET_STATUS_SNAPSHOT_BIN") or str(ctx.root / "bin/fm-fleet-snapshot.sh")
    try:
        raw = run_bounded([command, "--json"], setting("FM_FLEET_STATUS_SNAPSHOT_TIMEOUT", 600, high=900),
                          SNAPSHOT_LIMIT, "fm-fleet-snapshot.sh")
        doc, generated = valid_snapshot(ctx, raw, "fm-fleet-snapshot.sh output")
        if ctx.clock() - generated <= max_age:
            return dict(doc=doc, generated=generated, stale=False, origin="fm-fleet-snapshot.sh --json",
                        errors=errors)
        errors.append(f"fm-fleet-snapshot.sh output is older than {max_age}s")
        if not cached or generated >= cached[1]:
            cached = (doc, generated)
    except SourceError as error:
        errors.append(str(error))
    if cached:
        errors.append(f"newest snapshot is older than {max_age}s")
        return dict(doc=cached[0], generated=cached[1], stale=True, origin="old snapshot", errors=errors)
    return dict(doc=None, generated=None, stale=False, origin="none", errors=errors)


def reason_category(value: object) -> str | None:
    """Keep the fixed phrase of a snapshot reason and drop ids, paths, and detail after it."""
    if not isinstance(value, str) or not value:
        return None
    head = ": ".join(value.split(": ")[:2]) if value.startswith("structured home state invalid: ") \
        else value.split(": ")[0]
    return shaped(head, re.compile(r"[A-Za-z][A-Za-z ,;'-]{0,159}"), "reason withheld")


def home_view(ctx: Context, snapshot: dict, record: dict) -> dict:
    """One second mate's lanes and captain calls, or an explicit unavailable row."""
    view = {
        "id": shaped(record.get("id"), NAME),
        "host": "local" if record.get("host") in (None, "") else shaped(record.get("host"), NAME),
        "state": UNAVAILABLE,
        "as_of": None,
        "reason": reason_category(as_dict(record.get("current")).get("reason")),
    }
    provenance = as_dict(record.get("provenance"))
    freshness = as_dict(record.get("freshness"))
    if provenance.get("selected") != "structured-home":
        view["reason"] = view["reason"] or "no readable structured home summary"
        return view
    observed = parse_time(freshness.get("observed_at"))
    if observed is None:
        view["reason"] = "home summary has no observation time"
        return view
    view["as_of"] = iso(observed)
    max_age = setting("FM_FLEET_STATUS_HOME_MAX_AGE", 1800)
    if snapshot["stale"] or freshness.get("status") != "fresh" or ctx.now - observed > max_age:
        view["state"] = STALE
        if freshness.get("status") == "cached":
            view["reason"] = view["reason"] or "cached copy; the live read failed"
    elif provenance.get("summary_valid") is not True:
        view["state"] = PARTIAL
    else:
        view["state"] = OK
    view["summary_source"] = shaped(provenance.get("summary_source"), WORD)
    view["home_state"] = shaped(as_dict(record.get("current")).get("state"), WORD)

    counts = as_dict(record.get("counts"))
    omitted = {row.get("surface"): row.get("count") for row in rows_of(record.get("omitted"))}
    endpoints = rows_of(record.get("endpoints"))
    total = whole(counts.get("endpoints"))
    if total is None or not isinstance(record.get("endpoints"), list):
        view["lanes"] = None
    else:
        by_state: dict[str, int] = {}
        working = present = absent = unverified = 0
        uncertain_working = False
        for row in endpoints:
            state = shaped(row.get("state"), WORD, "unknown")
            by_state[state] = by_state.get(state, 0) + 1
            exists = as_dict(row.get("endpoint")).get("exists")
            present += exists is True
            absent += exists is False
            unverified += exists is not True and exists is not False
            working += state == "working" and exists is True
            uncertain_working |= state == "unknown" or (
                state == "working" and exists is not True and exists is not False)
        view["lanes"] = {
            "records": total, "listed": len(endpoints), "lower_bound": len(endpoints) < total or uncertain_working,
            "working_with_endpoint": working, "endpoint_present": present, "endpoint_absent": absent,
            "endpoint_unverified": unverified, "by_state": dict(sorted(by_state.items())),
        }

        if view["lanes"]["lower_bound"] and view["state"] == OK:
            view["state"] = PARTIAL

    queued = {row.get("id"): row for row in rows_of(record.get("queued"))}
    if isinstance(record.get("decisions_open"), list):
        calls = []
        for row in rows_of(record.get("decisions_open")):
            if row.get("verb") != "captain-hold" or row.get("source") != "backlog":
                continue
            backlog = as_dict(queued.get(row.get("id")))
            calls.append({
                "owner": view["id"], "id": shaped(row.get("id"), NAME),
                "repo": shaped(backlog.get("repo"), NAME, "-"),
                "age_days": whole(row.get("hold_age_days")), "as_of": view["as_of"],
                "stale": view["state"] == STALE,
            })
        view["calls"] = calls
        view["calls_lower_bound"] = bool(omitted.get("decisions_open"))
    else:
        view["calls"] = None
    return view


def home_views(ctx: Context, snapshot: dict) -> tuple[list[dict], list[str]]:
    current = as_dict(snapshot["doc"].get("secondmate_current"))
    views = [home_view(ctx, snapshot, row) for row in rows_of(current.get("records"))]
    errors = []
    registry = as_dict(current.get("registry"))
    if registry.get("present") is False:
        errors.append("data/secondmates.md is missing, so no lane topology is declared")
    elif registry.get("available") is not True:
        errors.append("data/secondmates.md could not be read")
    elif registry.get("complete") is not True:
        errors.append("data/secondmates.md was read only in part")
    if whole(current.get("truncated")):
        errors.append(f"{current['truncated']} second mate homes were left out of the snapshot")
    return sorted(views, key=lambda view: (view["host"], view["id"])), errors


def lanes_section(snapshot: dict, views: list[dict], topology: list[str]) -> dict:
    source = "bin/fm-fleet-snapshot.sh tasks[] and secondmate_current; data/secondmates.md hosts"
    if snapshot["doc"] is None:
        return section(UNAVAILABLE, source, errors=snapshot["errors"])
    local: dict[str, int] = {}
    present = absent = unverified = 0
    for task in rows_of(snapshot["doc"].get("tasks")):
        if task.get("kind") == "secondmate":
            continue
        state = shaped(as_dict(task.get("current_state")).get("state"), WORD, "unknown")
        local[state] = local.get(state, 0) + 1
        exists = as_dict(task.get("endpoint")).get("exists")
        present += exists is True
        absent += exists is False
        unverified += exists is not True and exists is not False
    counted = [view for view in views if view["state"] in (OK, PARTIAL) and view.get("lanes")]
    excluded = [view["id"] for view in views if view not in counted]
    totals = None
    current = as_dict(snapshot["doc"].get("secondmate_current"))
    declared = None if any("secondmates.md" in error for error in topology) else (
        len(views) + (whole(current.get("truncated")) or 0))
    if counted:
        totals = {
            "working_with_endpoint": sum(view["lanes"]["working_with_endpoint"] for view in counted),
            "lower_bound": bool(topology) or bool(excluded) or any(view["lanes"]["lower_bound"] for view in counted),
            "homes_counted": len(counted), "homes_declared": declared, "excluded": excluded,
        }
    if snapshot["stale"]:
        state = STALE
    elif not views and any("secondmates.md" in error for error in topology):
        state = UNAVAILABLE
    elif topology or unverified or "unknown" in local or any(
            view["state"] != OK or not view.get("lanes") or view["lanes"]["lower_bound"] for view in views):
        state = PARTIAL
    else:
        state = OK
    return section(
        state, f"{source} ({snapshot['origin']})", iso(snapshot["generated"]), snapshot["errors"] + topology,
        this_home={"records": sum(local.values()), "by_state": dict(sorted(local.items())),
                   "endpoint_present": present, "endpoint_absent": absent, "endpoint_unverified": unverified},
        homes=[{key: value for key, value in view.items() if not key.startswith("calls")} for view in views],
        totals=totals,
    )


def calls_section(snapshot: dict, views: list[dict], topology: list[str]) -> dict:
    source = "captain holds classified by bin/fm-fleet-snapshot.sh (hold_bucket), written by bin/fm-captain-hold.sh"
    if snapshot["doc"] is None:
        return section(UNAVAILABLE, source, errors=snapshot["errors"])
    doc = snapshot["doc"]
    backlog = as_dict(doc.get("backlog"))
    calls: list[dict] = []
    not_live = None
    unreadable: list[str] = []
    readable = 0
    errors = list(snapshot["errors"]) + list(topology)
    lower = bool(topology)
    if backlog.get("present") is True:
        readable += 1
        not_live = {"blocked": 0, "dated": 0, "aged": 0}
        for row in rows_of(backlog.get("records")):
            if row.get("hold_kind") != "captain" or row.get("state") == "done":
                continue
            if row.get("captain_actionable") is True:
                calls.append({
                    "owner": "this home", "id": shaped(row.get("id"), NAME),
                    "repo": shaped(row.get("repo"), NAME, "-"), "age_days": whole(row.get("hold_age_days")),
                    "as_of": iso(snapshot["generated"]), "stale": snapshot["stale"],
                })
            elif row.get("hold_bucket") in not_live:
                not_live[row["hold_bucket"]] += 1
        unstructured = whole(as_dict(doc.get("main_inventory")).get("unstructured_current_count"))
        if unstructured:
            lower = True
            errors.append(f"{unstructured} unstructured current backlog rows in this home were not classified")
    else:
        unreadable.append("this home")
    for view in views:
        if view.get("calls") is None:
            unreadable.append(view["id"])
            continue
        readable += 1
        calls.extend(view["calls"])
        lower = lower or view["calls_lower_bound"]
    stale_sources = [view["id"] for view in views if view["state"] == STALE and view.get("calls") is not None]
    if not readable:
        state = UNAVAILABLE
    elif snapshot["stale"]:
        state = STALE
    elif unreadable or stale_sources or lower:
        state = PARTIAL
    else:
        state = OK
    calls.sort(key=lambda call: (-(call["age_days"] if call["age_days"] is not None else -1),
                                 call["owner"], call["id"]))
    return section(
        state, source, iso(snapshot["generated"]), errors,
        open=len(calls) if readable else None,
        lower_bound=lower or bool(unreadable), unreadable=unreadable, stale_homes=stale_sources,
        calls=calls[:CALL_ROWS], unlisted=max(0, len(calls) - CALL_ROWS), this_home_not_waiting=not_live,
    )


# --- GitHub merges -----------------------------------------------------------


def declared_repositories(ctx: Context) -> tuple[list[str], list[str], list[str]]:
    """(owner/name from the code root and registered clones, unresolved projects, projects with no GitHub origin)."""
    repos: dict[str, str] = {}
    unresolved: list[str] = []
    elsewhere: list[str] = []
    registry = read_regular(ctx.data / "projects.md", REGISTRY_LIMIT, "data/projects.md").decode("utf-8", "replace")
    entries = [("firstmate code root", ctx.root, False)]
    for line in registry.splitlines():
        found = re.match(r"- (.+?)(?: \[([^\]]*)\])?(?: - |$)", line) if " - " in line or " [" in line else None
        if found:
            local_only = "local-only" in (found.group(2) or "").split()
            entries.append((found.group(1), ctx.projects / found.group(1), local_only))
    for name, path, local_only in entries:
        # Without its own .git, git would answer from an enclosing repository.
        origin = None
        if os.path.lexists(path / ".git"):
            try:
                origin = run_bounded(["git", "-C", str(path), "config", "--get", "remote.origin.url"], 10, 4096,
                                     "git origin read").decode("utf-8", "replace").strip()
            except SourceError:
                origin = None
        match = GITHUB_ORIGIN.fullmatch(origin) if origin else None
        if match:
            slug = f"{match.group(1)}/{match.group(2)}"
            repos.setdefault(slug.lower(), slug)
        elif origin or local_only:
            elsewhere.append(name)
        else:
            unresolved.append(name)
    return sorted(repos.values(), key=str.lower), unresolved, elsewhere


def merged_pulls(slug: str, since: str, timeout: float) -> dict:
    query = (f"search/issues?q=repo:{slug}+is:pr+is:merged+merged:>={since}"
             f"&per_page=100&sort=updated&order=desc")
    program = ('"fmfs total=\\(.total_count) incomplete=\\(.incomplete_results)"'
               ' + ([.items[] | " pr=\\(.number) at=\\(.pull_request.merged_at)"] | join(""))')
    output = run_bounded(["gh-axi", "api", "GET", query, "--jq", program, "--full"], timeout, GITHUB_LIMIT,
                         "gh-axi api").decode("utf-8", "replace")
    head = SEARCH_HEAD.search(output)
    if not head:
        raise SourceError("gh-axi api returned an unrecognised result")
    pulls = [{"number": int(num), "merged_at": stamp(at),
              "url": f"https://github.com/{slug}/pull/{int(num)}"}
             for num, at in SEARCH_ROW.findall(head.group(3))]
    pulls.sort(key=lambda row: (row["merged_at"] or "", row["number"]), reverse=True)
    return {"repo": slug, "state": PARTIAL if head.group(2) == "true" else OK,
            "merged": int(head.group(1)), "latest": pulls[:MERGE_ROWS]}


def merges_section(ctx: Context) -> dict:
    source = "gh-axi api search/issues per repository declared by the code root and data/projects.md clones"
    hours = setting("FM_FLEET_STATUS_MERGE_WINDOW_HOURS", 24, high=720)
    since = iso(ctx.now - hours * 3600)
    try:
        repos, unresolved, elsewhere = declared_repositories(ctx)
    except SourceError as error:
        return section(UNAVAILABLE, source, errors=[str(error)], window_hours=hours, since=since)
    errors = []
    if unresolved:
        errors.append("no repository could be resolved for: " + ", ".join(unresolved))
    deadline = time.monotonic() + setting("FM_FLEET_STATUS_GH_BUDGET", 180, high=600)
    each = setting("FM_FLEET_STATUS_GH_TIMEOUT", 30, high=120)
    rows = []
    for index, slug in enumerate(repos):
        remaining = deadline - time.monotonic()
        try:
            if index >= REPO_ROWS:
                raise SourceError("over the repository limit")
            if remaining < 1:
                raise SourceError("GitHub time budget was used up")
            rows.append(merged_pulls(slug, since, min(each, remaining)))
        except SourceError as error:
            rows.append({"repo": slug, "state": UNAVAILABLE, "merged": None, "latest": [], "error": str(error)})
    read = [row for row in rows if row["state"] != UNAVAILABLE]
    complete = bool(rows) and not unresolved and all(row["state"] == OK for row in rows)
    state = OK if complete else PARTIAL if read else UNAVAILABLE
    if not rows:
        errors.append("no GitHub repository is declared")
    return section(
        state, source, iso(ctx.clock()) if read else None, errors,
        window_hours=hours, since=since, repos=rows,
        merged=sum(row["merged"] for row in read) if read else None, lower_bound=not complete,
        repos_read=len(read), repos_declared=len(rows), not_on_github=elsewhere,
    )


# --- production health -------------------------------------------------------


def health_section(ctx: Context) -> dict:
    source = "data/nerve-centre-input/monitor.json (nn-monitor/v1, written by Nerve Centre's read-only collector)"
    path = Path(os.environ.get("FM_FLEET_STATUS_MONITOR") or ctx.data / "nerve-centre-input/monitor.json")
    try:
        doc = load_json(read_regular(path, MONITOR_LIMIT, "monitor snapshot"), "monitor snapshot")
    except SourceError as error:
        return section(UNAVAILABLE, source, errors=[str(error)])
    if not isinstance(doc, dict) or doc.get("schema") != "nn-monitor/v1" or not isinstance(doc.get("targets"), list):
        return section(UNAVAILABLE, source, errors=["monitor snapshot is not an nn-monitor/v1 document"])
    written = parse_time(doc.get("source_at"))
    if written is None or written > ctx.clock() + CLOCK_SKEW:
        return section(UNAVAILABLE, source, errors=["monitor snapshot has no usable source time"])
    limit = whole(doc.get("stale_after_seconds"))
    limit = min(max(limit, 60), 86400) if limit is not None else 900
    old = ctx.now - written > limit
    targets = []
    for row in rows_of(doc.get("targets")):
        checked = parse_time(row.get("checked_at"))
        reported = shaped(row.get("status"), WORD, "unknown")
        code = re.fullmatch(r"HTTP ([1-5][0-9]{2})", row["reason"]) if isinstance(row.get("reason"), str) else None
        targets.append({
            "id": shaped(row.get("id"), NAME), "project": shaped(row.get("project"), LABEL, "-"),
            "reported": reported, "checked_at": iso(checked),
            "stale": old or checked is None or checked > ctx.clock() + CLOCK_SKEW or ctx.now - checked > limit,
            "http": int(code.group(1)) if code else None,
        })
    targets.sort(key=lambda row: (row["project"], row["id"]))
    counts: dict[str, int] = {}
    for row in targets:
        key = "stale" if row["stale"] else row["reported"]
        counts[key] = counts.get(key, 0) + 1
    errors = []
    declared = shaped(doc.get("status"), WORD, "unknown")
    if not targets or declared in ("unavailable", "unconfigured", "empty"):
        state = UNAVAILABLE
        errors.append("monitor snapshot reports no current targets")
    elif old:
        state = STALE
        errors.append(f"monitor snapshot is older than {limit}s")
    elif set(counts) == {"stale"}:
        state = STALE
        errors.append(f"all target checks are stale or unusable (limit {limit}s)")
    elif set(counts) <= {"unavailable", "unconfigured", "unknown"}:
        state = UNAVAILABLE
        errors.append("all targets are unavailable")
    elif declared != "available" or any(key in counts for key in ("stale", "unavailable", "unconfigured", "unknown")):
        state = PARTIAL
    else:
        state = OK
    return section(state, source, iso(written), errors, stale_after_seconds=limit,
                   counts=dict(sorted(counts.items())), targets=targets)


# --- quota -------------------------------------------------------------------


def quota_provider(row: dict, now: float, max_age: int) -> dict:
    state = as_dict(row.get("state"))
    status = shaped(state.get("status"), WORD, "unknown")
    refreshed = parse_time(state.get("refreshedAt"))
    if (state.get("stale") is True or
            (refreshed is not None and (now - refreshed > max_age or refreshed > now + CLOCK_SKEW)) or
            (state.get("reused") is True and refreshed is None)):
        label = STALE
    elif (status == "fresh" and refreshed is not None and not
          (as_dict(row.get("quotaSemantics")).get("status") == "unknown" and not rows_of(row.get("windows")))):
        label = OK
    else:
        label = UNAVAILABLE
    scopes = []
    windows = []
    if label != UNAVAILABLE:
        for item in rows_of(as_dict(row.get("quotaSemantics")).get("effectiveAvailability")):
            scopes.append({
                "scope": shaped(item.get("scope"), re.compile(r"[A-Za-z0-9][A-Za-z0-9._:/ -]{0,79}")),
                "percent_remaining": number(item.get("effectivePercentRemaining"), 0, 100),
                "runway": shaped(as_dict(item.get("runway")).get("status"), WORD, "unknown"),
            })
        for item in rows_of(row.get("windows")):
            windows.append({
                "id": shaped(item.get("id"), re.compile(r"[A-Za-z0-9][A-Za-z0-9._:-]{0,79}")),
                "percent_remaining": number(item.get("percentRemaining"), 0, 100),
                "resets_at": stamp(item.get("resetsAt")),
            })
    account = row.get("accountKey")
    return {
        "provider": shaped(row.get("provider"), NAME),
        "account": shaped(account, NAME) if account is not None else None,
        "state": label, "status": status, "refreshed_at": stamp(state.get("refreshedAt")),
        "reused": state.get("reused") is True, "scopes": scopes, "windows": windows,
    }


def quota_section(ctx: Context) -> dict:
    source = "quota-axi --json --no-credential-refresh on this host"
    try:
        raw = run_bounded(["quota-axi", "--json", "--no-credential-refresh"],
                          setting("FM_FLEET_STATUS_QUOTA_TIMEOUT", 90, high=300), QUOTA_LIMIT, "quota-axi")
        try:
            run_bounded(["bash", "-c", '. "$1" && fm_quota_json_valid', "fm-fleet-status",
                         str(ctx.root / "bin/fm-quota-axi-lib.sh")], 30, 4096, "quota snapshot check", stdin=raw)
        except SourceError:
            raise SourceError("quota-axi output failed the bin/fm-quota-axi-lib.sh snapshot check") from None
        doc = as_dict(load_json(raw, "quota-axi output"))
    except SourceError as error:
        return section(UNAVAILABLE, source, errors=[str(error)])
    generated = parse_time(doc.get("generatedAt"))
    if generated is None or generated > ctx.clock() + CLOCK_SKEW:
        return section(UNAVAILABLE, source, errors=["quota-axi output has no usable generation time"])
    listed = rows_of(doc.get("providers"))
    max_age = setting("FM_FLEET_STATUS_QUOTA_MAX_AGE", 900)
    providers = sorted((quota_provider(row, ctx.clock(), max_age) for row in listed if row.get("notSetUp") is not True),
                       key=lambda row: (row["provider"], row["account"] or ""))
    errors = []
    states = {row["state"] for row in providers}
    if ctx.clock() - generated > max_age:
        state = STALE
        errors.append(f"quota snapshot is older than {max_age}s")
        for row in providers:
            if row["state"] == OK:
                row["state"] = STALE
    elif OK in states:
        state = OK if states == {OK} else PARTIAL
    else:
        state = STALE if STALE in states else UNAVAILABLE
        if not providers:
            errors.append("no provider is set up")
    return section(state, source, iso(generated), errors, providers=providers,
                   not_set_up=sum(row.get("notSetUp") is True for row in listed))


# --- rendering ---------------------------------------------------------------


def show(value: object) -> str:
    if value is None:
        return "unknown"
    if isinstance(value, float) and value.is_integer():
        value = int(value)
    return str(value)


def bounded_count(value: int | None, lower: bool) -> str:
    return "unknown" if value is None else f"at least {value}" if lower else str(value)


def tally(counts: dict[str, int]) -> str:
    return ", ".join(f"{key} {value}" for key, value in counts.items()) or "none recorded"


def table(header: list[str], rows: list[list[str]]) -> list[str]:
    lines = ["| " + " | ".join(header) + " |", "|" + "---|" * len(header)]
    lines.extend("| " + " | ".join(row) + " |" for row in rows)
    return lines


def render_lanes(data: dict) -> list[str]:
    if "homes" not in data:
        return ["Lane counts are unknown."]
    totals = data["totals"]
    if totals:
        lines = [f"Working lanes with a present endpoint in second mate homes: "
                 f"{bounded_count(totals['working_with_endpoint'], totals['lower_bound'])} "
                 f"({totals['homes_counted']} of {show(totals['homes_declared'])} homes counted)."]
        if totals["excluded"]:
            lines.append("Not counted: " + ", ".join(totals["excluded"]) + ".")
    else:
        lines = ["Working lanes in second mate homes: unknown (no home has a current reading)."]
    this = data["this_home"]
    lines.append(f"This home's own tasks: {this['records']} ({tally(this['by_state'])}); endpoints present "
                 f"{this['endpoint_present']}, absent {this['endpoint_absent']}, "
                 f"unverified {this['endpoint_unverified']}.")
    rows = []
    for home in data["homes"]:
        lanes = home.get("lanes")
        if lanes:
            more = ">=" if lanes["lower_bound"] else ""
            cells = [more + str(lanes[key]) for key in
                     ("working_with_endpoint", "endpoint_present", "endpoint_absent", "endpoint_unverified")]
            cells = [str(lanes["records"])] + cells + [tally(lanes["by_state"])]
        else:
            cells = ["unknown"] * 6
        rows.append([home["host"], home["id"], home["state"], show(home["as_of"])] + cells
                    + [home.get("reason") or "-"])
    if rows:
        lines.append("")
        lines.extend(table(["Host", "Home", "State", "As of", "Tasks", "Working", "Endpoint present",
                            "Endpoint absent", "Unverified", "Task states", "Reason"], rows))
    return lines


def render_merges(data: dict) -> list[str]:
    if "repos" not in data:
        return ["Merge counts are unknown."]
    lines = [f"Merged since {data['since']} ({data['window_hours']}h): "
             f"{bounded_count(data['merged'], data['lower_bound'])} "
             f"({data['repos_read']} of {data['repos_declared']} repositories read)."]
    if data["not_on_github"]:
        lines.append("Not on GitHub: " + ", ".join(data["not_on_github"]) + ".")
    rows = []
    for repo in data["repos"]:
        latest = "<br>".join(f"{pull['url']} ({show(pull['merged_at'])})" for pull in repo["latest"])
        merged = (">=" if repo["state"] == PARTIAL else "") + show(repo["merged"])
        rows.append([repo["repo"], repo["state"], merged, latest or repo.get("error") or "-"])
    if rows:
        lines.append("")
        lines.extend(table(["Repository", "State", "Merged", f"Latest (up to {MERGE_ROWS}) or error"], rows))
    return lines


def render_health(data: dict) -> list[str]:
    if "targets" not in data:
        return ["Production health is unknown."]
    lines = [f"Targets: {tally(data['counts'])}.", ""]
    lines.extend(table(["Project", "Target", "Status", "HTTP", "Checked at"], [
        [row["project"], row["id"], f"STALE (last reported {row['reported']})" if row["stale"] else row["reported"],
         "-" if row["http"] is None else str(row["http"]), show(row["checked_at"])]
        for row in data["targets"]]))
    return lines


def percent(value: float | None) -> str:
    return "unknown" if value is None else f"{show(value)}%"


def render_quota(data: dict) -> list[str]:
    if "providers" not in data:
        return ["Quota is unknown."]
    rows = []
    for row in data["providers"]:
        name = row["provider"] + (f" ({row['account']})" if row["account"] else "")
        scopes = "<br>".join(f"{item['scope']}: {percent(item['percent_remaining'])}, runway {item['runway']}"
                             for item in row["scopes"]) or "unknown"
        windows = "<br>".join(f"{item['id']}: {percent(item['percent_remaining'])}, resets {show(item['resets_at'])}"
                              for item in row["windows"]) or "unknown"
        stamped = show(row["refreshed_at"]) + (" (reused)" if row["reused"] else "")
        rows.append([name, row["state"], row["status"], stamped, scopes, windows])
    lines = [f"Providers set up: {len(rows)}; not set up: {data['not_set_up']}."]
    if rows:
        lines.append("")
        lines.extend(table(["Provider", "State", "Provider status", "Refreshed at", "Remaining", "Windows"], rows))
    return lines


def render_calls(data: dict) -> list[str]:
    if "calls" not in data:
        return ["Open captain calls are unknown."]
    lines = [f"Open calls waiting now: {bounded_count(data['open'], data['lower_bound'])}."]
    if data["unreadable"]:
        lines.append("Calls unknown for: " + ", ".join(data["unreadable"]) + ".")
    if data["stale_homes"]:
        lines.append("Calls from an old reading for: " + ", ".join(data["stale_homes"]) + ".")
    waiting = data["this_home_not_waiting"]
    if waiting:
        lines.append("Held in this home but not waiting now: " + tally(waiting) + ".")
    if data["calls"]:
        lines.append("")
        lines.extend(table(["Owner", "Task", "Repo", "Age (days)", "As of"], [
            [call["owner"], call["id"], call["repo"], show(call["age_days"]),
             show(call["as_of"]) + (" STALE" if call["stale"] else "")] for call in data["calls"]]))
    if data["unlisted"]:
        lines.append(f"{data['unlisted']} more calls are not listed.")
    return lines


SECTIONS = (
    ("vm_lanes", "VM lanes", render_lanes),
    ("github_merges", "GitHub merges", render_merges),
    ("production_health", "Production health", render_health),
    ("quota", "Quota", render_quota),
    ("captain_calls", "Open captain calls", render_calls),
)


def render(report: dict) -> str:
    lines = [
        "# Fleet status",
        "",
        f"<!-- {SCHEMA} slot={report['slot']} generated={report['generated']} staging={report['delivery']['nerve_centre']['state']} -->",
        "",
        f"Generated {report['generated']} for the {report['slot']} slot; next slot {report['next_slot']}.",
        f"Treat the whole file as stale after {report['stale_after']}.",
        "",
    ]
    lines.extend(table(["Section", "State", "As of"], [
        [title, report["sections"][key]["state"], show(report["sections"][key]["as_of"])]
        for key, title, _ in SECTIONS]))
    for key, title, body in SECTIONS:
        part = report["sections"][key]
        lines.extend(["", f"## {title} - {part['state']}", "",
                      f"Source: {part['source']}.", f"As of: {show(part['as_of'])}."])
        lines.extend(f"Error: {error}." for error in part["errors"])
        lines.append("")
        lines.extend(body(part["data"]))
    delivery = report["delivery"]["nerve_centre"]
    lines.extend([
        "", f"## Nerve Centre delivery - {delivery['state']}", "",
        f"Delivered to Nerve Centre: {'yes' if delivery['delivered'] else 'NO'}.",
        f"{delivery['detail']}.",
    ])
    return "\n".join(lines) + "\n"


# --- publication -------------------------------------------------------------


def temporary_prefix(target: Path) -> str:
    return f".{target.name}.fm-fleet-status."


def publish(target: Path, text: str) -> None:
    """Replace one file atomically; a reader sees the old or the new bytes only."""
    for leftover in target.parent.glob(temporary_prefix(target) + "*"):
        leftover.unlink(missing_ok=True)
    fd, name = tempfile.mkstemp(dir=target.parent, prefix=temporary_prefix(target))
    fresh = Path(name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(fresh, target)
        directory = os.open(target.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    finally:
        fresh.unlink(missing_ok=True)


def stage_feed(ctx: Context, report: dict) -> tuple[dict, bool]:
    """Stage the machine-readable feed beside Nerve Centre's other inputs and say what did not happen."""
    inputs = ctx.data / "nerve-centre-input"
    missing = ("No Nerve Centre reader or push entry for this feed is part of Firstmate; "
               "Nerve Centre needs both before it can show it")
    if inputs.is_symlink() or not inputs.is_dir():
        return {"state": "UNAVAILABLE", "delivered": False,
                "detail": "data/nerve-centre-input is not a directory in this home, so no feed was staged. "
                          + missing}, True
    delivery = {"state": "STAGED, NOT DELIVERED", "delivered": False,
                "detail": "Feed staged at data/nerve-centre-input/fleet-status.json. " + missing}
    try:
        publish(inputs / "fleet-status.json",
                json.dumps(dict(report, delivery={"nerve_centre": delivery}), indent=2, sort_keys=True) + "\n")
    except OSError:
        return {"state": "FAILED", "delivered": False,
                "detail": "Writing data/nerve-centre-input/fleet-status.json failed, so any file there is old. "
                          + missing}, False
    return delivery, True


def guarded(source: str, collect) -> dict:
    """A defect or unforeseen input in one collector must not cost the other sections."""
    try:
        return collect()
    except Exception as error:  # noqa: BLE001
        return section(UNAVAILABLE, source, errors=[f"collector failed ({type(error).__name__})"])


def build(ctx: Context) -> dict:
    merges = guarded("gh-axi", lambda: merges_section(ctx))
    health = guarded("monitor snapshot", lambda: health_section(ctx))
    quota = guarded("quota-axi", lambda: quota_section(ctx))
    try:
        snapshot = collect_snapshot(ctx)
    except Exception as error:  # noqa: BLE001
        snapshot = dict(doc=None, generated=None, stale=False, origin="none",
                        errors=[f"snapshot collector failed ({type(error).__name__})"])
    views: list[dict] = []
    topology: list[str] = []
    if snapshot["doc"] is not None:
        try:
            views, topology = home_views(ctx, snapshot)
        except Exception as error:  # noqa: BLE001
            snapshot = dict(snapshot, doc=None,
                            errors=snapshot["errors"] + [f"home reading failed ({type(error).__name__})"])
    slot = ctx.now - ctx.now % SLOT_SECONDS
    return {
        "schema": SCHEMA,
        "generated": iso(ctx.now),
        "slot": iso(slot),
        "next_slot": iso(slot + SLOT_SECONDS),
        "stale_after": iso(slot + 2 * SLOT_SECONDS),
        "sections": {
            "vm_lanes": guarded("fm-fleet-snapshot.sh", lambda: lanes_section(snapshot, views, topology)),
            "github_merges": merges,
            "production_health": health,
            "quota": quota,
            "captain_calls": guarded("fm-fleet-snapshot.sh", lambda: calls_section(snapshot, views, topology)),
        },
    }


def generated_slot(target: Path) -> str | None:
    try:
        head = read_regular(target, 4 * 1024 * 1024, "fleet status")[:2048].decode("utf-8", "replace")
    except SourceError:
        return None
    found = MARKER.search(head)
    return found.group(1) if found and "staging=FAILED" not in head else None


def generate(ctx: Context, if_due: bool) -> int:
    for path, what in ((ctx.data, "data"), (ctx.state, "state")):
        if not path.is_dir():
            print(f"error: {what} directory does not exist: {path}", file=sys.stderr)
            return 1
    lock = os.open(ctx.state / ".fleet-status.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("fleet status: skipped, another generation holds the lock")
            return 0
        target = ctx.data / "fleet-status.md"
        slot = iso(ctx.now - ctx.now % SLOT_SECONDS)
        if if_due and generated_slot(target) == slot:
            print(f"fleet status: skipped, the {slot} slot is already generated")
            return 0
        report = build(ctx)
        delivery, staged = stage_feed(ctx, report)
        report["delivery"] = {"nerve_centre": delivery}
        publish(target, render(report))
        states = " ".join(f"{key}={report['sections'][key]['state']}" for key, _, _ in SECTIONS)
        print(f"fleet status: wrote {target} {states} nerve_centre={delivery['state']}")
        return 0 if staged else 1
    finally:
        os.close(lock)


def interrupted(signum, _frame):
    raise Interrupted(signum)


def main(argv: list[str]) -> int:
    if not argv or argv[0] != "generate" or argv[1:] not in ([], ["--if-due"]):
        print("usage: fm-fleet-status.sh generate [--if-due]", file=sys.stderr)
        return 2
    for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(sig, interrupted)
    os.umask(0o077)
    try:
        return generate(Context(), argv[1:] == ["--if-due"])
    except Interrupted as stop:
        print("fleet status: interrupted; the previous file is unchanged unless already replaced", file=sys.stderr)
        return 128 + stop.args[0]
    except OSError as error:
        print(f"error: fleet status could not be written: {error.strerror}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
