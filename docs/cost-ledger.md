# Cost and quality ledger

The cost and quality ledger is an opt-in, append-only file that firstmate can query to compare harnesses and tasks on outcomes, intervention load, rework, worker token totals, and no-mistakes pipeline token totals when those are recorded separately.

## Turning it on and off

Create the presence flag `config/cost-ledger` in a firstmate home to turn the ledger on, and delete it to turn the ledger off.
The flag is local, gitignored, per home, and not inherited by secondmate homes.

While the flag is absent, teardown skips recording and the recorder exits before reading task metadata or the ledger.

## The file

The ledger is `data/cost-ledger.jsonl` in that home, in JSON Lines format: one JSON object per line, each ending in a newline.
Records are only ever appended, at most once per task incarnation (`task` plus `spawn_gen`).

Every record carries `v` (currently `1`), `task`, `spawn_gen`, `recorded_at` (UTC), `harness`, `model`, `effort`, `profile` (reserved, currently null), `kind`, `project`, `mode`, `outcome` (`done`, `failed`, or null), a `quality` object, a `spend` object, and a `timing` object.

The `quality` object counts status-line verbs from the task's status log at teardown: `needs_decision`, `blocked`, `paused`, `resolved`, and `rework` (extra terminal `done` or `failed` reports beyond the first).

The `spend` object holds worker harness tokens in `spend.worker` and pipeline tokens in `spend.pipeline`.
[Worker tokens](#worker-tokens) describes the first.
When `config/pipeline-spend` is also enabled and a matching pipeline-spend line exists for the same incarnation, `spend.pipeline` carries that tally or an unavailable reason; otherwise `spend.pipeline` is null.

The `timing` object carries `first_status_at`, `outcome_at`, and `duration_sec` derived from `[at=<epoch>]` stamps on status lines when present.

## Worker tokens

For a `claude` or `codex` task, `spend.worker` is an object with `source`, `match`, `sessions` (the number of session files identified), and `total`.
It is the string `"unknown"` for every other harness, when no session can be confidently identified, and when reading fails.
A reading failure never stops the record or the teardown.

| `source`             | `total` fields                                                                              |
| -------------------- | ------------------------------------------------------------------------------------------- |
| `claude-transcripts` | `input_tokens`, `output_tokens`, `cache_read_input_tokens`, `cache_creation_input_tokens`   |
| `codex-sessions`     | `input_tokens`, `cached_input_tokens`, `output_tokens`, `reasoning_output_tokens`           |

The two tools do not count alike: Codex `input_tokens` already includes the cached ones, while Claude reports cache reads and writes separately.

Claude transcripts are read from `~/.claude/projects`, `~/.claude-2/projects`, the task's recorded account directory, and `CLAUDE_CONFIG_DIR`, including each session's subagent files.
One reply is written as several lines that repeat its usage, so each message id counts once, taking the largest value of each field, across all files.

Codex sessions are read from the task's private home, `state/<id>.codex-home/sessions`; only when that holds none are `CODEX_HOME` and `~/.codex` searched.
Codex reports a running total, so each session file contributes its largest reading and readings are never added together.

`match` says how the sessions were identified:

- `private-home` means they came from the task's private Codex home.
- `worktree` means they started in the task's recorded worktree at or after the spawn; an earlier session from this task's first launch also qualifies when its opening lines name this task's inbox.
- `inbox` is the fallback when no session matches the worktree: sessions started at or after this task's first launch, outside the supervising home, whose opening lines name this task's `state/<id>.inbox` before any other task's.

Inbox matching cannot prove that a session is a worker when its working directory is outside the supervising home. A supervisor session in that situation can name the same inbox and be counted as worker spend; treat inbox-matched totals as potentially including supervisor usage.

## Query

Run `bin/fm-cost-ledger.sh query` from any directory with the home's environment variables set as usual.

Optional filters:

- `--harness <name>` limits to one harness.
- `--task <id>` limits to one task id.
- `--since <epoch>` drops records whose `recorded_at` is before that Unix time.

With `--json`, the command prints one object with schema `fm-cost-ledger-query.v1`, the matching `records`, and a `by_harness` summary of task counts, outcomes, and summed quality counters.
Without `--json`, it prints a tab-separated table of the matching rows.

## Limits

- Recording happens at ship and scout teardown only, while the task metadata file still exists.
- Worker tokens are collected for Claude and Codex only, and no dollar figure is computed; do not infer cross-harness costs from subscription quotas.
- A Codex relaunch rebuilds the task's private home, so the total covers the sessions since the last launch only.
- Status parsing uses the same leading-verb shape as the fleet activity ledger, without correlation-token stripping beyond `[at=...]` removal.
- There is no rotation; truncate `data/cost-ledger.jsonl` manually when you want a fresh file.

`bin/fm-cost-ledger.sh`'s header owns the writer mechanics and exact record schema.
