#!/usr/bin/env python3
"""Worker pre-tool guardrail. Read one JSON hook payload from stdin.

Usage: fm-worker-pretool-check.py [--root WORKTREE] [--cursor] [--kimi] [--polytoken]
Exit 2 blocks git worktree add/remove/prune/move; this is a tool-call seatbelt,
not an OS sandbox.
--kimi scopes the global hook to an authenticated Firstmate worker pointer.
--polytoken emits that harness's native allow outcome.
"""

import argparse
import json
import os
from pathlib import Path
import re
import shlex
import sys


def tokens(command):
    lexer = shlex.shlex(command, posix=True, punctuation_chars=";&|<>()\n")
    lexer.whitespace = " \t\r"
    lexer.whitespace_split = True
    lexer.commenters = "#"
    return list(lexer)


def git_words(words):
    """Skip Git global flags, including options with separate arguments."""
    i = 1
    while i < len(words) and words[i].startswith("-"):
        word = words[i]
        i += 1
        if word in {"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--config-env"}:
            i += 1
    return words[i:]


def strip_heredocs(command):
    """Split here-document bodies out of the command text.

    Returns (text, bodies): text keeps every operator and word outside the
    bodies, bodies lists each literal chunk a << or <<- operator feeds, so
    heredoc data with unbalanced quotes never breaks tokenisation.
    """
    out = []
    bodies = []
    pending = []
    quote = None
    i, n = 0, len(command)
    while i < n:
        ch = command[i]
        if quote:
            out.append(ch)
            if ch == "\\" and quote == '"' and i + 1 < n:
                out.append(command[i + 1])
                i += 2
                continue
            if ch == quote:
                quote = None
            i += 1
            continue
        if ch in {"'", '"'}:
            quote = ch
            out.append(ch)
            i += 1
            continue
        if ch == "\\" and i + 1 < n:
            out.append(ch)
            out.append(command[i + 1])
            i += 2
            continue
        if ch == "#" and (not out or out[-1] in " \t\n;&|<>()"):
            while i < n and command[i] != "\n":
                i += 1
            continue
        if ch == "<" and command.startswith("<<", i):
            if command.startswith("<<<", i):
                out.append("<<<")
                i += 3
                continue
            j = i + 2
            tabs = command.startswith("-", j)
            if tabs:
                j += 1
            while j < n and command[j] in " \t":
                j += 1
            if j < n and command[j] in {"'", '"'}:
                close = command.find(command[j], j + 1)
                if close == -1:
                    out.append(ch)
                    i += 1
                    continue
                delimiter = command[j + 1:close]
                j = close + 1
            else:
                end = j
                while end < n and command[end] not in " \t\n;&|<>()":
                    end += 1
                delimiter = command[j:end]
                j = end
            if delimiter:
                pending.append((delimiter.replace("\\", ""), tabs))
            out.append(command[i:j])
            i = j
            continue
        if ch == "\n" and pending:
            out.append(ch)
            i += 1
            for delimiter, tabs in pending:
                body_start = i
                while i < n:
                    body_stop = i
                    line_end = command.find("\n", i)
                    line, after = ((command[i:], n) if line_end == -1
                                   else (command[i:line_end], line_end + 1))
                    i = after
                    probe = line.lstrip("\t") if tabs else line
                    if probe.endswith("\r"):
                        probe = probe[:-1]
                    if probe == delimiter:
                        bodies.append(command[body_start:body_stop])
                        break
                else:
                    bodies.append(command[body_start:n])
            pending = []
            continue
        out.append(ch)
        i += 1
    return "".join(out), bodies


def shell_reason(command, cwd, depth=0):
    if depth > 8:
        return "shell nesting exceeds the worker guardrail limit"
    stripped, bodies = strip_heredocs(command)
    try:
        words = tokens(stripped)
    except ValueError:
        # Raw-text fallback when the lexer still cannot tokenise the command.
        if re.search(r"\bgit\b[^;\n&|]*\bworktree\s+(?:add|remove|prune|move)\b", command):
            return "workers cannot administer git worktrees"
        return None
    # Scan each command, including commands behind env, command, sudo and shell
    # operators. Quoted shell scripts are inspected recursively, never executed.
    for i, word in enumerate(words):
        if os.path.basename(word) == "git":
            args = git_words(words[i:])
            if len(args) >= 2 and args[0] == "worktree" and args[1] in {"add", "remove", "prune", "move"}:
                return "workers cannot administer git worktrees"
        if os.path.basename(word) in {"bash", "sh", "zsh", "dash", "fish"}:
            rest = words[i + 1:]
            for j, arg in enumerate(rest[:-1]):
                if arg.startswith("-") and "c" in arg:
                    reason = shell_reason(rest[j + 1], cwd, depth + 1)
                    if reason:
                        return reason
                    break
    # Heredoc bodies are data, but they can feed interpreters, so each
    # stripped body is inspected like a quoted shell script.
    for body in bodies:
        denied = shell_reason(body, cwd, depth + 1)
        if denied:
            return denied
    return None


def reason(payload, root):
    args = payload.get("tool_input", payload.get("toolInput", payload.get("input", {})))
    cwd = payload.get("cwd") or root or os.getcwd()
    if not isinstance(cwd, str):
        return "invalid worker hook working directory"
    if isinstance(args, dict):
        command = args.get("command", args.get("cmd"))
        if isinstance(command, list):
            command = shlex.join(command)
        if isinstance(command, str):
            return shell_reason(command, cwd)
    return None


def kimi_worker(payload):
    cwd = payload.get("cwd")
    if not isinstance(cwd, str):
        return False
    try:
        pointer = (Path(cwd) / ".fm-kimi-turnend").read_text().strip()
        if not re.fullmatch(r"token=fm\.[A-Za-z0-9]{12}", pointer):
            return False
        target = (Path.home() / ".kimi-code/fm-turn-end.d" / pointer[6:]).read_text().strip()
        return target.startswith("/") and target.endswith(".turn-ended")
    except OSError:
        return False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root")
    parser.add_argument("--cursor", action="store_true")
    parser.add_argument("--kimi", action="store_true")
    parser.add_argument("--polytoken", action="store_true")
    options = parser.parse_args()
    try:
        payload = json.load(sys.stdin)
        if not isinstance(payload, dict):
            raise ValueError("expected a JSON object")
        if options.kimi and not kimi_worker(payload):
            return 0
        denied = reason(payload, options.root)
    except (ValueError, OSError, TypeError) as error:
        denied = f"cannot validate worker tool call: {error}"
    if denied:
        print(f"blocked: {denied}. (a) ask firstmate to arrange the change (recommended); (b) continue within the assigned worktree and scope", file=sys.stderr)
        return 2
    if options.cursor:
        print('{"permission":"allow"}')
    elif options.polytoken:
        print('{"outcome":"allow"}')
    else:
        print("{}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
