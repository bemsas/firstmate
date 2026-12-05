#!/usr/bin/env python3
"""Dry-run preview of the review queue: which pending reviews are worth a refill.

Usage: fm-review-queue-preview.py

Before a review refill spends reviewer time, this lists every pending review
and says whether it is still worth running, without launching, recording, or
changing anything.
Pending reviews are the selected home's prepared refute dispatch records
(state/<reviewer>.refute.json, written by bin/fm-done-acceptance.py prepare),
each pinned to one exact pull request URL and head.

Each pending review gets exactly one disposition, first match wins:
  closed      the pull request is no longer open (closed or merged)
  superseded  the pull request's live head is not the pending review's head
  reviewed    the selected home's verdict journal already holds a review that
              acceptance would count for this pull request and head: a complete
              native refute receipt for the same pull request, head and base,
              or an ordinary fix
              verdict on the same pull request and head (a blocker no repeat
              review of that head can clear), and no malformed receipt names
              that pull request and head
  duplicate   an earlier pending review in this list pins the same candidate
              (same task, pull request, base, and head) and can still run; a
              retired reviewer's preserved record never stands in for another
  pending     open, still on that head, not yet reviewed: worth a review
  unknown     the evidence needed to decide is missing or unreadable
Only the first four are waste a refill can skip; unknown is never treated as
either waste or work.
The live state and head come from one read-only GitHub GraphQL query per pull
request through gh-axi, with GH_HOST pinned to the URL's own host.
The preview is advisory: dispatch still rechecks the live head, holds, caps,
and reviewer model through its existing owners (bin/fm-spawn.sh and
bin/fm-done-acceptance.py), and nothing here feeds them.

Selected-home boundary: every local input comes from FM_HOME (default: this
checkout's root) and nothing else.
The FM_STATE_OVERRIDE, FM_DATA_OVERRIDE, FM_CONFIG_OVERRIDE, and
FM_ROOT_OVERRIDE redirections are deliberately ignored, task records (.meta,
.status) are never read, a dispatch record's recorded project is never
followed, and no tasks-axi or $HOME configuration is consulted.
A reviewer counts as retired when teardown has removed both its .meta and
.status but its data/<reviewer>/report.md remains; only the existence of those
three paths is checked, never their contents.
GitHub Enterprise hosts are accepted only when listed in the selected home's
own config/github-hosts, the same list fm_github_host_allowed in
bin/fm-pr-lib.sh owns.
Every record is opened without following a symlink and must be a regular file
with a single link owned by the caller, so a record linked in from another home
is unknown evidence, never a match.
Error messages never print local paths.

Review receipts follow the journal contract that bin/fm-review-verdict.sh
writes and bin/fm-done-acceptance.py journal_rows and saved_reviews validate:
an ordinary row {pr, head, verdict merge|fix, reviewer} or a native refute row
whose refute object pins a candidate with the same pull request, head and base, a
sha256 event, ticket and report digest, a model, a harness, and a generation.
An ordinary merge verdict never stands in for a native refute review, so it is
ignored; whether the reviewer model is independent of the builder stays with
acceptance.
A row naming the exact pull request and head that fails that contract makes
the pending review unknown, even beside a valid receipt for that head, and a
row that names a pull request without a valid head makes every pending review
of that pull request unknown; rows for other pull requests, or for hosts the
selected home does not allow, never affect it, and only a line whose pull
request cannot be identified leaves otherwise-undecided reviews unknown.

Exit: 0 preview printed (rows may be unknown), 1 the selected home's state is
missing or cannot be listed, 2 usage error.
"""

import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import time

SHA = re.compile(r"[0-9a-f]{40}")
SHA256 = re.compile(r"[0-9a-f]{64}")
ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}")
# The GitHub pull request URL shape fm_pr_url_parse in bin/fm-pr-lib.sh owns.
URL = re.compile(
    r"https://((?i:[a-z0-9.-]{1,253}))/([A-Za-z0-9]|[A-Za-z0-9][A-Za-z0-9-]{0,37}[A-Za-z0-9])"
    r"/([A-Za-z0-9._-]{1,100})/pull/([1-9][0-9]*)")
HOST = re.compile(r"[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+")
# Owner and repository are GraphQL string literals, never typed --field values,
# so a repository named 2048 or true stays a string. URL already limits them to
# characters that need no escaping beyond JSON quoting.
QUERY = ("query($number:Int!){{repository(owner:{owner},name:{name})"
         "{{pullRequest(number:$number){{state headRefOid}}}}}}")
JQ = ('.data.repository.pullRequest | "fm-review-pr state=\\(.state // "")'
      ' head=\\(.headRefOid // "")"')
FORGE_TIMEOUT = 20


class Unusable(Exception):
    pass


def owned_bytes(path, private):
    """Read one record without following a link; refuse anything but a lone owned regular file."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as handle:
        info = os.fstat(handle.fileno())
        if not (stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.getuid()
                and not info.st_mode & (0o077 if private else 0o022)):
            raise OSError("not a suitable owned record")
        return handle.read()


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate field")
        result[key] = value
    return result


def decode(data):
    return json.loads(data, object_pairs_hook=unique_object)


def allowed_hosts(home):
    hosts = {"github.com"}
    config = home / "config"
    path = home / "config" / "github-hosts"
    try:
        info = os.lstat(config)
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid():
            return hosts
        lines = owned_bytes(path, private=False).decode().splitlines()
    except (OSError, UnicodeDecodeError):
        return hosts
    return hosts | {line.lower() for line in lines if HOST.fullmatch(line)}


def parse_url(url, hosts):
    """Parse a GitHub pull request identity; hosts=None identifies it without authorizing its host."""
    match = URL.fullmatch(url) if isinstance(url, str) else None
    if not match or "--" in match[2] or match[3] in (".", ".."):
        return None
    host, owner, repo, number = match.groups()
    host = host.lower()
    if hosts is not None and host not in hosts:
        return None
    return {"host": host, "owner": owner.lower(), "repo": repo.lower(), "number": number}


def pr_identity(pr):
    return (pr["host"], pr["owner"], pr["repo"], pr["number"])


def retired(home, reviewer):
    """A refute scout teardown retired: no live task record, but its report is kept."""
    state = home / "state"
    return (not os.path.lexists(state / f"{reviewer}.meta") and not os.path.lexists(state / f"{reviewer}.status")
            and os.path.lexists(home / "data" / reviewer / "report.md"))


def ticket_candidates(state):
    rows = []
    try:
        names = os.listdir(state)
    except OSError as error:
        raise Unusable() from error
    for path in sorted(state / name for name in names if name.endswith(".refute.json")):
        reviewer = path.name[: -len(".refute.json")]
        source = f"ticket {reviewer}" if ID.fullmatch(reviewer) else "ticket (invalid name)"
        try:
            ticket = decode(owned_bytes(path, private=True))
            candidate = ticket["candidate"]
            if ticket.get("reviewer") != reviewer or not isinstance(candidate, dict):
                raise ValueError("ticket names another reviewer")
            if not isinstance(candidate.get("base"), str) or not candidate["base"]:
                raise ValueError("incomplete candidate")
            rows.append({"source": source, "pr": candidate.get("pr"), "head": candidate.get("head"),
                         "base": json.dumps(candidate.get("base"), sort_keys=True, separators=(",", ":")),
                         "candidate": canonical(candidate), "retired": retired(state.parent, reviewer)})
        except (OSError, ValueError, KeyError, TypeError, UnicodeDecodeError):
            rows.append({"source": source, "pr": None, "head": None,
                         "invalid": "the dispatch record is unreadable or not this home's own"})
    return rows


def canonical(candidate):
    """A candidate's identity for matching: exact fields, with its pull request URL case-normalized."""
    pr = parse_url(candidate.get("pr"), None)
    normalized = {**candidate, "pr": list(pr_identity(pr))} if pr is not None else candidate
    return json.dumps(normalized, sort_keys=True, separators=(",", ":"))


def digest_field(value):
    return isinstance(value, str) and SHA256.fullmatch(value) is not None


def receipt_valid(row):
    if not (isinstance(row.get("pr"), str) and row.get("verdict") in ("merge", "fix")
            and isinstance(row.get("reviewer"), str)):
        return False
    if "refute" not in row:
        return True
    refute = row["refute"]
    candidate = refute.get("candidate") if isinstance(refute, dict) else None
    candidate_pr = parse_url(candidate.get("pr"), None) if isinstance(candidate, dict) else None
    row_pr = parse_url(row["pr"], None)
    return (isinstance(candidate, dict) and isinstance(candidate.get("base"), str) and candidate["base"]
            and candidate_pr is not None and row_pr is not None
            and pr_identity(candidate_pr) == pr_identity(row_pr)
            and candidate.get("head") == row["head"] and digest_field(refute.get("event"))
            and digest_field(refute.get("ticket")) and digest_field(refute.get("report"))
            and isinstance(refute.get("model"), str) and refute["model"]
            and isinstance(refute.get("harness"), str) and refute["harness"]
            and bool(refute.get("generation")) and ID.fullmatch(row["reviewer"]) is not None)


def read_journal(state, hosts):
    """Return the journal evidence the preview can use, or None when the journal is unusable.

    native: (pr identity, head, base) of complete native refute receipts
    fixes: (pr identity, head) of ordinary fix verdicts
    invalid: (pr identity, head) named by a row that fails the receipt contract
    invalid_prs: pr identities named by a row without a valid head
    undecodable: some line names no identifiable pull request
    """
    journal = {"native": set(), "fixes": set(), "invalid": set(), "invalid_prs": set(), "undecodable": False}
    path = state / "review-verdicts.jsonl"
    if not os.path.lexists(path):
        return journal
    try:
        data = owned_bytes(path, private=True)
    except OSError:
        return None
    for line in data.splitlines():
        if not line.strip():
            continue
        try:
            row = decode(line)
        except (ValueError, UnicodeDecodeError):
            journal["undecodable"] = True
            continue
        pr = parse_url(row.get("pr"), None) if isinstance(row, dict) else None
        if pr is None:
            journal["undecodable"] = True
            continue
        if pr["host"] not in hosts:
            continue
        identity, head = pr_identity(pr), row.get("head")
        if not isinstance(head, str) or not SHA.fullmatch(head):
            journal["invalid_prs"].add(identity)
        elif not receipt_valid(row):
            journal["invalid"].add((identity, head))
        elif "refute" in row:
            base = json.dumps(row["refute"]["candidate"].get("base"), sort_keys=True, separators=(",", ":"))
            journal["native"].add((identity, head, base))
        elif row["verdict"] == "fix":
            journal["fixes"].add((identity, head))
    return journal


def observe(pr):
    """One read-only query for a pull request's state and live head; None when unknown."""
    env = {**os.environ, "GH_HOST": pr["host"]}
    try:
        result = subprocess.run(
            ["gh-axi", "api", "graphql", "-X", "POST", "--field",
             "query=" + QUERY.format(owner=json.dumps(pr["owner"]), name=json.dumps(pr["repo"])),
             "--field", f"number={pr['number']}", "--jq", JQ, "--full"],
            stdin=subprocess.DEVNULL, capture_output=True, text=True, env=env,
            timeout=FORGE_TIMEOUT, check=False)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode != 0 or "  truncated: false" not in result.stdout.splitlines():
        return None
    bodies = re.findall(r'^  body: "?fm-review-pr state=(\S*) head=(\S*?)"?$',
                        result.stdout, re.MULTILINE)
    if len(bodies) != 1:
        return None
    state, head = bodies[0]
    if state not in ("OPEN", "CLOSED", "MERGED"):
        return None
    if state == "OPEN" and not SHA.fullmatch(head):
        return None
    return {"state": state, "head": head}


def classify(rows, hosts, journal):
    seen = {}
    observed = {}
    for row in rows:
        if "invalid" in row:
            row.update(disposition="unknown", reason=row.pop("invalid"))
            continue
        pr = parse_url(row["pr"], hosts)
        if pr is None or not isinstance(row["head"], str) or not SHA.fullmatch(row["head"]):
            row.update(disposition="unknown",
                       reason="not an exact GitHub pull request URL on an allowed host and a 40-hex head")
            continue
        identity = pr_identity(pr)
        if identity not in observed:
            observed[identity] = observe(pr)
        live = observed[identity]
        key = (identity, row["head"])
        if live is not None and live["state"] != "OPEN":
            row.update(disposition="closed", reason=f"the pull request is {live['state'].lower()}")
        elif live is not None and live["head"] != row["head"]:
            row.update(disposition="superseded", reason="the pull request has moved to a newer head")
        elif journal is not None and (key in journal["invalid"] or identity in journal["invalid_prs"]):
            row.update(disposition="unknown", reason="a malformed review receipt names this pull request")
        elif journal is not None and (key + (row["base"],) in journal["native"] or key in journal["fixes"]):
            row.update(disposition="reviewed", reason="a review receipt already exists for this exact head")
        elif journal is None:
            row.update(disposition="unknown", reason="the review verdict journal is not this home's own record")
        elif journal["undecodable"]:
            row.update(disposition="unknown", reason="the review verdict journal has undecodable rows")
        elif live is None:
            row.update(disposition="unknown", reason="the live pull request state could not be read")
        else:
            duplicate_key = key + (row["candidate"],)
            first = seen.get(duplicate_key)
            if first is not None:
                row.update(disposition="duplicate", reason=f"same candidate as {first}")
            else:
                row.update(disposition="pending", reason="open on this head with no review yet")
                if not row["retired"]:
                    seen[duplicate_key] = row["source"]
    return rows


def render(rows, observed_at):
    print(f"review queue preview at {observed_at} (dry run; nothing launched)")
    if not rows:
        print("no pending reviews")
        return
    for row in rows:
        head = (row["head"] or "-")[:12] if isinstance(row["head"], str) else "-"
        print(f"{row['disposition']:<10} {row['source']}  {row['pr'] or '-'}  {head}  {row['reason']}")
    counts = {}
    for row in rows:
        counts[row["disposition"]] = counts.get(row["disposition"], 0) + 1
    skip = sum(counts.get(name, 0) for name in ("closed", "superseded", "reviewed", "duplicate"))
    print(f"total {len(rows)}: skip {skip}, pending {counts.get('pending', 0)}, unknown {counts.get('unknown', 0)}")


def main(argv):
    if "--help" in argv or "-h" in argv:
        print(__doc__.strip())
        return 0
    if argv:
        print("usage: fm-review-queue-preview.py", file=sys.stderr)
        return 2
    home = Path(os.environ.get("FM_HOME") or Path(__file__).resolve().parent.parent)
    state = home / "state"
    try:
        info = os.lstat(state)
        if not stat.S_ISDIR(info.st_mode):
            raise Unusable()
    except (OSError, Unusable):
        print("error: the selected home has no usable state directory", file=sys.stderr)
        return 1
    observed_at = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    try:
        rows = ticket_candidates(state)
    except Unusable:
        print("error: the selected home has no usable state directory", file=sys.stderr)
        return 1
    hosts = allowed_hosts(home)
    rows = classify(rows, hosts, read_journal(state, hosts))
    render(rows, observed_at)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
