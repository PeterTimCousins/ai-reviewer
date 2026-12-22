"""Work through the real settings pages on a throwaway config: each edit saves that edit and nothing else."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

binary = str(Path(sys.argv[1]).resolve())
root = Path(__file__).resolve().parent.parent

with tempfile.TemporaryDirectory(prefix="ai-reviewer-settings-") as temporary:
    home = Path(temporary).resolve()
    environment = dict(
        os.environ, CFFIXED_USER_HOME=str(home), HOME=str(home), AI_REVIEWER_DISABLE_APP_COMMANDS="1",
        AI_REVIEWER_KEYCHAIN=str(home / "none.keychain-db"),
    )
    repo = home / "repo"
    repo.mkdir()
    subprocess.run(["git", "-C", str(repo), "init", "-q", "-b", "main"], check=True)
    support = home / "Library/Application Support/com.ai-reviewer"
    support.mkdir(parents=True)
    config = json.loads((root / "config/local.example.json").read_text())
    config.update(
        repoPath=str(repo), statePath=str(home / "state.json"), reviewCachePath=str(home / "cache"), codexHome=str(home),
        aiProvider="claude", reviewProfilePath=str(root / "profiles/default-review.json"),
    )
    config["instructionSet"]["engineModels"]["claude"] = {"defaultModel": "claude-opus-5-6", "defaultReasoningEffort": "medium"}
    path = support / "config.json"
    path.write_text(json.dumps(config))
    # The first load fills in the prompts from the review profile. Everything after that has to be an edit.
    result = subprocess.run([binary, "settings-check", str(path)], capture_output=True, text=True, env=environment, timeout=60)
    assert result.returncode == 0, result.stdout + result.stderr
    assert not (support / "watcher.lock").exists() or "watching" not in result.stdout

print("Settings checks passed (no silent changes, single edits, bad values, engine switch, reload, unreadable file, icon).")
