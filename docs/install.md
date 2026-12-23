# Installing

What you need, how to install, and where the app keeps things. The short version is in the [README](../README.md#quick-start).

## Requirements

- macOS 14 or newer
- Xcode 16 or newer, or matching Xcode Command Line Tools, providing Swift 6
- Git
- one configured review provider:
  - **Codex:** install and authenticate the Codex CLI
  - **Cursor:** install and authenticate Cursor Agent (`agent`), or provide a
    Cursor API key
  - **OpenRouter:** provide `OPENROUTER_API_KEY` or save the key under **Settings**, **Providers**
  - **Claude Code:** install Claude Code, run `claude setup-token`, and save the
    token under **Settings**, **Providers** (or launch with `CLAUDE_CODE_OAUTH_TOKEN` set)
  - **Antigravity:** `brew install --cask antigravity-cli`, then run `agy` once
    and sign in with the Google account that has your Google AI plan
- [Homebrew](https://brew.sh), only to install Codex or Antigravity from the app

The app has no third-party Swift package dependencies. Build-time tools come
from Xcode/macOS, and provider CLIs are runtime dependencies only for the
provider you select.

## Fresh-machine installation

```bash
git clone https://github.com/PeterTimCousins/ai-reviewer.git
cd ai-reviewer
mkdir -p ~/.local/bin
scripts/install.sh
```

Then set it up in the app, as in the [README](../README.md#quick-start). The installer checks the
machine first. To check a provider as well, run:

```bash
scripts/preflight.sh --provider codex # or cursor/openrouter/claude/antigravity
```

The app puts the short command `ai-reviewer` in `~/.local/bin`, which a new Mac does not search. If your terminal
answers `command not found`, run this once and open a new terminal:

```bash
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc
```

### With a config file

You can also write the settings yourself and install them with the app:

```bash
cp config/local.example.json config/local.json
```

Edit `config/local.json` for the repository you want to watch, then install:

```bash
scripts/install.sh --config config/local.json
```

The provider must be signed in before this works. For Claude Code and OpenRouter, install without
`--config` first and save the token or key in the app, or set `CLAUDE_CODE_OAUTH_TOKEN` or
`OPENROUTER_API_KEY` for the install command.

### What the installer does

The installer performs a release build, ad-hoc signs and verifies the app,
installs it to `~/Applications/AI Reviewer.app` and the short `ai-reviewer`
command to `~/.local/bin` (when that folder exists), copies the optional config,
and validates its repository paths, selected provider executable, and provider
authentication. It does not copy provider credentials into the repo.

Pass `--no-build` only when a verified `build/AI Reviewer.app` already exists.
Builds default to release mode; set `AI_REVIEWER_BUILD_CONFIGURATION=debug`
when you specifically need a debug bundle.

### For development

Build and run the checks with:

```bash
scripts/check.sh
scripts/smoke.sh
```

Then use the development bundle directly:

```bash
scripts/smoke.sh
build/AI\ Reviewer.app/Contents/MacOS/ai-reviewer-watcher materialize-head --config config/local.json
build/AI\ Reviewer.app/Contents/MacOS/ai-reviewer-watcher review-head --config config/local.json
build/AI\ Reviewer.app/Contents/MacOS/ai-reviewer-watcher review-once --config config/local.json
build/AI\ Reviewer.app/Contents/MacOS/ai-reviewer-watcher status --config config/local.json
build/AI\ Reviewer.app/Contents/MacOS/ai-reviewer-watcher logs --config config/local.json
```

`config/local.json` is ignored by Git. `config/example.json` is safe for public
use and contains placeholder paths only.

## Where things are kept

- App: `~/Applications/AI Reviewer.app`
- Config: `~/Library/Application Support/com.ai-reviewer/config.json`
- Provider keys: login keychain, service `com.ai-reviewer`. Keys that an older
  version saved in the config or its backups are moved there on the next launch.
  Apple's `security` tool owns the items, so rebuilding the app never triggers a
  permission prompt. The protection is against keys being read or copied by
  accident; a program running as you can still ask the keychain for them.
- Reports: `tmp_docs/reviews/` in the watched project, unless `reportsPath` says otherwise. Git does not
  ignore this folder by itself, so you may want to add it to `.gitignore`.
- Bundles/cache: `~/Library/Caches/com.ai-reviewer/`
- State: `~/Library/Application Support/com.ai-reviewer/state.json`
- Locks: `~/Library/Application Support/com.ai-reviewer/*.lock`
- Logs: `~/Library/Logs/com.ai-reviewer/watcher.log`
