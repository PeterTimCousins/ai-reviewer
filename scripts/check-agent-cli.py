"""Exercise what an agent does after a commit: find its review, wait for it, and tell the outcomes apart."""
from datetime import datetime, timedelta, timezone
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

binary = str(Path(sys.argv[1]).resolve())
root = Path(__file__).resolve().parent.parent
now = datetime.now(timezone.utc)


def stamp(minutes_ago):
    return (now - timedelta(minutes=minutes_ago)).strftime("%Y-%m-%dT%H:%M:%SZ")


with tempfile.TemporaryDirectory(prefix="ai-reviewer-agent-cli-") as temporary:
    # A private home: the default config, the ledger and the locks are all found under it.
    home = Path(temporary).resolve()
    environment = dict(
        os.environ, CFFIXED_USER_HOME=str(home), HOME=str(home), AI_REVIEWER_DISABLE_APP_COMMANDS="1",
    )
    repo = home / "repo"
    repo.mkdir()
    git = ["git", "-C", str(repo), "-c", "user.name=check", "-c", "user.email=check@example.com"]
    subprocess.run([*git, "init", "-q", "-b", "main"], check=True)
    shas = []
    for name in ("one", "two", "three"):
        (repo / f"{name}.txt").write_text(name)
        subprocess.run([*git, "add", "."], check=True)
        subprocess.run([*git, "commit", "-q", "-m", f"feat: {name}"], check=True)
        shas.append(subprocess.run([*git, "rev-parse", "HEAD"], check=True, capture_output=True, text=True).stdout.strip())
    first, second, head = shas

    support = home / "Library/Application Support/com.ai-reviewer"
    (support / "review-locks").mkdir(parents=True)
    state_path = home / "state.json"
    config = json.loads((root / "config/local.example.json").read_text())
    config.update(repoPath=str(repo), statePath=str(state_path), reviewCachePath=str(home / "cache"), codexHome=str(home))
    (support / "config.json").write_text(json.dumps(config))
    (home / "Library/Logs/com.ai-reviewer").mkdir(parents=True)
    report_path = home / "report.md"
    report_path.write_text(
        "REVIEW sha:abc date:2026-01-01\nPROFILE: check\nAGENTS: bug\nFILES: three.txt\nVERDICT: WARN\n\n"
        "[80|bug] three.txt:1 - the file says three\n"
    )

    def write_state(reviewed=(), failed=(), request_id=None):
        temporary_state = state_path.with_suffix(".writing")
        temporary_state.write_text(json.dumps({
            "schemaVersion": 1,
            "reviewed": {f"{worktree}:{sha}": {
                "sha": sha, "shortSha": sha[:9], "worktreeID": worktree, "reviewedAt": stamp(minutes), "requestID": request_id,
                "bundlePath": "", "localReviewPath": "", "copiedReportPath": str(report_path),
            } for sha, minutes, worktree in reviewed},
            "failed": {f"{worktree}:{sha}": {
                "sha": sha, "shortSha": sha[:9], "worktreeID": worktree, "failedAt": stamp(minutes), "error": error,
            } for sha, minutes, worktree, error in failed},
            "skipped": {},
        }))
        temporary_state.replace(state_path)

    def run(*arguments, cwd=repo, expected_exit=0):
        result = subprocess.run([binary, *arguments], capture_output=True, text=True, env=environment, cwd=cwd)
        assert result.returncode == expected_exit, (arguments, result.returncode, result.stdout + result.stderr)
        return result

    def wait(*arguments, expected_exit=0):
        return json.loads(run("reviews", "wait", *arguments, "--json", expected_exit=expected_exit).stdout)

    def hold(path):
        path.touch()
        descriptor = os.open(path, os.O_RDWR)
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        return descriptor

    # No --config and no commit: the app's own config and the HEAD of the directory the agent is in.
    write_state()
    shown = json.loads(run("reviews", "show", "--json").stdout)
    assert (shown["sha"], shown["status"]) == (head, "pending"), shown
    assert json.loads(run("reviews", "show", "HEAD~1", "--json").stdout)["sha"] == second
    assert json.loads(run("reviews", "show", "main", "--json").stdout)["sha"] == head
    assert json.loads(run("status", "--json").stdout)["watcherRunning"] is False
    assert shown["execution"] is None
    original = (support / "config.json").read_bytes()
    for action in ("run", "rerun"):
        run("reviews", action, "HEAD", "--provider", "claude", "--model", "claude-sonnet-5-5",
            "--effort", "high", "--agent-model", "correctness=claude-opus-5-5",
            "--agent-effort", "correctness=medium")
        for invalid in [
            ("--provider", "missing"), ("--provider", "codex", "--model", "claude-sonnet-5-5"),
            ("--agent-model", "absent=gpt-6.1-sol"), ("--agent-effort", "correctness=unknown"),
            ("--agent-model", "correctness"), ("--provider", "cursor", "--effort", "high"),
            ("--model", "gpt-6-sol", "--model", "gpt-6-astra"),
            ("--agent-effort", "correctness=low", "--agent-effort", "correctness=medium"),
        ]:
            run("reviews", action, head, *invalid, expected_exit=1)
    run("reviews", "show", head, "--provider", "claude", expected_exit=1)
    assert (support / "config.json").read_bytes() == original
    assert not (support / "config.json.cli-backup").exists()
    outside = run("reviews", "show", cwd=home, expected_exit=1)
    assert "Run this inside the repository" in outside.stderr, outside.stderr
    assert "No review found" in run("reviews", "show", "0123456789abcdef", expected_exit=1).stderr

    # Nothing is watching, so waiting would never end: say so at once instead.
    report = wait("--timeout", "0", expected_exit=20)
    assert report["outcome"] == "blocked" and report["reviewer"]["watcherRunning"] is False, report
    assert "watcher is not running" in report["summary"], report

    # With a watcher, a commit that has not been started is simply not done yet.
    watcher = hold(support / "watcher.lock")
    report = wait("--timeout", "0", expected_exit=30)
    assert report["outcome"] == "timeout" and "not started yet" in report["summary"], report
    assert report["reviews"][0]["status"] == "pending" and report["reviewer"]["willReviewNewCommits"] is True, report

    # A review in progress holds the commit's lock.
    review_lock = hold(support / "review-locks" / f"{head}.lock")
    report = wait("--timeout", "0", expected_exit=30)
    assert report["reviews"][0]["status"] == "running" and "still running" in report["summary"], report
    os.close(review_lock)

    # The wait ends as soon as the result is in the ledger, and carries the verdict and findings.
    started = time.monotonic()
    waiting = subprocess.Popen(
        [binary, "reviews", "wait", "--timeout", "120", "--json"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=environment, cwd=repo,
    )
    time.sleep(2)
    assert waiting.poll() is None, "wait returned before the review finished"
    write_state(reviewed=[(head, 0, "main")])
    output, _ = waiting.communicate(timeout=60)
    assert waiting.returncode == 0 and time.monotonic() - started < 15, (waiting.returncode, output)
    report = json.loads(output)
    [review] = report["reviews"]
    assert report["outcome"] == "finished" and review["verdict"] == "WARN" and len(review["findings"]) == 1, report
    assert review["reportPath"] == str(report_path) and "1 finding" in report["summary"], report
    text = run("reviews", "wait").stdout
    assert text.startswith("finished: ") and "[80|bug] three.txt:1" in text and f"report: {report_path}" in text, text

    # Findings below 80 are still reported, leave the verdict at PASS, and are named for what they are.
    warned = report_path.read_text()
    report_path.write_text(
        "REVIEW sha:abc date:2026-01-01\nPROFILE: check\nAGENTS: quality\nFILES: three.txt\nVERDICT: PASS\n\n"
        "[40|quality] three.txt:1 - third copy of the same text\n[20|quality] two.txt:1 - name differs from its sibling\n"
    )
    report = wait()
    assert report["outcome"] == "finished" and report["reviews"][0]["verdict"] == "PASS", report
    assert len(report["reviews"][0]["findings"]) == 2 and "minor notes" in report["advice"], report
    report_path.write_text(warned)

    # Several commits in one call; one that failed makes the whole wait a failure with the way forward.
    write_state(reviewed=[(first, 60, "main"), (head, 5, "main")], failed=[(second, 30, "main", "claude exited with status 1")])
    report = wait(first, second, "HEAD", expected_exit=10)
    assert report["outcome"] == "failed" and [r["status"] for r in report["reviews"]] == ["completed", "failed", "completed"], report
    assert f"reviews rerun {second[:12]} --wait" in report["advice"], report
    assert report["reviews"][1]["failure"]["severity"] == "attention", report
    text = run("reviews", "wait", second, expected_exit=10).stdout
    assert text.startswith("failed: ") and "error: claude exited with status 1" in text, text

    # A failure that stops every review is a reason to stop, not to rerun.
    write_state(failed=[(head, 5, "main", "Claude Code is not authenticated for sandboxed reviews.")])
    report = wait(expected_exit=20)
    assert report["outcome"] == "blocked" and report["reviewer"]["health"] == "blocked", report
    assert "tell the user" in report["advice"], report

    # Busy for a moment is not a result: the wait goes on, and everything says why, when it is tried again and how to do that now.
    busy = "Claude is overloaded; the review will be retried later.\nAPI Error: 529"
    write_state(failed=[(head, 0, "main", busy)])
    report = wait("--timeout", "0", expected_exit=30)
    assert report["outcome"] == "timeout" and "held up" in report["summary"] and "too busy" in report["summary"], report
    assert report["reviewer"]["willReviewNewCommits"] and report["reviewer"]["heldUpBy"]["passing"], report
    failure = json.loads(run("reviews", "show", "--json").stdout)["failure"]
    assert (failure["severity"], failure["retryAt"]) == ("waiting", stamp(-1)), failure
    assert failure["rerun"] == f"reviews rerun {head[:12]} --wait" and "no need to rerun" in failure["advice"], failure
    text = run("reviews", "show").stdout
    assert "too busy" in text and f"To try now: `reviews rerun {head[:12]} --wait`" in text, text
    text = run("activity").stdout
    assert "held up by: overloaded" in text and "next try: " in text and "to try now: " in text, text
    os.close(watcher)
    report = wait("--timeout", "20", expected_exit=20)
    assert "watcher is not running" in report["summary"] and report["reviewer"]["heldUpBy"]["kind"] == "watcher-stopped", report
    watcher = hold(support / "watcher.lock")

    # Help is there wherever it is asked for.
    for asked in (["--help"], ["reviews", "--help"], ["reviews", "wait", "-h"], ["activity", "--help"]):
        assert run(*asked).stdout.startswith("Usage:"), asked

    # An older commit has the date it was committed, as in the window, not the one it was first written.
    dated = {**os.environ, "GIT_AUTHOR_DATE": "2025-01-02T03:04:05Z", "GIT_COMMITTER_DATE": "2025-06-07T08:09:10Z"}
    old = subprocess.run([*git, "commit-tree", "-m", "feat: old", f"{head}^{{tree}}"], check=True, capture_output=True, text=True, env=dated).stdout.strip()
    write_state(reviewed=[(old, 5, "gone")])
    shown = json.loads(run("reviews", "show", old, "--json").stdout)
    assert shown["subject"] == "feat: old" and shown["timestamp"].startswith("2025-06-07T08:09:10"), shown

    # A commit recorded under two worktrees is one review, not an ambiguity.
    write_state(reviewed=[(head, 5, "main")], failed=[(head, 30, "lane", "claude exited with status 1")])
    assert json.loads(run("reviews", "show", head, "--json").stdout)["status"] == "completed"
    assert wait(head)["outcome"] == "finished"

    # After asking for a rerun, the result that was already there does not count; the new one does.
    write_state(failed=[(second, 30, "main", "claude exited with status 1")], reviewed=[(head, 5, "main")])
    report = json.loads(run("reviews", "rerun", second, "--wait", "--timeout", "0", "--json", expected_exit=30).stdout)
    assert report["outcome"] == "timeout" and report["reviews"][0]["status"] == "failed", report
    assert not list(support.glob("queue-*.reply")), "timed out request left a receipt"
    rerun = subprocess.Popen(
        [binary, "reviews", "rerun", second, "--wait", "--timeout", "120", "--json"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=environment, cwd=repo,
    )
    time.sleep(2)
    assert rerun.poll() is None, "rerun --wait returned the old failure"
    write_state(reviewed=[(second, 0, "main"), (head, 5, "main")])
    time.sleep(3)
    assert rerun.poll() is None, "rerun --wait accepted another request's result"
    receipt, = support.glob("queue-*.reply")
    write_state(reviewed=[(second, 0, "main"), (head, 5, "main")], request_id=receipt.stem.removeprefix("queue-"))
    output, _ = rerun.communicate(timeout=60)
    assert rerun.returncode == 0 and json.loads(output)["reviews"][0]["status"] == "completed", (rerun.returncode, output)

    # The worktree it was asked for in can go before its turn comes. The result is still waited for.
    write_state(reviewed=[(head, 5, "main"), (second, 5, "lane")])
    rerun = subprocess.Popen(
        [binary, "reviews", "rerun", f"lane:{second}", "--wait", "--timeout", "60", "--json"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=environment, cwd=repo,
    )
    receipts = []
    while not receipts:
        time.sleep(0.1)
        receipts = list(support.glob("queue-*.reply"))
    time.sleep(2)
    write_state(reviewed=[(head, 5, "main")])
    time.sleep(3)
    assert rerun.poll() is None, rerun.communicate()
    write_state(reviewed=[(head, 5, "main"), (second, 0, "lane")], request_id=receipts[0].stem.removeprefix("queue-"))
    output, _ = rerun.communicate(timeout=60)
    assert rerun.returncode == 0 and json.loads(output)["reviews"][0]["ledgerKey"] == f"lane:{second}", (rerun.returncode, output)

    # Whoever asked for a new review hears that it failed, although the review from before is still there.
    write_state(reviewed=[(second, 5, "main"), (head, 5, "main")])
    rerun = subprocess.Popen(
        [binary, "reviews", "rerun", second, "--wait", "--timeout", "60", "--json"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=environment, cwd=repo,
    )
    receipts = []
    while not receipts:
        time.sleep(0.1)
        receipts = list(support.glob("queue-*.reply"))
    write_state(reviewed=[(second, 5, "main")], failed=[(second, 0, "main", "claude exited with status 1")])
    state = json.loads(state_path.read_text())
    state["failed"][f"main:{second}"]["requestID"] = receipts[0].stem.removeprefix("queue-")
    state_path.write_text(json.dumps(state))
    output, _ = rerun.communicate(timeout=60)
    report = json.loads(output)
    assert rerun.returncode == 10 and report["reviews"][0]["status"] == "failed", (rerun.returncode, output)
    shown = json.loads(run("reviews", "show", second, "--json").stdout)
    assert shown["status"] == "completed" and shown["findings"] and shown["laterRun"]["failure"]["kind"] == "review-failed", shown
    assert wait(second)["reviews"][0]["verdict"] == "WARN"

    assert not list(support.glob("queue-*.reply"))
    # The effective settings come from the saved result even when the bundle is gone.
    state = json.loads(state_path.read_text())
    settings = {"correctness": {"provider": "claude", "model": "claude-opus-5-5", "effort": "high"}}
    state["reviewed"][f"main:{second}"]["execution"] = settings
    state_path.write_text(json.dumps(state))
    assert json.loads(run("reviews", "show", second, "--json").stdout)["execution"] == settings
    assert wait(second)["reviews"][0]["execution"] == settings

    # A commit that is rewritten away while being waited for will never be reviewed.
    write_state()
    waiting = subprocess.Popen(
        [binary, "reviews", "wait", head, "--timeout", "120"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=environment, cwd=repo,
    )
    time.sleep(2)
    subprocess.run([*git, "reset", "-q", "--hard", second], check=True)
    write_state(reviewed=[(first, 60, "main")])
    _, errors = waiting.communicate(timeout=60)
    assert waiting.returncode == 1 and "no longer in a watched worktree" in errors, (waiting.returncode, errors)
    os.close(watcher)

    # Another project gets a ledger of its own, and the first one comes back with its own.
    other = home / "other"
    subprocess.run(["git", "init", "-q", "-b", "main", str(other)], check=True)
    subprocess.run(["git", "-C", str(other), *git[3:], "commit", "-q", "--allow-empty", "-m", "feat: other"], check=True)
    settings = support / "config.json"
    settings.write_text(json.dumps({key: value for key, value in config.items() if key != "statePath"}))
    ledgers = []
    for project in (repo, other, repo, other):
        run("config", "set", "repoPath", str(project))
        saved = json.loads(settings.read_text())
        assert saved["repoPath"] == str(project), saved
        ledgers.append(saved.get("statePath"))
    assert ledgers[0] is ledgers[2] is None and ledgers[1] and ledgers[1] == ledgers[3], ledgers
    assert json.loads(Path(ledgers[1]).read_text())["ignoreCommitsBefore"]
    run("config", "set", "repoPath", str(home / "nowhere"), expected_exit=1)
    assert json.loads(settings.read_text())["repoPath"] == str(other)
    run("config", "set", "statePath", str(state_path))
    run("config", "set", "repoPath", str(repo))
    assert json.loads(settings.read_text())["statePath"] == str(state_path), "a chosen ledger stays"

print("Agent command checks passed (default config, HEAD, wait outcomes and exit codes, rerun --wait, another project).")
