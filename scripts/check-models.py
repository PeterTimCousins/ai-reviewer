"""Exercise model selection and effort validation without calling a provider."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

binary = str(Path(sys.argv[1]).resolve())
root = Path(__file__).resolve().parent.parent

with tempfile.TemporaryDirectory(prefix="ai-reviewer-models-") as temporary:
    home = Path(temporary)
    config = json.loads((root / "config/local.example.json").read_text())
    config["repoPath"] = str(root)
    config["codexHome"] = str(home)
    config_path = home / "config.json"
    config_path.write_text(json.dumps(config))

    def run(*arguments, succeeds=True):
        result = subprocess.run(
            [binary, "models", "--config", str(config_path), *arguments],
            capture_output=True, text=True,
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
    assert "claude-opus-5-5\tdefault=high\tefforts=low,medium,high,xhigh,max" in listing, listing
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

print("Model selection checks passed (fallback, cache, effort validation, atomic rejection).")
