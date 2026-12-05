#!/usr/bin/env python3
"""Dry-run preview of the review queue: which pending reviews are worth a refill.

Usage: fm-review-queue-preview.py [--json] [--stdin]

Before a review refill spends reviewer time, this lists every pending review
and says whether it is still worth running, without launching, recording, or
changing anything.
Pending reviews are, by default, the selected home's prepared refute dispatch
records (state/<reviewer>.refute.json, written by bin/fm-done-acceptance.py
prepare), each pinned to one exact pull request URL and head.
With --stdin the caller supplies the queue instead, one `<pr-url> <40-hex-head>`
per line (blank lines and lines starting with # are skipped), which lets an
external refill runner preview the batch it is about to spend.

Each pending review gets exactly one disposition, first match wins:
  closed      the pull request is no longer open (closed or merged)
  superseded  the pull request's live head is not the pending review's head
  reviewed    the selected home's verdict journal already holds a valid review
              receipt for this exact pull request and head
  duplicate   an earlier pending review in this list has the same pull request
              and head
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
GitHub Enterprise hosts are accepted only when listed in the selected home's
own config/github-hosts, the same list fm_github_host_allowed in
bin/fm-pr-lib.sh owns.
Every record is opened without following a symlink and must be a regular file
with a single link owned by the caller, so a record linked in from another home
is unknown evidence, never a match.
Error messages never print local paths.

Review receipts follow the journal contract that bin/fm-review-verdict.sh
writes and bin/fm-done-acceptance.py journal_rows validates: an ordinary row
{pr, head, verdict merge|fix, reviewer} or a native refute row whose refute
object pins a candidate with the same pull request and head and a sha256 event.
A row naming the exact pull request and head that fails that contract makes
the pending review unknown; rows for other pull requests or hosts never affect
it, and an undecodable line leaves only otherwise-undecided reviews unknown.

Exit: 0 preview printed (rows may be unknown), 1 the selected home's state is
unusable, 2 usage error.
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
QUERY = ("query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name)"
         "{pullRequest(number:$number){state isDraft headRefOid}}}")
JQ = ('.data.repository.pullRequest | "fm-review-pr state=\\(.state // "")'
      ' draft=\\(.isDraft) head=\\(.headRefOid // "")"')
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
    path = home / "config" / "github-hosts"
    try:
        lines = owned_bytes(path, private=False).decode().splitlines()
    except (OSError, UnicodeDecodeError):
        return hosts
    return hosts | {line.lower() for line in lines if HOST.fullmatch(line)}


def parse_url(url, hosts):
    match = URL.fullmatch(url) if isinstance(url, str) else None
    if not match or "--" in match[2] or match[3] in (".", ".."):
        return None
    host, owner, repo, number = match.groups()
    host = host.lower()
    if host not in hosts:
        return None
    return {"host": host, "owner": owner.lower(), "repo": repo.lower(), "number": number}


def pr_identity(pr):
    return (pr["host"], pr["owner"], pr["repo"], pr["number"])


def ticket_candidates(state):
    rows = []
    for path in sorted(state.glob("*.refute.json")):
        reviewer = path.name[: -len(".refute.json")]
        source = f"ticket {reviewer}" if ID.fullmatch(reviewer) else "ticket (invalid name)"
        try:
            ticket = decode(owned_bytes(path, private=True))
            candidate = ticket["candidate"]
            if ticket.get("reviewer") != reviewer or not isinstance(candidate, dict):
                raise ValueError("ticket names another reviewer")
            rows.append({"source": source, "pr": candidate.get("pr"), "head": candidate.get("head")})
        except (OSError, ValueError, KeyError, TypeError, UnicodeDecodeError):
            rows.append({"source": source, "pr": None, "head": None,
                         "invalid": "the dispatch record is unreadable or not this home's own"})
    return rows


def stdin_candidates():
    rows = []
    for number, line in enumerate(sys.stdin.read().splitlines(), 1):
        text = line.strip()
        if not text or text.startswith("#"):
            continue
        fields = text.split()
        if len(fields) == 2:
            rows.append({"source": f"line {number}", "pr": fields[0], "head": fields[1]})
        else:
            rows.append({"source": f"line {number}", "pr": None, "head": None,
                         "invalid": "the line is not <pr-url> <head>"})
    return rows


def receipt_valid(row):
    if not (isinstance(row, dict) and isinstance(row.get("pr"), str) and isinstance(row.get("head"), str)
            and SHA.fullmatch(row["head"]) and row.get("verdict") in ("merge", "fix")
            and isinstance(row.get("reviewer"), str)):
        return False
    if "refute" not in row:
        return True
    refute = row["refute"]
    candidate = refute.get("candidate") if isinstance(refute, dict) else None
    return (isinstance(candidate, dict) and candidate.get("pr") == row["pr"]
            and candidate.get("head") == row["head"]
            and isinstance(refute.get("event"), str) and SHA256.fullmatch(refute["event"]) is not None)


def read_journal(state, hosts):
    """Return (receipts, invalid, undecodable) keyed by (pr, head), or None when unusable."""
    path = state / "review-verdicts.jsonl"
    if not os.path.lexists(path):
        return set(), set(), False
    try:
        data = owned_bytes(path, private=True)
    except OSError:
        return None
    receipts, invalid, undecodable = set(), set(), False
    for line in data.splitlines():
        if not line.strip():
            continue
        try:
            row = decode(line)
        except (ValueError, UnicodeDecodeError):
            undecodable = True
            continue
        pr = parse_url(row.get("pr"), hosts) if isinstance(row, dict) else None
        head = row.get("head") if isinstance(row, dict) else None
        key = (pr_identity(pr), head) if pr is not None and isinstance(head, str) else None
        if key is None:
            undecodable = True
        elif receipt_valid(row):
            receipts.add(key)
        else:
            invalid.add(key)
    return receipts, invalid, undecodable


def observe(pr):
    """One read-only query for a pull request's state, draft flag and live head; None when unknown."""
    env = {**os.environ, "GH_HOST": pr["host"]}
    try:
        result = subprocess.run(
            ["gh-axi", "api", "graphql", "-X", "POST", "--field", f"query={QUERY}",
             "--field", f"owner={pr['owner']}", "--field", f"name={pr['repo']}",
             "--field", f"number={pr['number']}", "--jq", JQ, "--full"],
            stdin=subprocess.DEVNULL, capture_output=True, text=True, env=env,
            timeout=FORGE_TIMEOUT, check=False)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode != 0 or "  truncated: false" not in result.stdout.splitlines():
        return None
    bodies = re.findall(r'^  body: "?fm-review-pr state=(\S*) draft=(\S*) head=(\S*?)"?$',
                        result.stdout, re.MULTILINE)
    if len(bodies) != 1:
        return None
    state, draft, head = bodies[0]
    if state not in ("OPEN", "CLOSED", "MERGED") or draft not in ("true", "false") or not SHA.fullmatch(head):
        return None
    return {"state": state, "draft": draft == "true", "head": head}


def classify(rows, hosts, journal):
    seen = {}
    observed = {}
    for row in rows:
        row.setdefault("live_head", None)
        row.setdefault("draft", None)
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
        first = seen.setdefault(key, row["source"])
        if live is not None:
            row.update(live_head=live["head"], draft=live["draft"])
        if live is not None and live["state"] != "OPEN":
            row.update(disposition="closed", reason=f"the pull request is {live['state'].lower()}")
        elif live is not None and live["head"] != row["head"]:
            row.update(disposition="superseded", reason="the pull request has moved to a newer head")
        elif journal is not None and key in journal[0]:
            row.update(disposition="reviewed", reason="a review receipt already exists for this exact head")
        elif first != row["source"]:
            row.update(disposition="duplicate", reason=f"same pull request and head as {first}")
        elif journal is None:
            row.update(disposition="unknown", reason="the review verdict journal is not this home's own record")
        elif key in journal[1]:
            row.update(disposition="unknown", reason="a malformed review receipt names this exact head")
        elif journal[2]:
            row.update(disposition="unknown", reason="the review verdict journal has undecodable rows")
        elif live is None:
            row.update(disposition="unknown", reason="the live pull request state could not be read")
        else:
            row.update(disposition="pending", reason="open on this head with no review yet")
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
    unknown_args = [arg for arg in argv if arg not in ("--json", "--stdin")]
    if unknown_args:
        print("usage: fm-review-queue-preview.py [--json] [--stdin]", file=sys.stderr)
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
    rows = stdin_candidates() if "--stdin" in argv else ticket_candidates(state)
    hosts = allowed_hosts(home)
    rows = classify(rows, hosts, read_journal(state, hosts))
    if "--json" in argv:
        print(json.dumps({"observed_at": observed_at, "reviews": rows}, sort_keys=True))
    else:
        render(rows, observed_at)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
