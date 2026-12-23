"""Draws the pictures in the README: the real window, on a made-up project in a throwaway home. Nothing of yours is in them.

Usage: python3 scripts/screenshots.py ["build/AI Reviewer.app/Contents/MacOS/ai-reviewer-watcher"]
"""
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parent.parent
binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else root / "build/AI Reviewer.app/Contents/MacOS/ai-reviewer-watcher").resolve())
pictures = root / "docs/images"
wanted = ["reviews", "review", "agents"]
now = datetime.now(timezone.utc)

AGENTS = ["correctness", "security", "data-integrity", "api-contract", "concurrency", "resilience", "frontend", "tests"]
CLEAN = "VERDICT: PASS\n\nNO_ISSUES\n"

# Newest first: minutes ago, file, subject, and the report. No report means that the commit asked to be skipped.
COMMITS = [
    (4, "src/checkout/refund.ts", "feat(refunds): let support refund an order from the dashboard", """VERDICT: FAIL

[95|data] src/checkout/refund.ts:48 - A retried refund pays the customer twice. What goes wrong: When the payment provider answers slowly, the job runs again and calls `createRefund` a second time, so the shop loses the amount. How to fix it: Send the order's refund id as the idempotency key.
[85|security, contract] src/api/refunds.ts:21 - Any signed-in customer can refund any order. What goes wrong: The route checks that somebody is signed in, but not that they work in support. How to fix it: Ask for the `support` role before loading the order.
[60|frontend] src/dashboard/RefundButton.tsx:33 - The button can be pressed twice. What goes wrong: It stays enabled while the request is on its way, so a double click sends two. How to fix it: Disable it until the answer is in.
[20|tests] src/checkout/refund.test.ts:12 - The test still names the old refund limit
"""),
    (38, "src/basket/totals.ts", "fix(basket): round each line before adding them up", CLEAN),
    (71, "src/stock/reserve.ts", "feat(stock): hold items for ten minutes during checkout", """VERDICT: WARN

[80|workflow] src/stock/reserve.ts:64 - Two customers can hold the last item. What goes wrong: The stock is read and written in two steps, so both see one left. How to fix it: Lower the count in one `UPDATE` that checks it is above zero.
"""),
    (126, "src/search/index.ts", "perf(search): load product pictures only when they are seen", CLEAN),
    (190, "docs/opening-hours.md", "docs: opening hours over the holidays [skip-review]", None),
    (1500, "src/account/address.ts", "feat(account): remember more than one delivery address", """VERDICT: PASS

[40|quality] src/account/address.ts:19 - The limit of ten addresses is written in two places
"""),
    (1590, "src/mail/receipt.ts", "fix(mail): send the receipt in the customer's language", CLEAN),
    (1710, "src/checkout/voucher.ts", "feat(checkout): accept gift vouchers", CLEAN),
]


def stamp(minutes):
    return (now - timedelta(minutes=minutes)).strftime("%Y-%m-%dT%H:%M:%SZ")


with tempfile.TemporaryDirectory(prefix="ai-reviewer-pictures-") as temporary:
    home = Path(temporary).resolve()
    keychain = home / "pictures.keychain-db"
    subprocess.run(["security", "create-keychain", "-p", "pictures", str(keychain)], check=True)
    subprocess.run(["security", "unlock-keychain", "-p", "pictures", str(keychain)], check=True)
    environment = dict(
        os.environ, CFFIXED_USER_HOME=str(home), HOME=str(home), AI_REVIEWER_DISABLE_APP_COMMANDS="1", AI_REVIEWER_KEYCHAIN=str(keychain),
    )
    for name in ("CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "OPENROUTER_API_KEY", "CURSOR_API_KEY"):
        environment.pop(name, None)
    repo = home / "corner-shop"
    repo.mkdir()

    def git(*arguments, **dates):
        return subprocess.run(
            ["git", "-C", str(repo), "-c", "user.name=Demo", "-c", "user.email=demo@example.com", "-c", "commit.gpgsign=false", *arguments],
            check=True, capture_output=True, text=True, env=dict(environment, **dates),
        ).stdout.strip()

    git("init", "-q", "-b", "main")
    state = {"schemaVersion": 1, "reviewed": {}, "failed": {}, "skipped": {}}
    for minutes, file, subject, report in reversed(COMMITS):
        (repo / file).parent.mkdir(parents=True, exist_ok=True)
        (repo / file).write_text(subject + "\n")
        git("add", ".")
        git("commit", "-q", "-m", subject, GIT_AUTHOR_DATE=stamp(minutes), GIT_COMMITTER_DATE=stamp(minutes))
        sha = git("rev-parse", "HEAD")
        entry = {"sha": sha, "shortSha": sha[:9], "worktreeID": "main", "worktreeBranch": "main", "worktreePath": str(repo)}
        if report is None:
            state["skipped"][f"main:{sha}"] = dict(entry, skippedAt=stamp(minutes - 1), reason="The commit message says [skip-review]")
            continue
        copy = home / f"{sha[:9]}.md"
        copy.write_text(report)
        state["reviewed"][f"main:{sha}"] = dict(
            entry, reviewedAt=stamp(minutes - 3), bundlePath="", localReviewPath="", copiedReportPath=str(copy),
            execution={agent: {"provider": "claude", "model": "claude-opus-5-6"} for agent in AGENTS},
        )
    (home / "state.json").write_text(json.dumps(state))

    support = home / "Library/Application Support/com.ai-reviewer"
    support.mkdir(parents=True)
    (home / "Library/Logs/com.ai-reviewer").mkdir(parents=True)
    config = json.loads((root / "config/local.example.json").read_text())
    config.update(
        repoPath=str(repo), statePath=str(home / "state.json"), reviewCachePath=str(home / "cache"), codexHome=str(home),
        aiProvider="claude", reviewProfilePath=str(root / "profiles/default-review.json"),
        instructionSet={"engineModels": {"claude": {"defaultModel": "claude-opus-5-6", "defaultReasoningEffort": "medium"}}},
    )
    (support / "config.json").write_text(json.dumps(config))

    drawn = home / "drawn"
    result = subprocess.run([binary, "ui-snapshot", str(drawn)], capture_output=True, text=True, env=environment, cwd=root, timeout=90)
    if result.returncode != 0:
        sys.exit(result.stdout + result.stderr)
    pictures.mkdir(parents=True, exist_ok=True)
    for name in wanted:
        for look in ("light", "dark"):
            shutil.copy(drawn / f"{name}-{look}.png", pictures)
            print(pictures / f"{name}-{look}.png")
