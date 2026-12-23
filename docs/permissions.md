# Permissions and privacy

What the app and each provider can reach on your Mac. The reasons behind it are in [Architecture](architecture.md).

## The policy

AI Reviewer should be the only process that receives access to the watched
repository. Codex should not be granted Full Disk Access and should not need
direct access to removable volumes or protected folders.

### What every provider can reach

`ai-reviewer-watcher project-tools <folder>` is a small server that offers three
tools over the Model Context Protocol: `list_files`, `search_files` and
`read_file`. The app has each provider start it, inside the provider's sandbox, for
the copy of the project. It opens only files it listed itself, so full paths, `..`
and links lead nowhere, and it can write nothing. For OpenRouter, which has no
command of its own, the app runs the same tools and sends back what they return.

A provider starts in an empty folder, so it finds no `AGENTS.md`, `CLAUDE.md`,
settings or hooks of the reviewed project, nor the answers of other agents.

Codex subprocesses run with:

- a per-run `sandbox-exec` profile that only allows reads from the copy of the
  project, narrowed per-run Codex auth/config, scratch directories, and required
  system tool/runtime paths
- `env -i`
- scratch `HOME`
- scratch `TMPDIR`
- per-run `CODEX_HOME` containing copied auth/config material, not the user's
  full Codex home; the refresh token stays behind, because it works only once
- minimal `PATH`
- `codex --ask-for-approval never exec`
- `-c approval_policy="never"` (required by Codex 0.174+, which ignores the global flag for `exec`)
- `--sandbox read-only`
- `--ephemeral`, except for the session that reads the commit once for all agents;
  each agent continues a copy of it, and it is deleted with the run
- `--ignore-user-config`
- `--ignore-rules`
- `-c features.<name>=false` for the apps, plugins, browser and other features that
  come with the ChatGPT account and run outside the sandbox, and
  `-c web_search="disabled"`

The outer macOS sandbox permits read-only access to CFPreferences shared-memory
segments so Codex can load managed configuration. It does not permit shared-memory
writes or unrelated shared-memory reads. `scripts/check.sh` verifies this boundary
and that the live repository remains unreadable from the review sandbox.

Its shell, file and image tools are switched off with `-c features.<name>=false`:
Codex cannot start commands inside another sandbox, and it needs none with the
project tools. Those are required, so a run without them fails instead of
reviewing half blind.

Claude Code subprocesses run under the same per-run `sandbox-exec` profile, with:

- a minimal environment set on the process (no inherited variables; the
  credential is passed in the environment, never in argv)
- scratch `HOME` and `TMPDIR`, `DISABLE_AUTOUPDATER=1`, and
  `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1`
- `--tools ""` and the project tools through `--mcp-config`: no file, shell, write,
  edit, or web tools of its own exist
- `--permission-mode dontAsk`: anything that would prompt is denied
- `--restricted`: ignores user, project, and local settings files
- `--strict-mcp-config`, `--disable-slash-commands`, `--no-session-persistence`

`--bare` is not used because it ignores subscription tokens.

Antigravity subprocesses run under the same per-run `sandbox-exec` profile, with:

- a minimal environment set on the process, scratch `HOME` and `TMPDIR`, and
  `AGY_CLI_DISABLE_AUTO_UPDATE=true`
- `HOME/Library/Keychains` in the scratch home linked to the real keychain
  folder; the sandbox may read only that folder entry and `login.keychain-db`,
  which is encrypted with your Mac login password. No other part of the real
  home is readable.
- `--no-server`: an embedded language server inside the sandbox, rather than
  attaching to a shared server outside it
- `--settings` with session-only permissions: the project tools are allowed, and
  `read_file` for its own folder in the scratch home, where it keeps how they work
  and what they returned; `read_file` is denied for the keychain folder, and
  `write_file`, `command`, `read_url`, `execute_url` and `download_url` altogether.
  Headless print mode auto-denies anything else that would prompt.
- `--disable-slash-commands`, and the prompt sent as one NDJSON message on stdin
  (`--input-format stream-json --output-format stream-json`)

Antigravity has no supported way to switch individual tools off, so some tools
still exist. `search_web` runs a Google search; it can send a query, but not files,
to Google, the same company that already receives the review prompt.
Subagents can be created, but they inherit the deny rules. In testing, reads outside
the project's copy, shell commands, file edits and URL fetches were all blocked.

Cursor is not run under the app's `sandbox-exec` profile. It brings a sandbox of its own, and runs with:

- `--mode ask` and `--sandbox enabled`, in an empty folder, with the project tools approved
- a minimal environment, scratch `TMPDIR`, and a per-run `CURSOR_HOME`
- scratch `HOME` when a Cursor API key is used. When you are signed in with your account instead, `HOME` is
  your real home folder, so only Cursor's own sandbox keeps it away from your other files.

Its own tools are not switched off. Save a Cursor API key under **Settings**, **Providers** if you want it kept out of
your home folder.

No run can use the system's shared temporary folders, where other apps keep files.
Each has a temporary folder of its own.

Provider keys are in the login keychain, not in the config. The config still
names private projects and holds your prompts, so the app writes it and its
backups with owner-only permissions (`0600`) and tightens older copies on launch.

Deny unrelated macOS permission prompts such as Media Library, Photos, Contacts,
Calendar, Camera, and Microphone.
