#!/usr/bin/env python3
"""Worker token totals for one task, read from the harness's own transcripts.

Usage: fm-token-usage.py <task-meta-file> <state-dir> <task-id>

Prints one JSON value: {"source", "match", "sessions", "total"} for a claude or
codex task whose sessions are identified, else "unknown". Reads only.
bin/fm-cost-ledger.sh record is the caller; docs/cost-ledger.md owns the
matching and counting contract. FM_HOME names the supervising home, whose own
sessions are never taken for the task's.
"""
import json
import os
import re
import sys
from datetime import datetime
from pathlib import Path

CLAUDE_FIELDS = ("input_tokens", "output_tokens", "cache_read_input_tokens", "cache_creation_input_tokens")
CODEX_FIELDS = ("input_tokens", "cached_input_tokens", "output_tokens", "reasoning_output_tokens")
# A worker reads its brief, which names its inbox, within its first few turns.
HEAD_LINES = 200
# The end of any task's inbox path. Where it begins cannot be told from the text,
# because a home path may hold spaces, so Task.is_own checks what precedes it.
INBOX = re.compile(r"/state/[A-Za-z0-9][A-Za-z0-9._-]*\.inbox")


def rows(path):
    with open(path, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if isinstance(row, dict):
                yield row


def epoch(stamp):
    try:
        return datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp()
    except (AttributeError, ValueError):
        return None


def opening(path):
    """(working directory, start epoch, line up to the first inbox named) of a session file."""
    cwd = start = inbox = None
    with open(path, encoding="utf-8", errors="replace") as handle:
        for number, line in enumerate(handle):
            if number >= HEAD_LINES or (cwd and start and inbox):
                break
            if inbox is None:
                found = INBOX.search(line)
                inbox = line[:found.end()] if found else None
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if not isinstance(row, dict):
                continue
            payload = row.get("payload") if isinstance(row.get("payload"), dict) else {}
            cwd = cwd or row.get("cwd") or payload.get("cwd")
            start = start or epoch(row.get("timestamp"))
    return cwd, start, inbox


class Task:
    def __init__(self, meta_path, state, task_id):
        self.meta = {}
        for line in Path(meta_path).read_text(encoding="utf-8").splitlines():
            key, sep, value = line.partition("=")
            if sep:
                self.meta[key] = value
        generation = re.match(r"s(\d+)\.", self.meta.get("spawn_gen", ""))
        worktree = self.meta.get("worktree", "")
        if not generation or not worktree:
            raise ValueError("task record has no spawn time or worktree")
        self.spawned = int(generation.group(1))
        self.first_launch = min(self.spawned, first_launch(Path(state) / (task_id + ".launch-context.log")) or self.spawned)
        self.worktrees = {worktree, os.path.realpath(worktree)}
        self.inboxes = {os.path.join(p, task_id + ".inbox") for p in (os.path.abspath(state), os.path.realpath(state))}
        home = os.environ.get("FM_HOME") or os.path.dirname(os.path.abspath(state))
        self.homes = {home, os.path.realpath(home)}
        self.private_codex = Path(state) / (task_id + ".codex-home") / "sessions"

    def is_own(self, mention):
        """Whether the first inbox named is this task's, not a longer path ending like it."""
        for own in self.inboxes:
            # The path must start where text can start one: after a space, quote,
            # backtick, "=", "(", or a JSON-escaped newline or tab.
            if mention and mention.endswith(own) and re.search(r"(^|[\s\"'`=(]|\\[nrt])$", mention[:-len(own)]):
                return True
        return False

    def recent(self, paths):
        return sorted(p for p in paths if p.stat().st_mtime >= self.first_launch)

    def in_worktree(self, path):
        cwd, start, inbox = opening(path)
        if cwd not in self.worktrees or start is None:
            return False
        # A worktree slot is reused, so an earlier session counts only when it
        # is an earlier launch of this same task.
        return start >= self.spawned or (start >= self.first_launch and self.is_own(inbox))

    def names_inbox(self, path):
        cwd, start, inbox = opening(path)
        return self.is_own(inbox) and cwd not in self.homes and start is not None and start >= self.first_launch


def first_launch(log):
    try:
        with open(log, encoding="utf-8") as handle:
            stamp = epoch(handle.readline().split(" ", 1)[0])
    except OSError:
        return None
    return int(stamp) if stamp else None


def roots(*candidates):
    found = {}
    for path in candidates:
        if path and os.path.isabs(path) and os.path.isdir(path):
            found.setdefault(os.path.realpath(path), Path(path))
    return list(found.values())


def claude_sessions(task):
    user = os.path.expanduser("~")
    configured = [task.meta.get("account"), os.environ.get("CLAUDE_CONFIG_DIR"),
                  os.path.join(user, ".claude"), os.path.join(user, ".claude-2")]
    stores = roots(*(os.path.join(c, "projects") for c in configured if c))
    # Claude names a project folder after its directory, every other character a dash.
    folders = {re.sub(r"[^A-Za-z0-9]", "-", w) for w in task.worktrees}
    matched = [p for s in stores for f in folders for p in task.recent((s / f).glob("*.jsonl")) if task.in_worktree(p)]
    if matched:
        return "worktree", matched
    return "inbox", [p for s in stores for p in task.recent(s.glob("*/*.jsonl")) if task.names_inbox(p)]


def count_claude(sessions):
    replies = {}
    for session in sessions:
        subagents = sorted((session.with_suffix("") / "subagents").rglob("agent-*.jsonl"))
        for path in [session, *subagents]:
            for row in rows(path):
                message = row.get("message")
                if not isinstance(message, dict):
                    continue
                usage, identity = message.get("usage"), message.get("id")
                if not identity or not isinstance(usage, dict):
                    continue
                # One reply spans several lines that repeat its usage.
                best = replies.setdefault(identity, dict.fromkeys(CLAUDE_FIELDS, 0))
                for field in CLAUDE_FIELDS:
                    best[field] = max(best[field], int(usage.get(field) or 0))
    return {field: sum(reply[field] for reply in replies.values()) for field in CLAUDE_FIELDS}


def codex_sessions(task):
    private = sorted(task.private_codex.rglob("*.jsonl"))
    if private:
        return "private-home", private
    configured = [os.environ.get("CODEX_HOME"), os.path.join(os.path.expanduser("~"), ".codex")]
    stores = roots(*(os.path.join(c, "sessions") for c in configured if c))
    recent = [p for s in stores for p in task.recent(s.rglob("*.jsonl"))]
    matched = [p for p in recent if task.in_worktree(p)]
    if matched:
        return "worktree", matched
    return "inbox", [p for p in recent if task.names_inbox(p)]


def count_codex(sessions):
    total = dict.fromkeys(CODEX_FIELDS, 0)
    for path in sessions:
        best = dict.fromkeys(CODEX_FIELDS, 0)
        for row in rows(path):
            payload = row.get("payload")
            if not isinstance(payload, dict) or payload.get("type") != "token_count":
                continue
            info = payload.get("info")
            usage = info.get("total_token_usage") if isinstance(info, dict) else None
            if not isinstance(usage, dict):
                continue
            # A running total for the session: never add its readings together.
            for field in CODEX_FIELDS:
                best[field] = max(best[field], int(usage.get(field) or 0))
        for field in CODEX_FIELDS:
            total[field] += best[field]
    return total


READERS = {
    "claude": ("claude-transcripts", claude_sessions, count_claude),
    "codex": ("codex-sessions", codex_sessions, count_codex),
}


def main():
    if len(sys.argv) != 4:
        sys.stderr.write(__doc__)
        return 2
    task = Task(*sys.argv[1:4])
    result = "unknown"
    reader = READERS.get(task.meta.get("harness"))
    if reader:
        source, find, count = reader
        match, sessions = find(task)
        total = count(sessions)
        if any(total.values()):
            result = {"source": source, "match": match, "sessions": len(sessions), "total": total}
    print(json.dumps(result, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    sys.exit(main())
