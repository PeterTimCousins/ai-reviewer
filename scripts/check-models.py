"""Exercise model selection and effort validation without calling a provider."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

binary = str(Path(sys.argv[1]).resolve())
root = Path(__file__).resolve().parent.parent

with tempfile.TemporaryDirectory(prefix="ai-reviewer-models-") as temporary:
    # A private home, so the lists saved by the CLIs on this Mac cannot change the result.
    home = Path(temporary).resolve()
    environment = dict(os.environ, CFFIXED_USER_HOME=str(home), HOME=str(home), AI_REVIEWER_DISABLE_APP_COMMANDS="1")
    environment.pop("CURSOR_API_KEY", None)
    config = json.loads((root / "config/local.example.json").read_text())
    config["repoPath"] = str(root)
    config["codexHome"] = str(home)
    config_path = home / "config.json"
    config_path.write_text(json.dumps(config))

    def run(*arguments, succeeds=True):
        result = subprocess.run(
            [binary, "models", "--config", str(config_path), *arguments],
            capture_output=True, text=True, env=environment,
        )
        assert (result.returncode == 0) == succeeds, result.stdout + result.stderr
        return result.stdout + result.stderr

    listing = run("list", "codex")
    assert "gpt-6.1-sol\tdefault=low\t" in listing, listing

    # The config can hold provider tokens, so every save must leave it (and its backup) owner-only.
    config_path.chmod(0o644)
    run("set", "gpt-6.1-sol", "--effort", "medium")
    for saved in (config_path, config_path.with_name("config.json.cli-backup")):
        assert saved.stat().st_mode & 0o777 == 0o600, (saved, oct(saved.stat().st_mode))
    for model in ("gpt-6.1-sol", "gpt-6-astra", "gpt-6-sol", "gpt-6-luna"):
        assert model + "\t" in listing, listing
        run("set", model, "--effort", "medium")
        selection = json.loads(config_path.read_text())["instructionSet"]["engineModels"]["codex"]
        assert selection["defaultModel"] == model
        assert selection["defaultReasoningEffort"] == "medium"
        before = config_path.read_bytes()
        run("set", model, "--effort", "ultra", succeeds=False)
        assert config_path.read_bytes() == before

    # A slip in the options changes nothing, least of all the model that every agent shares.
    before = config_path.read_bytes()
    for slip in (["--agent"], ["--agent", "--effort", "low"], ["--agent", "nobody"], ["--agnet", "security"], ["security"], ["--effort"]):
        run("set", "gpt-6-luna", *slip, succeeds=False)
        assert config_path.read_bytes() == before, slip
    agents = json.loads((root / "profiles/default-review.json").read_text())["agents"]
    run("set", "gpt-6-luna", "--agent", agents[0]["id"])
    status = json.loads(subprocess.run(
        [binary, "status", "--config", str(config_path), "--json"], capture_output=True, text=True, env=environment, check=True,
    ).stdout)
    assert status["configuredAgents"] == len(agents), status["configuredAgents"]
    config_path.write_bytes(before)

    # The cached catalogue must remain authoritative, including effort defaults.
    (home / "models_cache.json").write_text(json.dumps({"models": [{
        "slug": "gpt-6.1-sol", "visibility": "list", "supported_in_api": True,
        "default_reasoning_level": "low",
        "supported_reasoning_levels": [{"effort": effort} for effort in ("low", "medium", "ultra")],
    }]}))
    assert run("list", "codex").strip() == "gpt-6.1-sol\tdefault=low\tefforts=low,medium"
    run("set", "gpt-6.1-sol", "--effort", "medium")
    before = config_path.read_bytes()
    run("set", "gpt-6.1-sol", "--effort", "max", succeeds=False)
    run("set", "gpt-6-luna", "--effort", "medium", succeeds=False)
    assert config_path.read_bytes() == before

    # Claude models accept the Claude Code effort levels and reject unknown ones atomically.
    listing = run("list", "claude")
    for model in ("claude-opus-5-6", "claude-sonnet-5-6", "claude-opus-5-5"):
        assert f"{model}\tdefault=high\tefforts=low,medium,high,xhigh,max" in listing, listing
    run("set", "claude-sonnet-5-5", "--provider", "claude", "--effort", "xhigh")
    selection = json.loads(config_path.read_text())["instructionSet"]["engineModels"]["claude"]
    assert selection["defaultModel"] == "claude-sonnet-5-5"
    assert selection["defaultReasoningEffort"] == "xhigh"
    before = config_path.read_bytes()
    run("set", "claude-sonnet-5-5", "--provider", "claude", "--effort", "ultra", succeeds=False)
    run("set", "not-a-model", "--provider", "claude", succeeds=False)
    assert config_path.read_bytes() == before

    # Cursor offers its first-party Composer and Grok models; other vendors' models are rejected.
    listing = run("list", "cursor")
    for model in ("composer-2.5", "grok-4.7", "grok-4.6"):
        assert model in listing.split(), listing
    run("set", "grok-4.7", "--provider", "cursor")
    assert json.loads(config_path.read_text())["instructionSet"]["engineModels"]["cursor"]["defaultModel"] == "grok-4.7"
    before = config_path.read_bytes()
    run("set", "gpt-6.1-sol", "--provider", "cursor", succeeds=False)
    run("set", "claude-opus-5-5", "--provider", "cursor", succeeds=False)
    assert config_path.read_bytes() == before

    # Antigravity offers Google's Gemini models with the effort level in the model ID; no separate effort.
    listing = run("list", "antigravity")
    for model in ("gemini-4-neon-high", "gemini-4-carbon-low", "gemini-4-hydrogen-xhigh"):
        assert model in listing.split(), listing
    run("set", "gemini-4-neon-high", "--provider", "antigravity")
    selection = json.loads(config_path.read_text())["instructionSet"]["engineModels"]["antigravity"]
    assert selection["defaultModel"] == "gemini-4-neon-high"
    before = config_path.read_bytes()
    run("set", "gemini-4-neon-high", "--provider", "antigravity", "--effort", "high", succeeds=False)
    run("set", "google/gemini-2.5-pro", "--provider", "antigravity", succeeds=False)
    run("set", "claude-opus-5-5", "--provider", "antigravity", succeeds=False)
    run("set", "gemini-4-neon-high", "--provider", "codex", succeeds=False)
    assert config_path.read_bytes() == before

    # Claude Code's own catalogue replaces the built-in list: newest file, exact IDs, no disabled models.
    catalog = home / ".claude/cache/model-catalog"
    catalog.mkdir(parents=True)

    def write_catalog(name, fetched_at, models):
        (catalog / name).write_text(json.dumps({"fetchedAt": fetched_at, "catalog": {"config": {"models": models}}}))

    levels = {"effort_levels": ["low", "medium", "high"], "default_effort": "medium"}
    write_catalog("old-cc.json", 1, [{"id": "claude-old-1"}])
    write_catalog("new-cc.json", 2, [
        {"id": "claude-next-9", "runtime": levels}, {"id": "claude-plain-1"},
        {"id": "claude-gone-1", "disabled": True}, {"id": "opus"},
    ])
    write_catalog("new-cc.badges.json", 3, [{"id": "claude-badge-1"}])
    assert run("list", "claude").splitlines() == [
        "claude-next-9\tdefault=high\tefforts=low,medium,high", "claude-plain-1\tdefault=none\tefforts=none",
    ], run("list", "claude")
    run("set", "claude-next-9", "--provider", "claude", "--effort", "low")
    run("set", "claude-next-9", "--provider", "claude", "--effort", "max", succeeds=False)
    run("set", "claude-gone-1", "--provider", "claude", succeeds=False)
    (catalog / "old-cc.json").unlink()
    (catalog / "new-cc.json").write_text('{"catalog": "changed format"}')
    assert "claude-opus-5-6\t" in run("list", "claude"), "an unreadable catalogue must fall back"

    # Cursor is asked for its list. It gets the key through the environment, never as an argument.
    agent = home / ".local/bin/agent"
    agent.parent.mkdir(parents=True)
    calls = home / "calls"

    def write_agent(body):
        agent.write_text(f'#!/bin/sh\necho "$* key=$CURSOR_API_KEY" >> "{calls}"\n{body}\n')
        agent.chmod(0o755)

    write_agent("printf 'Available models\\n\\ncomposer-9 - Composer 9 (current)\\ngrok-9-fast - Grok\\ngpt-9 - GPT\\n'")
    assert "composer-2.5" in run("list", "cursor").split() and not calls.exists(), "a signed-out engine was asked"
    # Cursor's own settings are there without a sign-in too.
    cursor_home = home / ".cursor"
    cursor_home.mkdir(exist_ok=True)
    for name, content in (("auth.json", '{"version": 1}'), ("auth.json", '{"accessToken": ""}'), ("auth.json", '{"apiKey": "check-key"}'), ("cli-config.json", '{"version": 1, "authInfo": {}}')):
        (cursor_home / name).write_text(content)
        run("list", "cursor")
        assert not calls.exists(), f"{name} {content} is not a sign-in"
    (cursor_home / "cli-config.json").write_text('{"authInfo": {"authId": "someone"}}')
    assert "composer-9" in run("list", "cursor") and calls.read_text() == "models key=\n", calls.read_text()
    for leftover in (calls, cursor_home / "cli-config.json", cursor_home / "auth.json", *home.glob("Library/Application Support/com.ai-reviewer/model-lists.json")):
        leftover.unlink()
    environment["CURSOR_API_KEY"] = "check-key"
    assert run("list", "cursor").split() == ["composer-9", "grok-9-fast"]
    assert run("list", "cursor").split() == ["composer-9", "grok-9-fast"]
    run("set", "composer-9", "--provider", "cursor")
    run("set", "gpt-9", "--provider", "cursor", succeeds=False)
    assert calls.read_text() == "models key=check-key\n", calls.read_text()
    lists = home / "Library/Application Support/com.ai-reviewer/model-lists.json"
    assert lists.stat().st_mode & 0o777 == 0o600

    # A name missing from the saved list is looked up again; a failed lookup keeps the saved list.
    write_agent("echo 'composer-10 - Composer 10'")
    run("set", "composer-10", "--provider", "cursor")
    write_agent("exit 1")
    run("set", "composer-11", "--provider", "cursor", succeeds=False)
    assert run("list", "cursor").split() == ["composer-10"]

    # Whatever Cursor prints, the key it was given is never on the disk: not while it is busy, and not in the saved list.
    environment["CURSOR_API_KEY"] = "sk-short"
    write_agent('echo "composer-12 - Composer 12"; echo "composer-$CURSOR_API_KEY - $CURSOR_API_KEY"; sleep 2')
    calls.unlink()
    asking = subprocess.Popen(
        [binary, "models", "--config", str(config_path), "set", "composer-12", "--provider", "cursor"],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=environment,
    )
    while not calls.exists():
        assert asking.poll() is None, asking.communicate()
        time.sleep(0.05)
    time.sleep(0.7)
    calls.unlink()
    assert asking.poll() is None

    def holding():
        temporary_files = Path(tempfile.gettempdir()).glob("ai-reviewer-capture-*")
        return [file for file in (*home.rglob("*"), *temporary_files) if file.is_file() and b"sk-short" in file.read_bytes()]

    assert not holding(), holding()
    output, _ = asking.communicate(timeout=20)
    calls.unlink(missing_ok=True)
    assert asking.returncode == 0 and "sk-short" not in output and not holding(), (output, holding())

print("Model selection checks passed (live lists, fallback, cache, effort validation, atomic rejection).")
