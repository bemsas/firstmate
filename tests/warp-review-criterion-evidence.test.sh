#!/usr/bin/env bash
# Render the Phase 2 refute brief from a synthetic candidate and record a report that follows it.
#
# Offline: the forge is a stub and the supervisor's object store is filled from the
# fixture repository, so no fetch runs. The bug case runs where Linux bubblewrap is usable.
set -eu

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

exec python3 - "$ROOT" <<'PY'
import base64
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(sys.argv[1])
TASK = "task-a"
URL = "https://github.com/acme/widget/pull/7"
CRITERIA = "The value is two.\nThe module stays importable."
RUNNER = b"""#!/usr/bin/python3 -I
import json, sys
from pathlib import Path
fixed = Path("app.py").read_text() == "value = 2\\n"
print(json.dumps({"test": sys.argv[1], "tests_run": 1, "result": "pass" if fixed else "expected-failure"}))
sys.exit(0 if fixed else 10)
"""
REGRESSION = b"# synthetic pinned regression\n"
# Literal braces in the approved path must survive scaffold filling unchanged.
REGRESSION_PATH = "tests/{TASK}.test.py"


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def private(path, data):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    path.write_bytes(data)
    path.chmod(0o600)


def run(command, env, expected=0):
    result = subprocess.run(command, env=env, text=True, capture_output=True, timeout=180)
    assert result.returncode == expected, f"{command}: exit {result.returncode}\n{result.stdout}{result.stderr}"
    return result


def fixture(root, kind):
    repo, home = root / "repo", root / "home"
    env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
           "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
           "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid"}
    for name in ("FM_TASK_ID", "FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE", "FM_CONFIG_OVERRIDE", "FM_ROOT_OVERRIDE"):
        env.pop(name, None)

    def git(*args):
        return run(["git", "-C", str(repo), "-c", "core.hooksPath=/dev/null", *args], env).stdout.strip()

    repo.mkdir()
    git("init", "-q", "-b", "dev")
    (repo / "app.py").write_text("value = 1\n")
    git("add", "-A")
    git("commit", "-qm", "base")
    base = git("rev-parse", "HEAD")
    git("checkout", "-qb", f"fm/{TASK}")
    (repo / "app.py").write_text("value = 2\n")
    if kind == "bug":
        (repo / "tests").mkdir()
        (repo / REGRESSION_PATH).write_bytes(REGRESSION)
    git("add", "-A")
    git("commit", "-qm", "candidate")
    head = git("rev-parse", "HEAD")

    state = home / "state"
    private(state / f"{TASK}.meta", "".join(f"{line}\n" for line in (
        "kind=ship", "mode=direct-PR", f"project={repo}", f"worktree={repo}", f"branch=fm/{TASK}",
        "base_branch=dev", "spawn_gen=s100.200.300", "harness=claude", "model=claude-sonnet-4-6",
        "builder_history=s100.200.300:claude:claude-sonnet-4-6")).encode())
    private(state / f"{TASK}.status", f"done: PR {URL} head {head}\n".encode())
    policy = {"repo": "acme/widget", "base_branch": "dev", "base": base, "kind": kind,
              "allow": ["app.py", "tests/"], "tests": [], "criteria": CRITERIA}
    if kind == "bug":
        policy["regression"] = {"path": REGRESSION_PATH, "test_sha256": sha256(REGRESSION),
                                "runner_sha256": sha256(RUNNER)}
        private(home / "data" / TASK / "regression", RUNNER)
    private(home / "config" / "done-acceptance" / f"{TASK}.json", json.dumps(policy).encode())
    cache = state / f"{TASK}.acceptance-git"
    run(["git", "clone", "-q", "--bare", str(repo), str(cache)], env)
    cache.chmod(0o700)

    fake = root / "fake"
    fake.mkdir()
    pull = [URL, "acme/widget", "dev", "acme/widget", f"fm/{TASK}", head, "open", False]
    answers = [base64.b64encode(json.dumps(value).encode()).decode() for value in (pull, ["dev", base])]
    (fake / "gh-axi").write_text(
        "#!/usr/bin/env bash\n"
        f'case "$2" in */pulls/*) body={answers[0]} ;; *) body={answers[1]} ;; esac\n'
        "printf 'api_response:\\n  body: %s\\n  truncated: false\\n' \"$body\"\n")
    (fake / "gh-axi").chmod(0o755)
    env.update(FM_HOME=str(home), PATH=f"{fake}:{env['PATH']}")
    return env, home, repo, base, head


def render(env, scout="refute-scout"):
    result = run([str(ROOT / "bin" / "fm-done-check.sh"), "review-brief", TASK, URL, scout], env)
    return Path(result.stdout.strip().splitlines()[-1]).read_text()


def test_feature_brief_and_recorded_report():
    with tempfile.TemporaryDirectory(prefix="fm-criterion-") as directory:
        env, home, repo, base, head = fixture(Path(directory), "feature")
        brief = render(env)
        assert CRITERIA in brief
        for wanted in (
            f"- Refute {base} {head} merge\n- Refute {base} {head} fix\n",
            "Directly below the verdict line, write `Unverified required checks:`",
            "| Criterion | Required | Check and source | Observed result |",
            "one row per approved criterion",
            f"test, inspection or receipt that names head {head}",
            "`unverified`",
            "before choosing `merge`",
            "state why directly under that line",
            "merge-risk block",
            "If the evidence is unavailable, report blocked.",
            "The result applies only to these commits and carries no merge permission.",
        ):
            assert wanted in brief, f"brief lacks: {wanted}"
        assert "Supervisor regression receipt" not in brief

        # A report in the requested shape keeps the machine verdict readable,
        # and the same-provider scout is still rejected.
        scout, state = "refute-scout", home / "state"
        title = f"Refute {base} {head} merge"
        private(home / "data" / scout / "report.md", (
            f"{title}\nUnverified required checks: The module stays importable. (no import run)\n"
            "Merge holds because the diff changes only a literal.\n\n## Criterion evidence\n"
            "| Criterion | Required | Check and source | Observed result |\n|---|---|---|---|\n"
            f"| The value is two. | yes | inspection of app.py:1 at {head} | `value = 2` |\n"
            "| The module stays importable. | yes | none | unverified: no import run |\n").encode())
        private(state / f"{scout}.status", f"done: {title}\n".encode())
        ticket = sha256((state / f"{scout}.refute.json").read_bytes())
        record = [str(ROOT / "bin" / "fm-review-verdict.sh"), "refute", TASK, scout, head]

        def meta(harness, model):
            private(state / f"{scout}.meta", (
                f"kind=scout\nproject={repo}\nspawn_gen=s200.300.400\nrefute_context={ticket}\n"
                f"harness={harness}\nmodel={model}\n").encode())

        meta("claude", "claude-sonnet-4-6")
        assert "not independent" in run(record, env, expected=1).stderr
        meta("codex", "gpt-5.6-sol")
        run(record, env)
        row = json.loads((state / "review-verdicts.jsonl").read_text())
        assert (row["head"], row["verdict"]) == (head, "merge")


def bubblewrap_available():
    probe = ["bwrap", "--unshare-all", "--ro-bind", "/usr", "/usr", "--ro-bind", "/lib", "/lib",
             "--ro-bind-try", "/lib64", "/lib64", "--", "/usr/bin/true"]
    return shutil.which("bwrap") is not None and subprocess.run(probe, capture_output=True, timeout=30).returncode == 0


def test_bug_brief_carries_the_exact_head_regression_receipt():
    if not bubblewrap_available():
        print("# regression receipt case requires available bubblewrap namespaces")
        return
    with tempfile.TemporaryDirectory(prefix="fm-criterion-") as directory:
        env, _, _, base, head = fixture(Path(directory), "bug")
        brief = render(env)
        assert (f"Supervisor regression receipt: `{REGRESSION_PATH}` exited 10 (expected-failure) at base {base} "
                f"and 0 (pass) at head {head}.") in brief
        assert "covers only what that test asserts" in brief


if __name__ == "__main__":
    for name, case in list(globals().items()):
        if name.startswith("test_"):
            case()
            print(f"ok - {name}")
PY
