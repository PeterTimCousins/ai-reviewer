"""Provider keys belong in the keychain: never in the config, its backups, arguments or output."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

binary = str(Path(sys.argv[1]).resolve())
root = Path(__file__).resolve().parent.parent
KEYS = ("claudeOAuthToken", "claudeAPIKey", "cursorAPIKey", "openRouterAPIKey")

with tempfile.TemporaryDirectory(prefix="ai-reviewer-secrets-") as temporary:
    # A private home and a throwaway keychain file: the real login keychain is never read or changed.
    home = Path(temporary).resolve()
    keychain = home / "check.keychain-db"
    environment = dict(
        os.environ, CFFIXED_USER_HOME=str(home), HOME=str(home),
        AI_REVIEWER_DISABLE_APP_COMMANDS="1", AI_REVIEWER_KEYCHAIN=str(keychain),
    )
    for name in ("CLAUDE_CODE_OAUTH_TOKEN", "CURSOR_API_KEY", "OPENROUTER_API_KEY"):
        environment.pop(name, None)

    def security(*arguments):
        return subprocess.run(["security", *arguments, str(keychain)], capture_output=True, text=True, env=environment)

    def saved(key):
        result = security("find-generic-password", "-s", "com.ai-reviewer", "-a", key, "-w")
        return result.stdout.strip() if result.returncode == 0 else None

    def run(*arguments, succeeds=True, stdin="", **changes):
        result = subprocess.run(
            [binary, *arguments], capture_output=True, text=True, input=stdin, env={**environment, **changes},
        )
        output = result.stdout + result.stderr
        assert (result.returncode == 0) == succeeds, (arguments, output)
        assert "check-value" not in output, (arguments, "printed a key")
        return output

    support = home / "Library/Application Support/com.ai-reviewer"
    support.mkdir(parents=True)
    config_path = support / "config.json"
    base = json.loads((root / "config/local.example.json").read_text())
    base.update(repoPath=str(root), codexHome=str(home), statePath=str(home / "state.json"))
    plaintext = {**base, **{key: f"check-value-{key}" for key in KEYS}}
    backups = [support / f"config.json.{name}" for name in ("cli-backup", "backup-20260630")]
    everything = [config_path, *backups]
    for path in everything:
        path.write_text(json.dumps(plaintext))
    before = [path.read_bytes() for path in everything]

    # If the keychain refuses, nothing is removed, so no key is lost.
    # The app must notice by itself: trying to save would make macOS show a "Keychain Not Found" dialog.
    refusal = run("engine", "show", AI_REVIEWER_KEYCHAIN=str(home / "missing.keychain-db"))
    assert "still in the config file" in refusal and "No macOS keychain is available" in refusal, refusal
    assert [path.read_bytes() for path in everything] == before

    assert security("create-keychain", "-p", "check").returncode == 0
    security("unlock-keychain", "-p", "check")
    security("set-keychain-settings")
    try:
        # Any command moves the keys of an older version, and changes nothing else.
        run("engine", "show")
        assert {key: saved(key) for key in KEYS} == {key: plaintext[key] for key in KEYS}
        for path in everything:
            assert "check-value" not in path.read_text(), path
            assert json.loads(path.read_text()) == {k: v for k, v in base.items() if k not in KEYS}, path
            assert path.stat().st_mode & 0o777 == 0o600, path

        shown = json.loads(run("config", "show"))
        assert all(shown[key] == "(configured)" for key in KEYS), shown
        assert "(configured)" in run("config", "get", "claudeOAuthToken")
        run("config", "show", "--show-secrets", succeeds=False)
        run("config", "get", "claudeOAuthToken", "--show-secrets", succeeds=False)

        # Saving other settings leaves the keys alone.
        run("config", "set", "maxParallelReviews", "3")
        assert saved("claudeOAuthToken") == "check-value-claudeOAuthToken"

        # A new key is read from standard input. An argument would stay in the shell history.
        run("config", "set", "claudeOAuthToken", "pasted-key", succeeds=False)
        run("config", "set", "claudeOAuthToken", stdin="\n", succeeds=False)
        run("config", "set", "claudeOAuthToken", stdin="two words\n", succeeds=False)
        assert saved("claudeOAuthToken") == "check-value-claudeOAuthToken"
        run("config", "set", "claudeOAuthToken", stdin='check-value-"new"\\$1\n')
        assert saved("claudeOAuthToken") == 'check-value-"new"\\$1'
        # Claude uses one of its two. The one saved last takes the place of the other, and nothing else.
        assert "replaces the claudeOAuthToken" in run("config", "set", "claudeAPIKey", stdin="check-value-api\n")
        assert saved("claudeAPIKey") == "check-value-api" and saved("claudeOAuthToken") is None and saved("cursorAPIKey")
        run("config", "set", "claudeOAuthToken", stdin='check-value-"new"\\$1\n')
        assert saved("claudeOAuthToken") == 'check-value-"new"\\$1' and saved("claudeAPIKey") is None
        run("config", "unset", "openRouterAPIKey")
        assert saved("openRouterAPIKey") is None and "openRouterAPIKey" not in json.loads(run("config", "show"))

        # An old backup cannot bring an old key back.
        backups[0].write_text(json.dumps(plaintext))
        run("config", "restore-backup")
        assert saved("claudeOAuthToken") == 'check-value-"new"\\$1' and saved("openRouterAPIKey") is None
        assert "check-value" not in config_path.read_text()

        # Another config passed with --config is not the app's: its own key is masked and not moved.
        other = home / "other.json"
        other.write_text(json.dumps({**base, "openRouterAPIKey": "check-value-other"}))
        assert "(configured)" in run("config", "--config", str(other), "get", "openRouterAPIKey")
        assert saved("openRouterAPIKey") is None and "check-value-other" in other.read_text()
        # Changing it leaves the key where it was, and puts no copy of it anywhere.
        run("config", "--config", str(other), "set", "maxParallelReviews", "2")
        copy = Path(f"{other}.cli-backup")
        assert "check-value-other" in other.read_text() and json.loads(other.read_text())["maxParallelReviews"] == 2
        assert "check-value-other" not in copy.read_text() and json.loads(copy.read_text())["repoPath"] == str(root), copy
        assert copy.stat().st_mode & 0o777 == 0o600
        run("config", "--config", str(other), "restore-backup")
        assert "check-value-other" in other.read_text(), "going back lost the key"
        assert [p.name for p in home.glob("other.json*") if "check-value" in p.read_text()] == ["other.json"], "a copy of the key"

        # Installing a config with a key in it would do the same.
        before = config_path.read_bytes()
        result = subprocess.run(
            [str(root / "scripts/install.sh"), "--no-build", "--config", str(other)], capture_output=True, text=True, env=environment,
        )
        assert result.returncode == 1 and "holds a provider key" in result.stderr and "check-value" not in result.stderr, result
        assert config_path.read_bytes() == before and not (home / "Applications").exists()
        # Nor may the one it replaces be kept with a key in it, or be replaced while it is the only place with that key.
        clean = home / "clean.json"
        clean.write_text(json.dumps(base))
        config_path.write_text(json.dumps(plaintext))
        files = sorted(path.name for path in support.iterdir())
        result = subprocess.run(
            [str(root / "scripts/install.sh"), "--no-build", "--config", str(clean)], capture_output=True, text=True, env=environment,
        )
        assert result.returncode == 1 and "still hold a provider key" in result.stderr and "check-value" not in result.stderr, result
        assert json.loads(config_path.read_text()) == plaintext and sorted(path.name for path in support.iterdir()) == files
        assert not (home / "Applications").exists()
        config_path.write_bytes(before)
    finally:
        security("delete-keychain")

print("Secret checks passed (migration, backups, refused keychain, no output or arguments, restore, other configs).")
