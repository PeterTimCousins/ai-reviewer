"""Run the real watcher against a throwaway home, a scratch repository and a pretend review engine.

Every scenario gets a home of its own, so they run side by side. No network, no real engine, no real settings.
"""
import base64
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import http.server
import json
import os
from pathlib import Path
import signal
import socketserver
import subprocess
import threading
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
# It runs in the app's sandbox, which lets it write nothing outside its own folder. What it has to say goes to the check.
tell() { exec 9<>/dev/tcp/127.0.0.1/@PORT@; echo "$*" >&9; read -r <&9; exec 9>&-; }
tell calls "$agent $(basename "$(dirname "$(dirname "$PWD")")") $mode"
result() { printf '{"type":"result","subtype":"success","is_error":%s,"result":"%s"}\n' "$1" "$2"; }
case "$mode" in
  early) exit 3 ;;
  fail) cat > /dev/null; echo "engine broke" >&2; exit 3 ;;
  hang) (exec -a "@MARK@" sleep 300) & cat > /dev/null; wait ;;
  stubborn) (trap '' TERM; exec -a "@MARK@" /bin/bash -c 'while :; do sleep 1; done') & cat > /dev/null; wait ;;
  slow*) cat > /dev/null; sleep "${mode#slow}"; result false NO_ISSUES ;;
  busy) cat > /dev/null; result true "API Error: 529 overloaded_error, request $RANDOM$RANDOM" ;;
  limit) cat > /dev/null; result true "You've hit your session limit, resets 5pm" ;;
  unsure) cat > /dev/null; result false 'I could not read the diff.\nNO_ISSUES' ;;
  blurts) echo "using $CLAUDE_CODE_OAUTH_TOKEN"; echo "with $CLAUDE_CODE_OAUTH_TOKEN" >&2; tell blurted; (exec -a "@MARK@" sleep 300) & cat > /dev/null; wait ;;
  garbage) cat > /dev/null; result false "I could not open the diff." ;;
  tells) cat > /dev/null; echo "cannot sign in with $CLAUDE_CODE_OAUTH_TOKEN" >&2; exit 3 ;;
  repeats) cat > /dev/null; echo "using $CLAUDE_CODE_OAUTH_TOKEN" >&2; result false "[85] file.txt:1 the token is $CLAUDE_CODE_OAUTH_TOKEN" ;;
  finding) cat > /dev/null; result false "[85] file.txt:1 the text is wrong" ;;
  shares)
    tell prompts "$(base64 | tr -d '\n')"; tell order "asked $agent"; sleep 1
    tell order "answers $agent"; echo '{"type":"stream_event","event":{"type":"message_start"}}'; sleep 0.5; result false NO_ISSUES ;;
  *) cat > /dev/null; result false NO_ISSUES ;;
esac
"""


class Setup:
    def __init__(self, home, **settings):
        self.home = Path(home).resolve()
        self.mark = f"pretend-engine-{self.home.name}"
        # Where a provider may read, like the rest of its own program.
        self.control = self.home / ".local/bin/control"
        self.control.mkdir(parents=True)
        engine = self.home / ".local/bin/claude"
        engine.write_text(ENGINE.replace("@CONTROL@", str(self.control)).replace("@MARK@", self.mark).replace("@PORT@", str(self.listen())))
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

    def listen(self):
        control = self.control

        class Told(socketserver.StreamRequestHandler):
            def handle(self):
                file, _, line = self.rfile.readline().decode().strip().partition(" ")
                with lock, open(control / file, "a") as record:
                    record.write(line + "\n")
                self.wfile.write(b"noted\n")

        lock = threading.Lock()
        server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Told)
        server.daemon_threads = True
        threading.Thread(target=server.serve_forever, daemon=True).start()
        return server.server_address[1]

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
    # An answer that an older version kept does not count when it would not be accepted now.
    kept = [file for file in (s.home / "cache/finished-agents").rglob("*.md") if file.read_text().strip() == "NO_ISSUES"]
    assert len(kept) == 1, kept
    kept[0].write_text("I could not read the diff.\nNO_ISSUES")
    s.mode("ok", "two")
    s.reviewed(sha)
    assert s.calls() == {"one": 1, "two": 3, "three": 2}, s.calls()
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
    # Not even when it ends with the words for a clean commit. Nor does it look finished before it is asked again.
    s.mode("unsure", "three")
    sha = s.commit("b")
    finished = lambda: list((s.home / "cache/bundles").glob(f"*{sha}/agent-3-*.md"))
    s.until("the second try", lambda: finished() or s.of("failed", sha))
    assert not finished() and "could not read the diff" in s.failed(sha)["error"], (finished(), s.state())


def failed_again(home):
    """Reviewing a commit again only takes the place of the review that is there when it gives a new one."""
    s = Setup(home, retryFailedAfterSeconds=1)
    s.mode("finding", "one")
    sha = s.commit("a")
    s.start()
    s.reviewed(sha)
    s.stop()

    def again(expected_exit=0):
        result = subprocess.run([binary, "review-again", str(s.config_path), sha], capture_output=True, text=True, env=s.environment)
        assert result.returncode == expected_exit, (result.returncode, result.stdout, result.stderr)
        shown = subprocess.run([binary, "reviews", "show", sha, "--json"], capture_output=True, text=True, env=s.environment)
        return json.loads(shown.stdout)

    # The report beside the project may be gone by then. The other copy is in the folder that a new try clears.
    before, = s.of("reviewed", sha)
    Path(before["copiedReportPath"]).unlink()
    s.mode("fail", "one")
    shown = again(expected_exit=1)
    after, = s.of("reviewed", sha)
    assert after["reviewedAt"] == before["reviewedAt"] and "file.txt:1" in Path(after["copiedReportPath"]).read_text(), after
    assert shown["status"] == "completed" and len(shown["findings"]) == 1 and shown["artifactReady"], shown
    assert shown["laterRun"]["status"] == "failed" and "engine broke" in shown["laterRun"]["detail"], shown
    assert s.activity()["health"] == "ok" and "is kept" in s.activity()["errors"][0]["advice"], s.activity()

    # It has a review, so nothing tries again by itself.
    calls = s.calls()
    s.start()
    s.failed(s.commit("b"))
    time.sleep(2)
    s.stop()
    assert s.calls(sha) == calls and len(s.of("failed", sha)) == 1, (calls, s.calls(sha))

    # Every agent was turned off since: skipped now, and what was found is still there.
    profile = (s.home / "profile.json").read_text()
    off = json.loads(profile)
    for agent in off["agents"]:
        agent["enabled"] = False
    (s.home / "profile.json").write_text(json.dumps(off))
    shown = again()
    assert shown["laterRun"]["status"] == "skipped" and len(shown["findings"]) == 1 and not s.of("failed", sha), (shown, s.state())

    (s.home / "profile.json").write_text(profile)
    s.mode("ok", "one")
    shown = again()
    assert shown["laterRun"] is None and shown["findings"] == [] and shown["verdict"] == "PASS", shown
    assert len(s.of("reviewed", sha)) == 1 and not s.of("failed", sha) and not s.of("skipped", sha), s.state()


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
    s.until("its helpers to be stopped", lambda: not s.engines_left(), 20)


def usage_limit(home):
    """One review finds the limit. The others wait instead of failing one by one, and all of them are done later."""
    # Long enough for a slow machine to look before the next try.
    s = Setup(home, retryFailedAfterSeconds=20, maxParallelReviews=1)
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
        s.reviewed(sha, 60)
    s.until("health to recover", lambda: s.activity()["health"] == "ok")


def busy_for_a_moment(home):
    """The provider is too busy twice. Whoever waits for the review gets it without doing anything, and so does the next commit."""
    s = Setup(home, retryFailedAfterSeconds=5)
    s.mode("busy", "two")
    sha = s.commit("0")
    s.start()
    waiting = subprocess.Popen(
        [binary, "reviews", "wait", sha, "--timeout", "60"], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        text=True, env=s.environment, cwd=s.repo,
    )
    first = s.failed(sha)
    report = s.activity()
    assert report["health"] == "attention" and report["willReviewNewCommits"] and report["heldUpBy"]["retryAt"], report
    s.until("a second try", lambda: s.of("failed", sha) and s.of("failed", sha)[0]["failedAt"] != first["failedAt"])
    assert s.of("failed", sha)[0]["busySince"] == first["failedAt"], s.of("failed", sha)
    following = s.commit("1")
    s.mode("ok", "two")
    s.reviewed(sha)
    s.reviewed(following)
    output, progress = waiting.communicate(timeout=30)
    assert waiting.returncode == 0 and output.startswith("finished: "), (waiting.returncode, output, progress)
    assert "held up. Claude is too busy at the moment. Tried again at" in progress, progress
    assert s.calls(sha) == {"one": 1, "two": 3, "three": 1}, s.calls(sha)
    s.until("health to recover", lambda: s.activity()["health"] == "ok")


def moved_to_another_engine(home):
    """What the engine that stopped left behind is reviewed on the new one at once, not after the usual wait."""
    s = Setup(home, retryFailedAfterSeconds=600)
    cursor = s.home / ".local/bin/agent"
    cursor.write_text("#!/bin/bash\necho NO_ISSUES\n")
    cursor.chmod(0o755)
    s.environment["CURSOR_API_KEY"] = "pretend"
    s.mode("limit")
    sha = s.commit("0")
    s.start()
    s.failed(sha)
    config = json.loads(s.config_path.read_text())
    s.config_path.write_text(json.dumps({**config, "aiProvider": "cursor"}))
    s.reviewed(sha)
    assert s.activity()["health"] == "ok", s.activity()


def agents_on_two_engines(home):
    """One agent runs on another engine. When that one fails, the rest is kept, and it is the one that is named."""
    s = Setup(home, retryFailedAfterSeconds=6, instructionSet={
        "agents": {"two": {"provider": "cursor"}, "three": {"enabled": False}},
        "engineModels": {"cursor": {"agents": {"two": "composer-2.5"}}},
        "addedAgents": [{"id": "extra", "title": "Extra", "category": "extra", "instructions": "Look closer."}],
    })
    cursor = s.home / ".local/bin/agent"
    cursor.write_text(f"#!/bin/bash\n[ -n \"$CLAUDE_CODE_OAUTH_TOKEN$OPENROUTER_API_KEY\" ] && {{ echo 'got the key of another provider' >&2; exit 1; }}\n"
                      f"echo \"two $(basename \"$(dirname \"$(dirname \"$PWD\")\")\") cursor\" >> '{s.control}/calls'\n"
                      f"[ -e '{s.control}/cursor-fails' ] && {{ echo 'you have hit your usage limit' >&2; exit 1; }}\necho '[85|x] file.txt:1 - from the other engine'\n")
    cursor.chmod(0o755)
    s.environment.update(CURSOR_API_KEY="pretend", OPENROUTER_API_KEY="pretend")
    (s.control / "cursor-fails").touch()
    s.commit("0")
    s.start()
    sha = s.commit("1")
    s.failed(sha)
    record = s.of("failed", sha)[0]
    assert record["engine"] == "cursor", record
    assert s.activity()["health"] == "blocked", s.activity()
    (s.control / "cursor-fails").unlink()
    s.reviewed(sha)
    assert s.calls(sha) == {"one": 1, "extra": 1, "two": 2}, s.calls(sha)
    record = s.of("reviewed", sha)[0]
    assert {agent: run["provider"] for agent, run in record["execution"].items()} == {"one": "claude", "extra": "claude", "two": "cursor"}
    assert "from the other engine" in Path(record["copiedReportPath"]).read_text()
    s.until("health to recover", lambda: s.activity()["health"] == "ok")


def cursor_takes_its_time(home):
    """An agent that is still reading does not count as finished."""
    s = Setup(home, aiProvider="cursor")
    cursor = s.home / ".local/bin/agent"
    cursor.write_text(f"#!/bin/bash\ntouch '{s.control}/reading'\nuntil [ -e '{s.control}/answer' ]; do sleep 0.1; done\necho NO_ISSUES\n")
    cursor.chmod(0o755)
    s.environment["CURSOR_API_KEY"] = "pretend"
    sha = s.commit("a")
    # It was reviewed in other worktrees long ago. What those left says nothing about how far this one is.
    for name in "abmyz":
        (s.home / f"cache/bundles/{name}-{sha}").mkdir(parents=True)
        os.utime(s.home / f"cache/bundles/{name}-{sha}", (1e9, 1e9))
    s.start()
    s.until("an agent to start", lambda: (s.control / "reading").exists())
    running = s.activity()["reviewing"][0]
    assert running["agentsStarted"] and running["agentsFinished"] == 0, running
    (s.control / "answer").touch()
    s.reviewed(sha)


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
    s.until("engines to end with the watcher", lambda: not s.engines_left(), 20)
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
    s.mode("slow14", "one")
    slow = s.commit("a")
    s.start()
    s.until("the slow review", lambda: s.calls()["one"] == 1)
    s.mode("ok", "one")
    quick = s.commit("b")
    s.reviewed(quick, 12)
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
    s.until("the problem to be reported", lambda: "not valid JSON" in log.read_text())
    s.config_path.write_text(good)
    s.reviewed(s.commit("b"))


def waiting_commit_whose_branch_moves(home):
    """A commit that is waiting its turn is still reviewed when its worktree switches branch or is removed."""
    move_what_is_waiting(Setup(home, watchAllWorktrees=True))


def waiting_commit_after_a_restart(home):
    """And so it is when AI Reviewer was not running while that happened."""
    move_what_is_waiting(Setup(home, watchAllWorktrees=True), restart=True)


def move_what_is_waiting(s, restart=False):
    base = s.commit("base")
    s.start()
    s.reviewed(base)
    sides = [s.home / name for name in ("switched", "removed")]
    for side in sides:
        s.git("worktree", "add", "-q", "-b", side.name, str(side))
    s.mode("slow5", "two")
    first = s.commit("a")
    s.until("the first review", lambda: s.calls(first)["two"] == 1)
    switched, removed, amended = s.commit("b", cwd=sides[0]), s.commit("c", cwd=sides[1]), s.commit("d")
    s.until("all three to be noticed", lambda: len(s.state().get("owed") or []) >= 4, 5)
    if restart:
        s.stop()
    s.git("update-ref", "refs/tool/checkpoint", amended)  # Tools keep hidden references; those do not hold a commit.
    s.git("commit", "-q", "--amend", "-m", "feat: amended")
    s.git("checkout", "-q", "--detach", base, cwd=sides[0])
    s.git("worktree", "remove", "--force", str(sides[1]))
    s.mode("ok", "two")
    if restart:
        s.start()
    for sha in (switched, removed, s.git("rev-parse", "HEAD")):
        s.reviewed(sha)
    s.until("the replaced commit to be let go", lambda: s.of("skipped", amended))
    assert not s.state().get("owed"), s.state()["owed"]


def result_that_cannot_be_saved(home):
    """When nothing can be written the engine must not be asked over and over."""
    s = Setup(home, retryFailedAfterSeconds=2)
    s.mode("fail", "two")
    sha = s.commit("a")
    s.start()
    s.failed(sha)
    s.mode("ok", "two")
    s.home.chmod(0o555)
    try:
        time.sleep(6)
        calls = sum(s.calls().values())
    finally:
        s.home.chmod(0o755)
    assert calls <= 5, f"{calls} engine calls"


def outage_with_docs_commits(home):
    """Commits that need no engine say nothing about it, so they must not use up a blocked commit's attempts."""
    s = Setup(home, retryFailedAfterSeconds=2, maxParallelReviews=1)
    profile = json.loads((s.home / "profile.json").read_text())
    (s.home / "profile.json").write_text(json.dumps(dict(profile, ignorePaths=["docs/**"])))
    s.mode("limit")
    blocked = s.commit("a")
    s.start()
    s.failed(blocked)
    (s.repo / "docs").mkdir()
    for number in range(5):
        (s.repo / "docs/x.md").write_text(str(number))
        s.git("add", "docs")
        s.git("commit", "-q", "-m", "docs")
        docs = s.git("rev-parse", "HEAD")
        s.until("the docs commit to be skipped", lambda: s.of("skipped", docs))
        assert s.of("failed", blocked)[0]["attempts"] == 1 and s.activity()["health"] == "blocked", s.of("failed", blocked)
        time.sleep(1)
    s.mode("ok")
    s.reviewed(blocked)


def commit_nobody_reads(home):
    """No agent, no verdict: such a commit is skipped with the reason, never passed."""
    folder = {"alwaysRun": False, "runIfPathPrefixes": ["server/"]}
    s = Setup(home, instructionSet={"agents": {agent: {"enabled": False} for agent in ("one", "two", "three")}})
    config = json.loads(s.config_path.read_text())

    def skipped(sha, reason):
        s.until("it to be skipped", lambda: s.of("skipped", sha))
        assert reason in s.of("skipped", sha)[0]["reason"] and not s.of("reviewed", sha) and not s.calls(sha), s.state()

    first = s.commit("a")
    s.start()
    skipped(first, "Every agent was turned off")
    profile = json.loads((s.home / "profile.json").read_text())
    for agent in profile["agents"]:
        agent.update(folder)
    (s.home / "profile.json").write_text(json.dumps(profile))
    s.config_path.write_text(json.dumps({**config, "instructionSet": None}))
    time.sleep(1.5)
    skipped(s.commit("b"), "No agent looks at the files")
    (s.repo / "server").mkdir()
    (s.repo / "server/x.ts").write_text("x")
    s.reviewed(s.commit("c"))


def cursor_sign_in(home):
    """Cursor gets the account's sign-in or the key, never both, and never a key that lies beside the sign-in."""
    s = Setup(home, aiProvider="cursor", cursorHome=str(Path(home).resolve() / "cursor-account"))
    account = s.home / "cursor-account"
    account.mkdir()
    (account / "auth.json").write_text(json.dumps({"accessToken": "account", "refreshToken": "again", "apiKey": "key-throwaway"}))
    (account / "cli-config.json").write_text(json.dumps({"authInfo": {"email": "someone"}}))
    cursor = s.home / ".local/bin/agent"
    cursor.write_text(
        "#!/bin/bash\ncd \"$CURSOR_HOME\" || exit 1\nshopt -s nullglob dotglob\nfiles=(*)\n"
        "if grep -rq key-throwaway .; then echo 'the saved key came along' >&2; exit 1; fi\n"
        "if [ -n \"$CURSOR_API_KEY\" ]; then\n  [ ${#files[@]} = 0 ] || { echo \"came along: ${files[*]}\" >&2; exit 1; }\n"
        "elif ! grep -q account auth.json || [ \"$(stat -f %Lp auth.json)\" != 600 ]; then echo 'no sign-in' >&2; exit 1; fi\n"
        "echo NO_ISSUES\n"
    )
    cursor.chmod(0o755)
    first = s.commit("a")
    s.start()
    s.reviewed(first)
    s.stop()
    s.environment["CURSOR_API_KEY"] = "pretend"
    second = s.commit("b")
    s.start()
    s.reviewed(second)


def first_start_with_worktrees(home):
    """The first start begins at the newest commit of any worktree, not at that of an old main checkout."""
    s = Setup(home, watchAllWorktrees=True)
    s.commit("base")
    side = s.home / "side"
    s.git("worktree", "add", "-q", "-b", "side", str(side))
    time.sleep(1.1)
    old = s.commit("b", cwd=side)
    time.sleep(1.1)
    newest = s.commit("c", cwd=side)
    s.start()
    s.reviewed(newest)
    time.sleep(1.5)
    assert not s.of("reviewed", old) and not s.calls(old), s.state()


def fresh_start_with_damaged_project(home):
    """The project folder itself cannot be read when a new ledger begins. The newest commit of the others still counts."""
    s = Setup(home, watchAllWorktrees=True)
    s.commit("base")
    side = s.home / "side"
    s.git("worktree", "add", "-q", "-b", "side", str(side))
    newest = s.commit("b", cwd=side)
    s.start()
    s.reviewed(newest)
    (s.repo / ".git/HEAD").write_text("")
    time.sleep(1.1)
    s.state_path.unlink()
    s.reviewed(newest, 20)
    # One that is owed and on a branch that nobody has checked out is still found and reviewed.
    s.git("checkout", "-q", "-b", "aside", cwd=side)
    s.mode("slow4")
    s.commit("c", cwd=side)
    s.until("busy", lambda: s.activity()["reviewing"])
    owed = s.commit("d", cwd=side)
    s.until("owed", lambda: owed in s.state().get("owed", []))
    s.git("checkout", "-q", "side", cwd=side)
    s.mode("ok")
    s.reviewed(owed)


def asked_for_and_failed(home):
    """A commit that is only reviewed because somebody asked is tried again like any other."""
    s = Setup(home, retryFailedAfterSeconds=2)
    s.commit("a")
    old, marked = s.commit("b"), s.commit("c", message="chore: c [skip-review]")
    s.commit("d")
    stamp = lambda ago: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - ago))
    failed = {
        f"main:{sha}": {"sha": sha, "shortSha": sha[:9], "worktreeID": "main", "failedAt": stamp(60), "error": "engine broke", "engine": "claude", "attempts": 1}
        for sha in (old, marked)
    }
    s.state_path.write_text(json.dumps({"schemaVersion": 1, "reviewed": {}, "skipped": {}, "failed": failed, "ignoreCommitsBefore": stamp(-60)}))
    s.start()
    s.reviewed(old)
    s.reviewed(marked)
    assert len(s.state()["reviewed"]) == 2 and not s.state()["skipped"], s.state()


def what_the_model_says(home):
    """Codex prints the model's words when it fails. Those are about the code, not about Codex."""
    s = Setup(home, aiProvider="codex")
    # Only the plan sign-in goes with a run: not a key in the same file, and not Codex's own settings.
    (s.home / "auth.json").write_text(json.dumps({"OPENAI_API_KEY": "sk-throwaway", "tokens": {"access_token": "plan"}}))
    (s.home / "config.toml").write_text('key = "sk-throwaway"')
    codex = s.home / ".local/bin/codex"

    def fails_with(text):
        codex.write_text(
            "#!/bin/bash\n[ \"$1\" = features ] && exit 0\ncat > /dev/null\ncd \"$CODEX_HOME\" || exit 1\n"
            "if grep -rq sk-throwaway . || ! grep -q plan auth.json || [ \"$(stat -f %Lp auth.json)\" != 600 ]; then\n"
            "  printf 'codex\\nthe sign-in was copied wrongly\\n' >&2; exit 1\nfi\n"
            f"printf '{text}' >&2\nexit 1\n"
        )
        codex.chmod(0o755)

    fails_with("codex\\nThe new login route has no rate limit and returns 401 unauthorized.\\n")
    first = s.commit("a")
    s.start()
    assert "no rate limit" in s.failed(first)["error"]
    assert s.activity()["errors"][0]["kind"] == "review-failed", s.activity()
    second = s.commit("b")
    fails_with("codex\\nReading the diff.\\nERROR: You have hit your usage limit. Try again later.\\n")
    s.failed(second)
    assert s.activity()["health"] == "blocked", s.activity()


def provider_that_repeats_a_key(home):
    """Whatever a provider prints, the key it was given is not kept or shown anywhere."""
    s = Setup(home)
    key = s.environment["CLAUDE_CODE_OAUTH_TOKEN"] = "pretend-token-0123456789"
    s.mode("tells")
    first = s.commit("a")
    s.start()
    assert "cannot sign in with (key removed)" in s.failed(first)["error"], s.state()
    s.mode("repeats")
    s.reviewed(s.commit("b"))
    s.stop()
    kept = [file for file in s.home.rglob("*") if file.is_file() and key.encode() in file.read_bytes()]
    assert not kept, kept
    assert any("(key removed)" in file.read_text() for file in (s.home / "cache").rglob("*.md")), "the finding is still there"


def asked_for_in_a_worktree_that_went(home):
    """The review still happens, on the models it was asked for with, and is found where it was asked for."""
    s = Setup(home, watchAllWorktrees=True)
    s.commit("a")
    side = s.home / ".codex/worktrees/side/repo"
    side.parent.mkdir(parents=True)
    s.git("worktree", "add", "-q", "-b", "side", str(side))
    sha = s.commit("b", cwd=side)
    s.git("worktree", "remove", "--force", str(side))
    s.state_path.write_text(json.dumps({"schemaVersion": 1, "reviewed": {}, "skipped": {}, "failed": {f"side:{sha}": {
        "sha": sha, "shortSha": sha[:9], "worktreeID": "side", "worktreePath": str(side), "failedAt": "2026-01-01T00:00:00Z", "error": "engine broke",
    }}}))
    # The second time too, when it was last reviewed from the project folder.
    requests = set()
    for _ in range(2):
        result = subprocess.run([binary, "review-again", str(s.config_path), sha], capture_output=True, text=True, env=s.environment)
        assert result.returncode == 0, result.stdout + result.stderr
        (key, record), = s.state()["reviewed"].items()
        assert record["sha"] == sha and key == f"side:{sha}" and Path(record["copiedReportPath"]).exists(), s.state()
        requests.add(record["requestID"])
    assert len(requests) == 2, requests


def sign_in_renewed_while_running(home):
    """A plan sign-in is renewed by the provider itself, so the new one is kept out of what is left behind too."""
    s = Setup(home, aiProvider="codex")
    (s.home / "auth.json").write_text(json.dumps({"tokens": {"access_token": "first-token", "refresh_token": "next"}}))
    codex = s.home / ".local/bin/codex"
    codex.write_text(
        "#!/bin/bash\ncat > /dev/null\necho \"was $(cat \"$CODEX_HOME/auth.json\")\" >&2\n"
        "echo '{\"tokens\": {\"access_token\": \"renewed-token\"}}' > \"$CODEX_HOME/auth.json\"\n"
        "echo 'codex' >&2\necho 'now renewed-token, no longer first-token' >&2\nexit 1\n"
    )
    codex.chmod(0o755)
    sha = s.commit("a")
    s.start()
    error = s.failed(sha)["error"]
    s.stop()
    logs = [file for file in (s.home / "cache/bundles").rglob("agent-*.log")]
    assert logs and all("now (key removed), no longer (key removed)" in file.read_text() for file in logs), [file.read_text() for file in logs]
    left = [file for file in s.home.rglob("*") if file.is_file() and file.parent != s.home and b"-token" in file.read_bytes() and file != codex]
    assert not left and "-token" not in error, (left, error)


def sign_in_that_ends_soon(home):
    """Codex renews its own sign-in, once, before agents get a copy. What renews it works once, so no copy ever holds it."""
    def token(name, seconds):
        return ".".join(base64.urlsafe_b64encode(part.encode()).decode().rstrip("=") for part in ("{}", json.dumps({"exp": time.time() + seconds, "n": name}), "x"))

    s = Setup(home, aiProvider="codex", maxParallelReviews=4)
    account, asked = s.home / "auth.json", s.home / "asked"
    account.write_text(json.dumps({"tokens": {"access_token": token("old", 900), "refresh_token": "works-once"}}))
    access = token("new", 864000)
    renewed = json.dumps({"tokens": {"access_token": access, "refresh_token": "works-once-too"}})
    codex = s.home / ".local/bin/codex"
    codex.write_text(
        "#!/bin/bash\nif [ \"$1\" = app-server ]; then\n"
        "  while read -r line; do case \"$line\" in *'\"refreshToken\":true'*)\n"
        f"    echo asked >> '{asked}'; sleep 0.5; echo '{renewed}' > \"$CODEX_HOME/auth.json\"; echo '{{\"id\":2,\"result\":{{}}}}';; esac; done\n  exit 0\nfi\n"
        # Nothing of the ChatGPT account comes along that could be used by a commit. It refuses names it does not know.
        "if [ \"$1\" = features ]; then printf 'apps  stable  true\\nhooks  stable  true\\n'; exit 0; fi\n"
        "case \"$*\" in *features.plugins*) echo 'ERROR: unknown configuration field' >&2; exit 1;; esac\n"
        "case \"$*\" in *features.apps=false*features.hooks=false*'web_search=\"disabled\"'*) ;; *) echo 'ERROR: apps came along' >&2; exit 1;; esac\n"
        "cat > /dev/null\n"
        f"if grep -q works-once \"$CODEX_HOME/auth.json\" || ! grep -qF '{access}' \"$CODEX_HOME/auth.json\"; then\n"
        "  echo 'ERROR: not the renewed sign-in alone' >&2; exit 1\nfi\n"
        "while [ $# -gt 0 ]; do [ \"$1\" = --output-last-message ] && echo NO_ISSUES > \"$2\"; shift; done\n"
    )
    codex.chmod(0o755)
    sha = s.commit("a")
    s.start()
    s.until("the review", lambda: s.state().get("reviewed") or s.state().get("failed"))
    s.stop()
    assert [r["sha"] for r in s.state()["reviewed"].values()] == [sha], s.state()
    assert asked.read_text() == "asked\n" and account.read_text().strip() == renewed, asked.read_text()


def key_printed_before_a_hang(home):
    """Not even while the provider is still busy, not for a short key, and not after everything was killed."""
    s = Setup(home)
    key = s.environment["CLAUDE_CODE_OAUTH_TOKEN"] = "sk-7Qx"
    s.mode("blurts")
    sha = s.commit("a")
    s.start()
    s.until("the key to be printed", (s.control / "blurted").exists)
    time.sleep(0.5)

    def holding():
        return [file for file in s.home.rglob("*") if file.is_file() and key.encode() in file.read_bytes()]

    runs = s.home / "cache/ai-runs"
    assert holding() and all(runs in file.parents for file in holding()), holding()
    assert s.activity()["reviewing"][0]["agentsStarted"] == 3, s.activity()["reviewing"]
    s.stop(signal.SIGKILL)
    subprocess.run(["pkill", "-9", "-f", s.mark])
    s.mode("ok")
    s.start()
    s.reviewed(sha)
    s.until("what the crash left to be gone", lambda: not holding())


def interrupted_command(home):
    for number, how in enumerate((signal.SIGINT, signal.SIGTERM)):
        s = Setup(f"{home}/{number}")
        s.mode("hang", "two")
        s.commit("a")
        command = subprocess.Popen(
            [binary, "review-once"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=s.environment,
        )
        s.until("the engine to start", s.engines_left)
        command.send_signal(how)
        assert command.wait(10) == 130
        s.until("the engine to end", lambda: not s.engines_left(), 20)


def helper_that_will_not_stop(home):
    s = Setup(home)
    s.mode("stubborn", "two")
    s.commit("a")
    s.start()
    s.until("the engine to start", s.engines_left)
    time.sleep(0.5)
    s.stop()
    s.watcher = None
    s.until("the helper to end", lambda: not s.engines_left(), 20)


def renamed_branch(home):
    # The wait outlasts the few seconds a worktree's name is remembered for.
    s = Setup(home, watchAllWorktrees=True, retryFailedAfterSeconds=8)
    s.commit("base")
    side = s.home / "side"
    s.git("worktree", "add", "-q", "-b", "side", str(side))
    s.mode("fail", "two")
    s.start()
    sha = s.commit("b", cwd=side)
    s.failed(sha)
    s.mode("ok", "two")
    s.git("checkout", "-q", "-b", "renamed", cwd=side)
    s.reviewed(sha, 20)
    assert s.calls(sha) == {"one": 1, "two": 3, "three": 1}, s.calls(sha)


def damaged_worktree(home):
    s = Setup(home, watchAllWorktrees=True)
    old = s.commit("old")
    time.sleep(1.1)
    s.commit("base")
    s.git("worktree", "add", "-q", "-b", "side", str(s.home / "side"))
    (s.repo / ".git/worktrees/side/HEAD").write_text("1" * 40 + "\n")
    s.start()
    s.reviewed(s.commit("b"))
    assert "are not being reviewed" in (s.home / "watch.log").read_text()
    assert not s.calls(old), "the damaged one made it go through the whole history"


def repaired_worktree(home):
    s = Setup(home, watchAllWorktrees=True)
    s.commit("base")
    side = s.home / "side"
    s.git("worktree", "add", "-q", "-b", "side", str(side))
    s.git("worktree", "add", "-q", "--orphan", "-b", "nothing-yet", str(s.home / "new"))
    sha = s.commit("b", cwd=side)
    head = s.repo / ".git/worktrees/side/HEAD"
    head.write_text("")
    log = s.home / "watch.log"
    s.start()
    s.until("the damaged one is missed", lambda: "Commits in side are not being reviewed" in log.read_text())
    assert "Commits in new" not in log.read_text(), "one without commits is not damaged"
    # Now Git fails on it while nothing the watcher looks at changes, also when it works again.
    common = s.repo / ".git/worktrees/side/commondir"
    fine = common.read_text()
    common.write_text("nowhere\n")
    head.write_text(sha + "\n")
    time.sleep(3)
    assert not s.calls(sha)
    common.write_text(fine)
    s.reviewed(sha, 25)


def unreadable_ledger(home):
    s = Setup(home)
    old = s.commit("old")
    time.sleep(1.1)
    s.commit("base")
    s.start()
    s.reviewed(s.commit("a"))
    s.state_path.write_text("{")
    s.commit("b")
    s.until("it says so", lambda: "could not be read" in (s.home / "watch.log").read_text())
    report = s.activity()
    assert report["health"] == "blocked" and "could not be read" in report["summary"], report["summary"]
    s.state_path.unlink()
    s.reviewed(s.git("rev-parse", "HEAD"))
    assert not s.calls(old), "a new ledger made it go through the whole history"
    # The same when it is already there at the start: it carries on as soon as the ledger is right again.
    s.stop()
    records = s.state_path.read_text()
    s.state_path.write_text("{")
    s.start()
    sha = s.commit("c")
    time.sleep(3)
    s.state_path.write_text(records)
    s.reviewed(sha)


def every_provider_sees_the_same(home):
    """The project as it was at the commit, through the same tools, whichever provider an agent runs on. Nothing else, and
    nothing of it stays."""
    s = Setup(home, aiProvider="claude", instructionSet={
        "agents": {"two": {"provider": "codex"}, "three": {"provider": "cursor"}},
        "engineModels": {"codex": {"agents": {"two": "gpt"}}, "cursor": {"agents": {"three": "composer"}}, "openrouter": {"agents": {"extra": "any/model"}}},
        "addedAgents": [{"id": "extra", "title": "Extra", "category": "extra", "instructions": "Look closer.", "provider": "openrouter"}],
    })
    profile = json.loads((s.home / "profile.json").read_text())
    (s.home / "profile.json").write_text(json.dumps(dict(profile, ignorePaths=["ignored.md"])))

    asks = [
        ("list_files", {}), ("read_file", {"path": "file.txt"}), ("search_files", {"pattern": "unchanged|DIRTY", "glob": "*.md"}),
        *[("read_file", {"path": path}) for path in (".env", "ignored.md", "link", "../../../../profile.json", str(s.home / "profile.json"))],
        ("read_file", {"path": "file.txt", "end_line": 3}), ("search_files", {"pattern": "("}),
    ]
    questions = "".join(
        json.dumps({"jsonrpc": "2.0", "id": number, "method": "tools/call", "params": {"name": name, "arguments": arguments}}) + "\n"
        for number, (name, arguments) in enumerate(asks)
    )
    bin = s.home / ".local/bin"
    (bin / "questions").write_text(questions)
    # Each finds the tools where its own settings are, and starts them inside the sandbox it runs in.
    looks = (
        f"look() {{ folder=$(printf %s \"$1\" | tr -d '\\n' | sed 's/.*\"project-tools\", *\"\\([^\"]*\\)\".*/\\1/'); "
        f"'{binary}' project-tools \"$folder\" < '{bin}/questions' | base64 | tr -d '\\n'; ls -A \"$PWD\" | grep -v '^.cursor$'; }}\n"
        f"{ENGINE[ENGINE.index('tell()'):ENGINE.index('tell calls')].replace('@PORT@', str(s.listen()))}"
    )
    for name, settings, answer in [
        ("claude", 'while [ $# -gt 0 ]; do [ "$1" = --mcp-config ] && settings=$2; shift; done', "echo '{\"type\":\"result\",\"is_error\":false,\"result\":\"NO_ISSUES\"}'"),
        ("codex", '[ "$1" = features ] && exit 0; while [ $# -gt 0 ]; do case "$1" in *mcp_servers.project.args=*) settings=$1;; --output-last-message) out=$2;; esac; shift; done', 'echo NO_ISSUES > "$out"'),
        ("agent", "settings=$(cat .cursor/mcp.json)", "echo NO_ISSUES"),
    ]:
        (bin / name).write_text(f"#!/bin/bash\n{looks}{settings}\ntell looked-{name} \"$(look \"$settings\")\"\n{answer}\n")
        (bin / name).chmod(0o755)
    (s.home / "auth.json").write_text(json.dumps({"tokens": {"access_token": "first-token", "refresh_token": "next"}}))

    received = []

    class OpenRouter(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            received.append(body)
            if len(received) == 1:
                message = {"role": "assistant", "content": None, "tool_calls": [
                    {"id": f"call-{number}", "type": "function", "function": {"name": name, "arguments": json.dumps(arguments)}}
                    for number, (name, arguments) in enumerate(asks)
                ]}
                choice = {"message": message, "finish_reason": "tool_calls"}
            else:
                choice = {"message": {"role": "assistant", "content": "[85] file.txt:1 - found by looking"}, "finish_reason": "stop"}
            reply = json.dumps({"choices": [choice]}).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(reply)))
            self.end_headers()
            self.wfile.write(reply)

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), OpenRouter)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    s.environment.update(
        CURSOR_API_KEY="pretend", OPENROUTER_API_KEY="pretend", AI_REVIEWER_OPENROUTER_URL=f"http://127.0.0.1:{server.server_address[1]}/"
    )

    (s.repo / "docs").mkdir()
    (s.repo / "docs/guide.md").write_text("one\nunchanged words\n")
    (s.repo / "ignored.md").write_text("unchanged but ignored\n")
    (s.repo / "link").symlink_to(s.home / "profile.json")
    sha = s.commit("as committed\n")
    (s.repo / "file.txt").write_text("DIRTY\n")
    (s.repo / "docs/guide.md").write_text("DIRTY\n")
    (s.repo / ".env").write_text("SECRET\n")
    s.start()
    s.reviewed(sha)

    said = {}
    for name in ("claude", "codex", "agent"):
        encoded, *others = (s.control / f"looked-{name}").read_text().split()
        assert not others, f"{name} starts in a folder with {others}"
        lines = [json.loads(line) for line in base64.b64decode(encoded).decode().splitlines()]
        said[name] = [line["result"]["content"][0]["text"] for line in sorted(lines, key=lambda line: line["id"])]
    assert len(received) == 2 and [tool["function"]["name"] for tool in received[0]["tools"]] == ["list_files", "search_files", "read_file"], received
    said["openrouter"] = [message["content"] for message in received[1]["messages"][2:]]
    listed, file, found, *refused, argument, pattern = said["claude"]
    assert all(answers == said["claude"] for answers in said.values()), said
    assert listed.split() == ["docs/guide.md", "file.txt"] and file == "1\tas committed", said
    assert found == "docs/guide.md:2:unchanged words", found
    assert all(answer.startswith("There is no file") for answer in refused), refused
    assert argument == "read_file has no end_line. It takes line_count, path, start_line." and "search failed" in pattern, (argument, pattern)
    assert "found by looking" in Path(s.of("reviewed", sha)[0]["copiedReportPath"]).read_text()
    # The copy was only there for the review.
    s.until("the copy to go", lambda: not list((s.home / "cache").rglob("guide.md")))


def shared_part_is_paid_for_once(home):
    """The agents are sent the same text up to their own assignment, marked so that the provider keeps it, and the first goes
    ahead until it is there to be reused."""
    s = Setup(home)
    s.mode("shares")
    sha = s.commit("the text to review")
    s.start()
    s.reviewed(sha)
    order = [line.split() for line in (s.control / "order").read_text().splitlines()]
    first = order[0][1]
    assert order[:2] == [["asked", first], ["answers", first]], order
    assert sorted(agent for what, agent in order if what == "asked") == ["one", "three", "two"], order
    prompts = [json.loads(base64.b64decode(line))["message"]["content"] for line in (s.control / "prompts").read_text().split()]
    shared, own = zip(*prompts)
    assert len(shared) == 3 and all(part == shared[0] for part in shared), shared
    assert shared[0]["cache_control"] == {"type": "ephemeral"} and "the text to review" in shared[0]["text"], shared[0]
    assert len({part["text"] for part in own}) == 3 and all(len(part["text"]) < 5_000 and "cache_control" not in part for part in own), own


def codex_continues_one_session(home):
    """OpenAI only reuses text within a session. One reads what all agents get, and each continues its own copy of it. When that
    does not work the agents send everything themselves."""
    s = Setup(home, aiProvider="codex")
    (s.home / "auth.json").write_text(json.dumps({"tokens": {"access_token": "plan"}}))
    codex = s.home / ".local/bin/codex"
    calls = s.control / "calls"
    session = "0199aaaa-bbbb-7ccc-8ddd-eeeeffff0000"
    codex.write_text(f"""#!/bin/bash
[ "$1" = features ] && exit 0
continues=none; keeps=yes
while [ $# -gt 0 ]; do
  case "$1" in --output-last-message) out=$2; shift;; --ephemeral) keeps=no;; resume) continues=$2; shift;; esac; shift
done
file=$CODEX_HOME/sessions/2026/01/01/rollout-2026-01-01T00-00-00-{session}.jsonl
prompt=$(base64 | tr -d '\\n')
[ $continues = none ] || had=$(cat "$file")
/usr/bin/nc 127.0.0.1 {s.listen()} <<< "calls $keeps $continues ${{had:-nothing}} $prompt"
if [ $keeps = yes ]; then
  [ "$(cat '{s.control}/reader')" = works ] || exit 1
  sleep 1; mkdir -p "$(dirname "$file")"; echo has-read > "$file"; touch "$CODEX_HOME/state.sqlite"; echo READY > "$out"; exit 0
fi
[ -e "$CODEX_HOME/state.sqlite" ] && exit 1
[ $continues != none ] && [ "$(cat '{s.control}/agents')" = refuse ] && exit 1
echo written >> "$file"; echo NO_ISSUES > "$out"
""")
    codex.chmod(0o755)

    def review(text, reader="works", agents="work"):
        (s.control / "reader").write_text(reader)
        (s.control / "agents").write_text(agents)
        calls.unlink(missing_ok=True)
        s.reviewed(s.commit(text))
        found = [line.split() for line in calls.read_text().splitlines()]
        return [(*call[:3], base64.b64decode(call[3]).decode()) for call in found]

    (s.control / "reader").write_text("breaks")
    before = s.commit("before")
    s.start()
    s.reviewed(before)
    reader, *agents = review("the text to review")
    assert reader[:3] == ("yes", "none", "nothing") and "the text to review" in reader[3], reader
    assert len(agents) == 3 and all(call[:3] == ("no", session, "has-read") for call in agents), agents
    assert len({call[3] for call in agents}) == 3 and all("the text to review" not in call[3] for call in agents), agents

    reader, *agents = review("more to review", reader="breaks")
    assert len(agents) == 3 and all(call[1] == "none" and "more to review" in call[3] for call in agents), agents
    reader, *agents = review("even more to review", agents="refuse")
    whole = [call for call in agents if call[1] == "none"]
    assert len(whole) == 3 and all("even more to review" in call[3] for call in whole), agents


scenarios = [
    every_provider_sees_the_same, shared_part_is_paid_for_once, codex_continues_one_session,
    waiting_commit_whose_branch_moves, waiting_commit_after_a_restart, result_that_cannot_be_saved, outage_with_docs_commits, what_the_model_says,
    commit_nobody_reads, cursor_sign_in, asked_for_and_failed, cursor_takes_its_time, first_start_with_worktrees, fresh_start_with_damaged_project,
    asked_for_in_a_worktree_that_went, sign_in_renewed_while_running, sign_in_that_ends_soon, failed_again, key_printed_before_a_hang, provider_that_repeats_a_key, interrupted_command, helper_that_will_not_stop, renamed_branch, damaged_worktree, repaired_worktree, unreadable_ledger,
    incomplete_review, unusable_answer, engine_quits_early, engine_hangs, usage_limit, busy_for_a_moment, moved_to_another_engine, agents_on_two_engines, shared_commit,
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
                subprocess.run(["pkill", "-9", "-f", setup.mark])
            # A pretend engine that a scenario writes itself has no mark, but does run from this folder.
            subprocess.run(["pkill", "-9", "-f", f"{Path(home).name}/"])


with ThreadPoolExecutor(len(scenarios)) as pool:
    results = dict(zip([scenario.__name__ for scenario in scenarios], pool.map(attempt, scenarios)))
problems = {name: problem for name, problem in results.items() if problem}
if problems:
    print("\n\n".join(problems.values()))
    print("\n".join(f"{'FAILED' if name in problems else 'passed'}  {name}" for name in results))
    sys.exit(1)
print(f"Watcher checks passed ({', '.join(name.replace('_', ' ') for name in results)}).")
