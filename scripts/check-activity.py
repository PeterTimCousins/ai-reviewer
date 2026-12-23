"""Exercise the `activity` command: how errors are classified, counted, resolved and cleared."""
from datetime import datetime, timedelta, timezone
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

binary = str(Path(sys.argv[1]).resolve())
root = Path(__file__).resolve().parent.parent
now = datetime.now(timezone.utc)


def stamp(minutes_ago):
    return (now - timedelta(minutes=minutes_ago)).strftime("%Y-%m-%dT%H:%M:%SZ")


with tempfile.TemporaryDirectory(prefix="ai-reviewer-activity-") as temporary:
    # A private home keeps the watcher log, the cleared-errors marker and the locks away from the real ones.
    home = Path(temporary).resolve()
    environment = dict(os.environ, CFFIXED_USER_HOME=str(home), HOME=str(home))
    repo = home / "repo"
    repo.mkdir()
    git = ["git", "-C", str(repo), "-c", "user.name=check", "-c", "user.email=check@example.com"]
    subprocess.run([*git, "init", "-q", "-b", "main"], check=True)
    shas = []
    for name in ("one", "two", "three", "four"):
        (repo / f"{name}.txt").write_text(name)
        subprocess.run([*git, "add", "."], check=True)
        subprocess.run([*git, "commit", "-q", "-m", f"feat: {name}"], check=True)
        shas.append(subprocess.run([*git, "rev-parse", "HEAD"], check=True, capture_output=True, text=True).stdout.strip())

    state_path = home / "state.json"
    config = json.loads((root / "config/local.example.json").read_text())
    config.update(repoPath=str(repo), statePath=str(state_path), reviewCachePath=str(home / "cache"), codexHome=str(home))
    config_path = home / "config.json"
    config_path.write_text(json.dumps(config))
    log_path = home / "Library/Logs/com.ai-reviewer/watcher.log"
    log_path.parent.mkdir(parents=True)

    def write_state(reviewed=(), failed=()):
        state_path.write_text(json.dumps({
            "schemaVersion": 1,
            "reviewed": {sha: {
                "sha": sha, "shortSha": sha[:9], "worktreeID": "main", "reviewedAt": stamp(minutes),
                "bundlePath": "", "localReviewPath": "", "copiedReportPath": "",
            } for sha, minutes in reviewed},
            "failed": {sha: {
                "sha": sha, "shortSha": sha[:9], "worktreeID": "main", "failedAt": stamp(minutes), "error": error,
                "busySince": stamp(*since) if since else None,
            } for sha, minutes, error, *since in failed},
            "skipped": {},
        }))

    def write_log(*entries):
        log_path.write_text("".join(
            f"{stamp(minutes)} status={status} running=true head={shas[0]} review= error={error}\n"
            for minutes, status, error in entries
        ))

    def activity(expected_exit=0):
        result = subprocess.run(
            [binary, "activity", "--config", str(config_path), "--json", "--check"],
            capture_output=True, text=True, env=environment,
        )
        assert result.returncode == expected_exit, (result.returncode, result.stdout + result.stderr)
        return json.loads(result.stdout)

    # Nothing has happened: healthy, but nothing is watching, so new commits will not be reviewed.
    write_state()
    write_log()
    report = activity()
    assert report["health"] == "ok" and report["errors"] == [], report
    assert report["watcher"]["running"] is False and report["willReviewNewCommits"] is False, report
    assert report["watcher"]["worktrees"] == 1, report

    # A worktree deleted mid-check is noise: grouped across paths, counted, and never a reason to stop.
    write_state(reviewed=[(shas[0], 5)])
    write_log(*[
        (minutes, "Review failed", f"fatal: cannot change to '/worktrees/gone-{minutes}': No such file or directory")
        for minutes in (300, 200, 100)
    ])
    report = activity()
    assert report["health"] == "ok", report
    [error] = report["errors"]
    assert (error["kind"], error["severity"], error["count"], error["needsAction"]) == ("worktree-removed", "transient", 3, False), error
    assert report["errorCounts"] == {"blocking": 0, "needsAction": 0, "waiting": 0, "transient": 3, "resolved": 0}, report

    # One review that did not finish asks for a rerun and names the commit; everything else carries on.
    write_log()
    write_state(reviewed=[(shas[0], 5)], failed=[(shas[1], 30, "claude exited with status 1")])
    report = activity(expected_exit=10)
    [error] = report["errors"]
    assert report["health"] == "attention" and error["severity"] == "attention" and error["sha"] == shas[1], report
    assert f"reviews rerun {shas[1][:12]}" in error["advice"] and "feat: two" in error["title"], error

    # Three failures in a row with no success since means the engine itself is broken.
    write_state(reviewed=[(shas[0], 500)], failed=[(sha, minutes, "claude exited with status 1") for sha, minutes in zip(shas[1:], (30, 20, 10))])
    report = activity(expected_exit=20)
    assert report["health"] == "blocked" and report["consecutiveFailedReviews"] == 3, report

    # A sign-in failure blocks every review until a review succeeds again; then only the rerun is left.
    write_state(failed=[(shas[1], 30, "Claude Code is not authenticated for sandboxed reviews.")])
    report = activity(expected_exit=20)
    assert report["health"] == "blocked" and report["errors"][0]["kind"] == "sign-in", report
    assert report["errors"][0]["severity"] == "blocking" and "Providers" in report["summary"], report
    write_state(reviewed=[(shas[0], 5)], failed=[(shas[1], 30, "Claude Code is not authenticated for sandboxed reviews.")])
    report = activity(expected_exit=10)
    assert report["errors"][0]["severity"] == "attention" and "looks fixed" in report["errors"][0]["advice"], report

    # A watcher-level blocker is resolved once a review has succeeded after it.
    license = "You have not agreed to the Xcode license agreements."
    write_state(reviewed=[(shas[0], 500)])
    write_log((60, "Watcher poll failed", license), (50, "Watching 1 worktree", license))
    report = activity(expected_exit=20)
    assert report["errors"][0]["kind"] == "xcode-license" and report["errors"][0]["count"] == 1, report
    write_state(reviewed=[(shas[0], 5)])
    report = activity()
    assert report["health"] == "ok" and report["errors"][0]["resolved"] is True, report

    # A review that was run by hand on another engine says nothing about the one in use.
    write_state(reviewed=[(shas[0], 5)], failed=[(sha, minutes, "claude exited with status 1") for sha, minutes in zip(shas[1:], (30, 20, 10))])
    state = json.loads(state_path.read_text())
    for record in state["reviewed"].values():
        record["execution"] = {"one": {"provider": "openrouter", "model": "a/b"}}
    state_path.write_text(json.dumps(state))
    report = activity(expected_exit=20)
    assert report["consecutiveFailedReviews"] == 3 and report["lastSuccessfulReviewAt"] is None, report

    # A failed check has passed as soon as a later one works, even if no commit has needed a review since.
    write_state(reviewed=[(shas[0], 500)])
    write_log((60, "Watcher poll failed", "Invalid config: the file is not valid JSON"), (50, "Watching 1 worktree", ""))
    report = activity()
    assert report["health"] == "ok" and report["errors"][0]["resolved"] is True, report
    write_log((60, "Watching 1 worktree", ""), (50, "Watcher poll failed", "Invalid config: the file is not valid JSON"))
    assert activity(expected_exit=20)["errors"][0]["kind"] == "configuration"
    write_log()

    # What a specialist wrote about the code must not be taken for an engine problem.
    answer = "tests returned neither findings nor NO_ISSUES: the quota check returns 401 unauthorized"
    write_state(reviewed=[(shas[0], 500)], failed=[(shas[1], 30, answer)])
    [error] = activity(expected_exit=10)["errors"]
    assert error["kind"] == "review-failed" and "tries it again" in error["advice"], error
    # Neither is the name of a branch, a folder or an agent.
    incomplete = "1 of 9 specialists did not finish ({0}), so the review is incomplete.\n{0}: {1}"
    log = "log: /cache/{0}-abc123/agent-1-bug.log"
    for expected, answer in (
        ("review-failed", "codex exited with status 1\n" + log.format("lane-ebay-rate-limit")),
        ("review-failed", "claude exited with status 1 without a result\n" + log.format("fix-quota-report") + "\nIt stumbled"),
        ("review-failed", "unauthorized-access returned neither findings nor NO_ISSUES: I looked at it"),
        ("review-failed", incomplete.format("quota", "quota returned nothing.")),
        ("timeout", incomplete.format("rate-limits", "claude timed out after 1800 seconds")),
        ("timeout", "git timed out after 30s: git -C /worktrees/overloaded status"),
        # What the engine itself says after them still counts.
        ("usage-limit", "codex exited with status 1\n" + log.format("main") + "\nERROR: You've hit your usage limit."),
        ("sign-in", incomplete.format("bug", "Claude Code is not authenticated for sandboxed reviews.")),
    ):
        write_state(reviewed=[(shas[0], 500)], failed=[(shas[1], 1, answer)])
        [error] = activity(expected_exit=20 if expected in ("usage-limit", "sign-in") else 10)["errors"]
        assert error["kind"] == expected, (expected, error)
    write_log((60, "Watcher poll failed", license), (50, "Watching 1 worktree", license))

    # Clearing hides what was recorded so far and nothing after it.
    write_state(reviewed=[(shas[0], 500)], failed=[(shas[1], 30, "claude exited with status 1")])
    activity(expected_exit=20)
    cleared = subprocess.run(
        [binary, "activity", "--config", str(config_path), "dismiss-errors"],
        capture_output=True, text=True, env=environment,
    )
    assert cleared.returncode == 0, cleared.stdout + cleared.stderr
    assert (home / "Library/Application Support/com.ai-reviewer/activity.json").exists()
    report = activity()
    assert report["health"] == "ok" and report["errors"] == [] and report["errorsDismissedBefore"], report
    write_state(reviewed=[(shas[0], 500)], failed=[(shas[1], 30, "old"), (shas[2], -1, "claude timed out after 900 seconds")])
    report = activity(expected_exit=10)
    [error] = report["errors"]
    assert error["sha"] == shas[2] and error["kind"] == "timeout", report

    # Without the project folder nothing is reviewed, whatever else is well.
    saved = config_path.read_text()
    write_state(reviewed=[(shas[0], 5)])
    config_path.write_text(json.dumps(dict(json.loads(saved), repoPath=str(home / "moved away"))))
    report = activity(expected_exit=20)
    assert report["health"] == "blocked" and "moved away" in report["summary"] and not report["willReviewNewCommits"], report
    config_path.write_text(saved)

    # Being busy for a moment holds reviews up, but they carry on by themselves: say why and when, and do not call it blocked.
    # The log still has an earlier try, in other words.
    busy = "Claude is overloaded; the review will be retried later.\nAPI Error: 529"
    lock = os.open(home / "Library/Application Support/com.ai-reviewer/watcher.lock", os.O_RDWR | os.O_CREAT)
    fcntl.flock(lock, fcntl.LOCK_EX)
    write_log((-1, "Review failed", "Claude is overloaded; the review will be retried later. Ray 1"))
    for error in (busy, "ERROR: 529 overloaded_error"):
        write_state(reviewed=[(shas[0], 500)], failed=[(shas[1], 0, error)])
        report = activity(expected_exit=10)
        [error, earlier] = report["errors"]
        assert (error["kind"], error["severity"], error["needsAction"]) == ("overloaded", "waiting", False), error
        assert "limit" not in error["advice"] and earlier["severity"] == "transient", report
        held = report["heldUpBy"]
        assert report["willReviewNewCommits"] and held["passing"] and "too busy" in held["reason"], report
        assert (held["retryAt"], held["rerun"]) == (stamp(-1), f"reviews rerun {shas[1][:12]} --wait"), held
    # Three at once are still one moment.
    write_state(failed=[(sha, 0, busy) for sha in shas[1:]])
    assert activity(expected_exit=10)["consecutiveFailedReviews"] == 0
    # The longer it lasts the longer the wait, and after ten minutes it is out of order.
    write_state(reviewed=[(shas[0], 500)], failed=[(shas[1], 1, busy, 5)])
    held = activity(expected_exit=10)["heldUpBy"]
    assert (held["since"], held["retryAt"]) == (stamp(5), stamp(-3)), held
    write_state(reviewed=[(shas[0], 500)], failed=[(shas[1], 1, busy, 12)])
    report = activity(expected_exit=20)
    assert report["health"] == "blocked" and not report["willReviewNewCommits"] and not report["heldUpBy"]["passing"], report
    assert report["heldUpBy"]["retryAt"] == stamp(-10) and "too busy" in report["summary"], report
    # Any other reason is named as well.
    write_state(reviewed=[(shas[0], 500)], failed=[(shas[1], 1, "Claude usage limit reached; the review will be retried later.")])
    held = activity(expected_exit=20)["heldUpBy"]
    assert (held["kind"], held["retryAt"]) == ("usage-limit", stamp(-14)) and "reached its limit" in held["reason"], held
    os.close(lock)
    assert activity(expected_exit=20)["heldUpBy"]["kind"] == "watcher-stopped"
    write_log()

    # What holds up every review cannot be cleared away while it is still going on.
    limit = "Claude usage limit reached; the review will be retried later."
    clear = [binary, "activity", "--config", str(config_path), "dismiss-errors"]
    for minutes, blocked in ((1, True), (40, False)):
        write_state(reviewed=[(shas[0], 500)], failed=[(shas[1], minutes, limit)])
        subprocess.run(clear, check=True, capture_output=True, env=environment)
        assert activity(expected_exit=20 if blocked else 0)["health"] == ("blocked" if blocked else "ok")
    write_state(reviewed=[(shas[0], 500)], failed=[(shas[1], 30, "old"), (shas[2], -1, "claude timed out after 900 seconds")])

    text = subprocess.run(
        [binary, "activity", "--config", str(config_path)], capture_output=True, text=True, env=environment,
    ).stdout
    assert "health: attention" in text and "action: " in text and "watcher: stopped" in text, text

print("Activity checks passed (classification, grouping, resolution, health exit codes, clearing).")
