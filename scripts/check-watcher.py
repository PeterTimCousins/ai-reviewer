"""Run the real watcher against a throwaway home, a scratch repository and a pretend review engine.

Every scenario gets a home of its own, so they run side by side. No network, no real engine, no real settings.
"""
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import traceback

binary = str(Path(sys.argv[1]).resolve())
root = Path(__file__).resolve().parent.parent

# One specialist per call. `mode-<agent>` or `mode` in the control folder says how it behaves.
ENGINE = r"""#!/bin/bash
control='@CONTROL@'
agent=$(basename "$(dirname "$TMPDIR")"); agent=${agent#*-}
mode=$(cat "$control/mode-$agent" 2>/dev/null || cat "$control/mode" 2>/dev/null || echo ok)
echo "$agent $(basename "$PWD") $mode" >> "$control/calls"
result() { printf '{"type":"result","subtype":"success","is_error":%s,"result":"%s"}\n' "$1" "$2"; }
case "$mode" in
  early) exit 3 ;;
  fail) cat > /dev/null; echo "engine broke" >&2; exit 3 ;;
  hang) (exec -a "@MARK@" sleep 300) & cat > /dev/null; wait ;;
  slow*) cat > /dev/null; sleep "${mode#slow}"; result false NO_ISSUES ;;
  limit) cat > /dev/null; result true "You've hit your session limit, resets 5pm" ;;
  garbage) cat > /dev/null; result false "I could not open the diff." ;;
  finding) cat > /dev/null; result false "[85] file.txt:1 the text is wrong" ;;
  *) cat > /dev/null; result false NO_ISSUES ;;
esac
"""


class Setup:
    def __init__(self, home, **settings):
        self.home = Path(home).resolve()
        self.mark = f"pretend-engine-{self.home.name}"
        self.control = self.home / "control"
        self.control.mkdir(parents=True)
        engine = self.home / ".local/bin/claude"
        engine.parent.mkdir(parents=True)
        engine.write_text(ENGINE.replace("@CONTROL@", str(self.control)).replace("@MARK@", self.mark))
        engine.chmod(0o755)
        self.environment = dict(
            os.environ, CFFIXED_USER_HOME=str(self.home), HOME=str(self.home), AI_REVIEWER_DISABLE_APP_COMMANDS="1",
            AI_REVIEWER_KEYCHAIN=str(self.home / "none.keychain-db"), CLAUDE_CODE_OAUTH_TOKEN="pretend",
        )
        self.repo = self.home / "repo"
        self.repo.mkdir()
        self.git("init", "-q", "-b", "main")

        profile = json.loads((root / "profiles/default-review.json").read_text())
        profile["agents"] = [dict(profile["agents"][index], id=name) for index, name in enumerate(["one", "two", "three"])]
        profile["defaultModel"] = None
        for agent in profile["agents"]:
            agent["model"] = None
        (self.home / "profile.json").write_text(json.dumps(profile))
        self.support = self.home / "Library/Application Support/com.ai-reviewer"
        self.support.mkdir(parents=True)
        self.config_path = self.support / "config.json"
        self.state_path = self.home / "state.json"
        config = json.loads((root / "config/local.example.json").read_text())
        config.update(
            repoPath=str(self.repo), statePath=str(self.state_path), reviewCachePath=str(self.home / "cache"),
            codexHome=str(self.home), aiProvider="claude", reviewProfilePath=str(self.home / "profile.json"),
            instructionSet=None, pollIntervalSeconds=1, retryFailedAfterSeconds=3600, maxParallelReviews=3,
            maxParallelCommitReviews=1, maxDiffBytes=1_000_000,
        )
        config.update(settings)
        self.config_path.write_text(json.dumps(config))
        self.watcher = None

    def git(self, *arguments, cwd=None):
        return subprocess.run(
            ["git", "-C", str(cwd or self.repo), "-c", "user.name=check", "-c", "user.email=check@example.com",
             "-c", "commit.gpgsign=false", *arguments], check=True, capture_output=True, text=True, env=self.environment,
        ).stdout.strip()

    def commit(self, text, message="feat: change", cwd=None):
        path = (cwd or self.repo) / "file.txt"
        path.write_text(text)
        self.git("add", ".", cwd=cwd)
        self.git("commit", "-q", "-m", message, cwd=cwd)
        return self.git("rev-parse", "HEAD", cwd=cwd)

    def mode(self, value, agent=None):
        (self.control / (f"mode-{agent}" if agent else "mode")).write_text(value)

    def calls(self, sha=None):
        path = self.control / "calls"
        lines = [line.split() for line in path.read_text().splitlines()] if path.exists() else []
        return Counter(agent for agent, bundle, _ in lines if sha is None or sha[:7] in bundle)

    def start(self):
        self.output = open(self.home / "watch.log", "a")
        self.watcher = subprocess.Popen([binary, "watch"], stdout=self.output, stderr=self.output, env=self.environment)

    def stop(self, how=signal.SIGTERM):
        if self.watcher and self.watcher.poll() is None:
            self.watcher.send_signal(how)
            self.watcher.wait(timeout=10)
        return self.watcher.returncode if self.watcher else None

    def state(self):
        empty = {"reviewed": {}, "failed": {}, "skipped": {}}
        return {**empty, **json.loads(self.state_path.read_text())} if self.state_path.exists() else empty

    def of(self, kind, sha):
        return [record for record in self.state()[kind].values() if record["sha"] == sha]

    def until(self, what, condition, seconds=40):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            if condition():
                return
            assert self.watcher is None or self.watcher.poll() is None, f"the watcher died waiting for: {what}"
            time.sleep(0.1)
        raise AssertionError(f"never happened: {what}\nstate: {self.state()}\ncalls: {self.calls()}")

    def reviewed(self, sha, seconds=40):
        self.until(f"{sha[:7]} reviewed", lambda: self.of("reviewed", sha), seconds)
        assert not self.of("failed", sha), self.state()

    def failed(self, sha, seconds=40):
        self.until(f"{sha[:7]} failed", lambda: self.of("failed", sha), seconds)
        return self.of("failed", sha)[0]

    def engines_left(self):
        return subprocess.run(["pgrep", "-f", self.mark], capture_output=True, text=True).stdout.split()

    def activity(self):
        result = subprocess.run([binary, "activity", "--json"], capture_output=True, text=True, env=self.environment)
        return json.loads(result.stdout)


def incomplete_review(home):
    """A specialist that fails makes the review fail, never pass, and only that one is asked again."""
    s = Setup(home, retryFailedAfterSeconds=3)
    s.mode("finding", "one")
    s.mode("fail", "two")
    sha = s.commit("a")
    s.start()
    failure = s.failed(sha)
    assert "1 of 3 specialists did not finish (two)" in failure["error"], failure
    assert not s.of("reviewed", sha) and s.calls() == {"one": 1, "two": 2, "three": 1}, s.calls()
    s.mode("ok", "two")
    s.reviewed(sha)
    assert s.calls() == {"one": 1, "two": 3, "three": 1}, s.calls()
    report = Path(s.of("reviewed", sha)[0]["copiedReportPath"]).read_text()
    assert "VERDICT: " in report and "file.txt:1" in report and "PASS" not in report, report
    assert s.activity()["health"] == "ok", s.activity()


def unusable_answer(home):
    s = Setup(home)
    s.mode("garbage", "three")
    sha = s.commit("a")
    s.start()
    assert "neither findings nor NO_ISSUES" in s.failed(sha)["error"]
    assert s.activity()["health"] == "attention", s.activity()


def engine_quits_early(home):
    """The prompt is far larger than a pipe holds; an engine that never reads it must not take the watcher down."""
    s = Setup(home)
    s.mode("early")
    sha = s.commit("long line of text\n" * 12_000)
    s.start()
    s.failed(sha)
    s.mode("ok")
    later = s.commit("short")
    s.reviewed(later)


def engine_hangs(home):
    s = Setup(home, codexTimeoutSeconds=30)
    s.mode("hang", "two")
    sha = s.commit("a")
    s.start()
    s.until("the engine to start", s.engines_left)
    assert "timed out after 30 seconds" in s.failed(sha, 55)["error"]
    assert s.calls()["two"] == 1, "a timeout was tried again at once"
    s.until("its helpers to be stopped", lambda: not s.engines_left(), 8)


def usage_limit(home):
    """One review finds the limit. The others wait instead of failing one by one, and all of them are done later."""
    s = Setup(home, retryFailedAfterSeconds=6, maxParallelReviews=1)
    s.mode("limit")
    s.commit("0")
    s.start()
    s.failed(s.git("rev-parse", "HEAD"))
    shas = [s.commit(str(number)) for number in range(1, 5)]
    time.sleep(2.5)
    assert sum(s.calls().values()) == 1 and len(s.state()["failed"]) == 1, (s.calls(), s.state())
    assert s.activity()["health"] == "blocked", s.activity()
    s.mode("ok")
    for sha in shas + [s.git("rev-parse", "HEAD~4")]:
        s.reviewed(sha)
    s.until("health to recover", lambda: s.activity()["health"] == "ok", 5)


def shared_commit(home):
    """Two worktrees on one commit get one review, and merges and marked commits get none."""
    s = Setup(home, watchAllWorktrees=True, maxParallelCommitReviews=3)
    first = s.commit("a")
    s.git("worktree", "add", "-q", "-b", "side", str(s.home / "side"))
    s.start()
    s.reviewed(first)
    marked = s.commit("b", message="chore: x [skip-review]")
    side = s.commit("c", cwd=s.home / "side")
    s.git("merge", "-q", "--no-ff", "-X", "ours", "-m", "merge", "side")
    merge = s.git("rev-parse", "HEAD")
    s.reviewed(side)
    s.until("skips", lambda: s.of("skipped", merge) and s.of("skipped", marked))
    time.sleep(1.5)
    assert s.calls() == {"one": 2, "two": 2, "three": 2}, s.calls()
    assert len(s.of("reviewed", first)) == len(s.of("reviewed", side)) == 1


def stopped_midway(home):
    """Quitting or crashing during a review is not a failure, leaves no engine behind and loses nothing."""
    s = Setup(home)
    s.mode("hang", "two")
    quit_during = s.commit("a")
    s.start()
    s.until("the engine to start", s.engines_left)
    began = time.monotonic()
    code, took = s.stop(), time.monotonic() - began
    assert code == 0 and took < 4, f"exit code {code} after {took:.1f}s"
    s.watcher = None
    s.until("engines to end with the watcher", lambda: not s.engines_left(), 5)
    assert not s.state()["failed"], s.state()
    s.mode("ok", "two")
    s.start()
    s.reviewed(quit_during)
    s.mode("slow3", "two")
    crash_during = s.commit("b")
    s.until("the second review", lambda: s.calls()["two"] == 3)
    s.stop(signal.SIGKILL)
    s.mode("ok", "two")
    s.start()
    s.reviewed(crash_during)


def removed_worktree(home):
    s = Setup(home, watchAllWorktrees=True, retryFailedAfterSeconds=2)
    s.reviewed_first = s.commit("a")
    s.start()
    s.reviewed(s.reviewed_first)
    side = s.home / "side"
    s.git("worktree", "add", "-q", "-b", "side", str(side))
    s.mode("slow3", "two")
    sha = s.commit("b", cwd=side)
    s.until("its review to start", lambda: s.calls()["two"] == 2)
    s.git("worktree", "remove", "--force", str(side))
    s.reviewed(sha)
    # A failed commit whose worktree is gone is still reviewed, because its branch is still there.
    s.git("worktree", "add", "-q", str(side), "side")
    s.mode("fail", "two")
    orphan = s.commit("c", cwd=side)
    s.failed(orphan)
    s.git("worktree", "remove", "--force", str(side))
    s.mode("ok", "two")
    s.reviewed(orphan)


def commits_during_a_review(home):
    s = Setup(home, maxParallelCommitReviews=2)
    s.mode("slow8", "one")
    slow = s.commit("a")
    s.start()
    s.until("the slow review", lambda: s.calls()["one"] == 1)
    s.mode("ok", "one")
    quick = s.commit("b")
    s.reviewed(quick, 6)
    assert not s.of("reviewed", slow), "the quick one waited for the slow one"
    s.reviewed(slow)


def quiet_when_idle(home):
    """Once everything is reviewed the watcher does next to nothing, and it survives a broken config."""
    s = Setup(home)
    sha = s.commit("a")
    s.start()
    s.reviewed(sha)
    time.sleep(2)

    def cpu_seconds():
        shown = subprocess.run(["ps", "-o", "time=", "-p", str(s.watcher.pid)], capture_output=True, text=True).stdout
        minutes, seconds = shown.strip().split(":")
        return int(minutes) * 60 + float(seconds)

    log = s.home / "Library/Logs/com.ai-reviewer/watcher.log"
    before, written, logged = cpu_seconds(), s.state_path.stat().st_mtime_ns, log.read_bytes()
    time.sleep(6)
    used = cpu_seconds() - before
    assert used < 0.6, f"used {used:.2f}s of processor time in 6 idle seconds"
    assert s.state_path.stat().st_mtime_ns == written and log.read_bytes() == logged, "wrote files while idle"

    good = s.config_path.read_text()
    s.config_path.write_text("{ not json")
    s.until("the problem to be reported", lambda: "not valid JSON" in log.read_text(), 6)
    s.config_path.write_text(good)
    s.reviewed(s.commit("b"))


scenarios = [
    incomplete_review, unusable_answer, engine_quits_early, engine_hangs, usage_limit, shared_commit,
    stopped_midway, removed_worktree, commits_during_a_review, quiet_when_idle,
]
if len(sys.argv) > 2:
    scenarios = [scenario for scenario in scenarios if scenario.__name__ in sys.argv[2:]]


def attempt(scenario):
    with tempfile.TemporaryDirectory(prefix="ai-reviewer-watcher-") as home:
        created = []
        original = Setup.__init__

        def remember(self, *arguments, **settings):
            created.append(self)
            original(self, *arguments, **settings)

        class Tracked(Setup):
            __init__ = remember

        scope = dict(scenario.__globals__, Setup=Tracked)
        try:
            type(scenario)(scenario.__code__, scope)(home)
            return None
        except Exception:
            log = Path(home) / "watch.log"
            tail = log.read_text()[-3000:] if log.exists() else ""
            return f"{scenario.__name__}\n{traceback.format_exc()}\n{tail}"
        finally:
            for setup in created:
                setup.stop(signal.SIGKILL)
                subprocess.run(["pkill", "-f", setup.mark])


with ThreadPoolExecutor(len(scenarios)) as pool:
    results = dict(zip([scenario.__name__ for scenario in scenarios], pool.map(attempt, scenarios)))
problems = {name: problem for name, problem in results.items() if problem}
if problems:
    print("\n\n".join(problems.values()))
    print("\n".join(f"{'FAILED' if name in problems else 'passed'}  {name}" for name in results))
    sys.exit(1)
print(f"Watcher checks passed ({', '.join(name.replace('_', ' ') for name in results)}).")
