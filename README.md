# AI Reviewer

AI Reviewer is a macOS utility for running background AI code reviews without
granting the AI CLI broad disk permissions.

The intended model is:

1. A stable macOS app/helper watches a configured Git repository.
2. The app is the only process granted access to that repository, including
   removable volumes.
3. For each commit, the app takes a clean copy of the project out of Git, as it was
   at that commit. Secrets that are not committed, unfinished work and ignored files
   are not in it. It is deleted when the review ends.
4. Every provider gets the commit and its diff, and the same three read-only tools
   to list, search and read that copy. It has no other files, commands or network
   tools of its own to use, apart from the exceptions under Permission Policy.
5. The app copies the final review report back to the configured reports path.

## Status

This is early-stage software. The current app can:

- build a small macOS app bundle with bundle identifier `com.ai-reviewer`
- open a manager window when launched normally
- validate a local JSON config
- start and stop an app-owned repository HEAD watcher from the manager window
- optionally register the app as a macOS login item
- start the watcher when the app opens
- optionally hide the Dock icon
- show recent Git commit history with completed, failed, skipped, running, and
  pending review state
- load completed review output and watcher logs in the app
- manually queue a rerun for a selected commit
- watch a repository HEAD in the foreground from the CLI
- materialize the current HEAD into a local cache bundle
- run Codex, Cursor Agent, Claude Code, Antigravity or OpenRouter against a clean copy of the commit
- run profile-driven specialist reviews from bundled or user-selected JSON
  profiles
- copy completed review reports back to the configured reports directory
- track reviewed, skipped, and failed SHAs in local state

## Quick Start

### Requirements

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

The app has no third-party Swift package dependencies. Build-time tools come
from Xcode/macOS, and provider CLIs are runtime dependencies only for the
provider you select.

Check a machine before installation with:

```bash
scripts/preflight.sh --install
scripts/preflight.sh --provider codex # or cursor/openrouter/claude/antigravity
```

### Fresh-machine installation

```bash
git clone https://github.com/PeterTimCousins/ai-reviewer.git
cd ai-reviewer
cp config/local.example.json config/local.json
```

Edit `config/local.json` for the repository you want to watch, then install:

```bash
scripts/install.sh --config config/local.json
```

The installer performs a release build, ad-hoc signs and verifies the app,
installs it to `~/Applications/AI Reviewer.app` and the short `ai-reviewer`
command to `~/.local/bin` (when that folder exists), copies the optional config,
and validates its repository paths, selected provider executable, and provider
authentication. It does not copy provider credentials into the repo. You can
instead omit `--config` and complete setup in the app.

For development, build and run checks with:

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

### CLI control plane

The same `ai-reviewer-watcher` binary is the primary automation and setup
surface. `scripts/install.sh` also puts a short command, `ai-reviewer`, in
`~/.local/bin` when that folder exists; it runs the installed binary, and the
full path below always works too:

```bash
"$HOME/Applications/AI Reviewer.app/Contents/MacOS/ai-reviewer-watcher" --help
```

Two things keep commands short:

- `--config <path>` is optional. Without it the app's own config is used
  (`~/Library/Application Support/com.ai-reviewer/config.json`), which is the
  one the app and its watcher run on. Pass `--config` only for another config.
- A commit can be a sha, a short sha, or anything Git resolves from the current
  directory (`HEAD`, `HEAD~1`, a branch). Left out, it means `HEAD`.

Run `ai-reviewer --help` for the complete command list. Common operations:

```bash
ai-reviewer reviews wait
ai-reviewer reviews wait <commit> <commit> --timeout 540 --json
ai-reviewer reviews show
ai-reviewer reviews show <commit> --json
ai-reviewer reviews run <commit> --provider codex --wait
ai-reviewer reviews rerun <commit> --wait
ai-reviewer reviews list failed
ai-reviewer reviews list all --json --limit 100 --offset 0
ai-reviewer reviews queue-pending
ai-reviewer reviews reconcile
ai-reviewer status
ai-reviewer status --json
ai-reviewer activity
ai-reviewer activity --json --check
ai-reviewer activity dismiss-errors
ai-reviewer logs
ai-reviewer watcher start
ai-reviewer watcher stop
ai-reviewer engine set codex
ai-reviewer models set gpt-6.1-sol --effort medium
ai-reviewer models set gpt-6.1-sol --effort high --agent workflow
ai-reviewer config set maxParallelReviews 4
ai-reviewer config restore-backup
ai-reviewer instruction-set export /tmp/reviewer-instructions.json
ai-reviewer app tab logs
```

Provider keys are kept in the macOS login keychain, never in the config, and no
command prints them. Save one with `ai-reviewer config set claudeOAuthToken`
(or `claudeAPIKey`, `cursorAPIKey`, `openRouterAPIKey`), which asks for the key
instead of taking it as an argument, so it stays out of the shell history. Remove
one with `config unset`. `config show` only says whether a key is configured.
CLI mutations validate the decoded config and model-specific Codex effort,
write atomically, retain the previous file as `config.json.cli-backup`, and tell
the running app to reload so stale GUI fields cannot overwrite terminal changes.
The `app` command can show, refresh, quit, or switch the running app between its
pages: `app tab` takes `reviews`, `instruction-set` (the agents), `providers`, `settings`,
and `logs` (how things stand).

### After a commit: wait for the review

An agent that has just committed needs one command, run from the worktree it
committed in:

```bash
ai-reviewer reviews wait
```

It blocks until the review of `HEAD` has a result and prints it: the outcome,
what to do next, the verdict, every finding, and the path of the full report.
There is nothing to poll and nothing to parse. Name commits to wait for several
at once (`reviews wait <a> <b> HEAD`), and add `--json` for the same thing as
data.

```text
finished: 1 review finished: WARN, 2 findings.
next: Read the findings and deal with them. Each review names its full report.

0a1b2c3d4 completed WARN, 2 findings in feature-checkout: feat(checkout): take payment before confirming the order
  report: /path/to/repo/reviews/feature-checkout-0a1b2c3d4-20260101-120000.md
  [80|correctness] src/checkout/confirm.ts:102 - ...
  [40|quality] src/checkout/totals.ts:41 - ...
```

The first word and the exit code say which of four things happened:

| Outcome | Exit | Meaning | What to do |
| --- | --- | --- | --- |
| `finished` | 0 | Every review has a result: `completed` with a verdict, or `skipped` (`[skip-review]`, a merge commit, a diff over the limit, nothing in it for any agent). It does not mean the review passed. | Read the verdict and the findings. |
| `failed` | 10 | A review ended without a report, and the reviewer is otherwise working. | Run the `reviews rerun <commit> --wait` command given on the `next:` line. |
| `blocked` | 20 | The reviewer cannot review: the watcher is stopped, or reviews are failing for a reason that affects all of them (signed out, plan limit, three failures in a row). | Stop waiting and tell the user. |
| `timeout` | 30 | Still running, or not started yet, when `--timeout` ran out. Not a failure. | Run the same command again. |

Exit 1 is a mistake in the command: an unknown commit, a commit that was
amended or rebased away while being waited for, or a directory that is not the
reviewed repository.

`--timeout` is in seconds and defaults to 1800. Give it a value below the
caller's own command timeout, so that the wait ends with a clear `timeout`
rather than being killed. `--timeout 0` checks once and returns, which makes
`reviews wait <a> <b> <c> --timeout 0` the way to ask where several commits
stand right now. While waiting, state changes are written to standard error
(`waiting for 0a1b2c3d4 in feature-checkout: running`); with `--json`, nothing
is.

`reviews wait --json` prints one object:

```json
{
  "outcome": "finished",
  "exitCode": 0,
  "summary": "1 review finished: WARN, 2 findings.",
  "advice": "Read the findings and deal with them. Each review names its full report.",
  "waitedSeconds": 184,
  "reviews": [{
    "sha": "...", "shortSha": "...", "subject": "...", "status": "completed",
    "verdict": "WARN", "findings": ["[80|correctness] src/...:102 - ..."],
    "reportPath": "...", "failure": null, "progress": null,
    "worktree": { "id": "feature-checkout", "path": "...", "branch": "..." }
  }],
  "reviewer": { "health": "ok", "summary": "...", "watcherRunning": true, "willReviewNewCommits": true }
}
```

Each entry in `reviews` is what `reviews show --json` prints for that commit,
plus `progress` (`agentsStarted`, `agentsFinished`, `startedAt`) while it is
running. `status` is one of `pending`, `queued`, `running`, `completed`,
`failed` or `skipped`.

### Choose settings for a single review

Use `reviews run` or `reviews rerun` to queue one fresh review of a commit
listed by the app. Both accept the same options. For example, after a Claude
usage limit, request Codex with its saved agent settings.

```bash
ai-reviewer reviews rerun HEAD --provider codex --wait --json
```

To choose a model and effort for the review, then give one specialist
different settings, use the agent ID from the active profile. This example
uses the default profile.

```bash
ai-reviewer reviews run HEAD --provider codex --model gpt-6.1-sol --effort medium \
  --agent-model correctness=gpt-6-astra --agent-effort correctness=high --wait
ai-reviewer reviews show HEAD --json
```

- One provider handles the review. Omit `--provider` to keep the app's current
  provider. There is no automatic switch when a provider fails.
- Agent options take priority over review-wide options, then saved settings.
  Repeat `--agent-model` or `--agent-effort` for different agents. These options
  leave the profile's rules for deciding which agents run intact. Check the
  available models and efforts with `ai-reviewer models list codex`.
- The app validates and holds these settings for this request in its normal
  queue. The watcher and saved preferences remain unchanged. Use `engine set`
  and `models set` for persistent changes. `models set --agent` gives that agent a
  model of its own, as the window does: it runs on it, on that provider, until it is
  given the same one as the others again.
- Without `--wait`, the command returns when the app accepts the request.
  Add `--wait` to wait for this request's result, with the same timeout and
  exit codes as `reviews wait`. A queued or running duplicate is rejected.
  Use `reviews wait HEAD` to follow an existing review.
- `reviews show --json` and `--wait --json` include an `execution` object keyed by
  agent ID. Each entry records the provider, model and effort selected for
  execution. A null field means the provider chooses a default or the option
  does not apply. Older records without this information return `null` for
  `execution`. The settings survive bundle eviction.
- Only a new report takes the place of the one a commit has. When reviewing it
  again fails or is skipped, the earlier review stays, and `laterRun` holds the
  `status`, `detail` and `failure` of the new try. It is `null` otherwise. The
  request itself still ends as failed for whoever waits for it.

When a commit appears in several worktrees, use the `ledgerKey` from
`reviews list --json` to select one explicitly. Otherwise the command follows
the same selection as `reviews show`.

### How findings are scored

Every finding is one line, `[score|category] path:line - explanation`. The app
sets the scale, the verdict and what counts as a finding in any project; the
instruction set says what matters in yours. The Agents page shows the app's own
rules under "What every agent is told".

A finding names something that can go wrong. Style, naming and repetition are not
findings by themselves; upkeep counts only when a later change can go wrong while
every check still passes.

The score says how bad the result is for whoever it happens to if nobody fixes it,
not how sure the reviewer is.

| Score | Meaning |
| --- | --- |
| 95-100 | In ordinary use, money or data is lost, taken or shown to the wrong person, or the system stops. |
| 90 | Somebody in an ordinary situation loses something they are owed, cannot go on, or gets access they should not have. |
| 80 | The same, in a situation that is unusual but will happen. |
| 50-70 | Something goes wrong and can be put right without loss, or the loss takes several unlikely things at once. |
| 30-40 | A document, a test or a second copy of a rule can lead the next person to a wrong decision. |
| 10-20 | A loose end, such as a comment that is no longer true. |

The verdict comes from the highest score in the report: `FAIL` at 95 or above,
`WARN` at 80 or above, otherwise `PASS`. A `PASS` can therefore carry findings.
Those are minor notes: they are reported so that a pattern, or a small sign of a
larger problem, is not lost, and they never change the verdict. Reviewers are
told to use the whole scale and to say when a minor issue repeats or points at
something bigger.

Findings are listed highest score first. `category` is always the category of
the specialist that raised the finding, whatever label the model wrote, so
findings can be grouped by specialist. Reviewers point at the line that causes a
problem, not at every place that shows it. When several name the same problem in
the same file, it is listed once, in the words of the highest score, with everyone
who raised it.

### Is the reviewer healthy?

`activity` is the command for an agent (or a script) that needs to know whether
to trust the reviewer and carry on. It reports what the window
shows: what is being reviewed, whether the watcher is running and over how many
worktrees, and the errors from the last 7 days with a verdict on each.

```json
{
  "health": "ok",
  "summary": "Nothing needs attention. 3 errors in the last 7 days cleared on their own.",
  "willReviewNewCommits": true,
  "watcher": { "running": true, "worktrees": 4, "repository": "my-repo", "since": "..." },
  "reviewing": [{ "sha": "...", "subject": "...", "worktree": "...", "agentsStarted": 7, "agentsFinished": 4 }],
  "errors": [{
    "kind": "worktree-removed", "severity": "transient", "needsAction": false, "resolved": false,
    "title": "...", "message": "...", "advice": "Nothing to do. ...",
    "count": 3, "firstSeen": "...", "lastSeen": "...", "sha": null, "worktree": null
  }],
  "errorCounts": { "blocking": 0, "needsAction": 0, "transient": 3, "resolved": 0 },
  "consecutiveFailedReviews": 0,
  "lastSuccessfulReviewAt": "..."
}
```

`health` is the one field to branch on:

| `health` | Meaning | `--check` exit |
| --- | --- | --- |
| `ok` | Nothing to do. Any errors listed are `transient` or `resolved`. | 0 |
| `attention` | One or more reviews did not finish and can be rerun. Other commits are still reviewed. | 10 |
| `blocked` | No review can finish until something is fixed, or the last three reviews all failed. Do not wait for a review; report it. | 20 |

Each error carries a `severity` and an `advice` sentence saying what to do:

- `transient`: cleared on its own, such as a worktree deleted while it was
  being checked. Never a reason to stop.
- `attention`: one commit's review did not finish (the engine exited or timed
  out). `advice` gives the `reviews rerun <sha> --wait` command.
- `blocking`: the engine is signed out or missing, its plan limit is reached,
  the Xcode license is not accepted, or a setting is invalid. A blocking error
  that is followed by a successful review is marked `resolved` and stops
  counting.

`willReviewNewCommits` is false when the watcher is stopped or health is
`blocked`. `status` shows the same `health` line, and a failed review in
`reviews show --json` or `reviews list --json` carries a `failure` object with
the same `kind`, `severity`, and `advice`.

`activity dismiss-errors` (or **Ignore** under **Not reviewed**) hides every
error recorded so far from the window and from `activity`. Nothing is deleted:
the watcher log and the ledger keep them, failed reviews can still be rerun,
and anything that happens afterwards is reported again.

Terminal review queries are ledger-first, so completed, failed, and skipped
records remain available beyond the configured recent-history sweep. `--json`
list output is metadata-only and supports `--limit` and `--offset`; this avoids
opening thousands of historical artifacts. `reviews show --json` includes the
resolved verdict and findings. Bounded list enrichment is available with
`--json --details --limit <count>` for counts up to 100.

Review profiles live under `profiles/`. A blank `reviewProfilePath` uses the
bundled default profile (`default-review.json`) regardless of provider. Every
profile in `profiles/` is copied into the app when it is built, so an installed
app can use its own copy, which changes only when the app is reinstalled.
Keep a profile about a private project out of the repository, next to the settings:

```bash
ai-reviewer config set reviewProfilePath "~/Library/Application Support/com.ai-reviewer/profiles/my-review.json"
```

Pointing `reviewProfilePath` at a file in a source checkout also works, but
then live reviews follow whatever that checkout has on disk, including a
branch switch. To use a
specific profile, set `reviewProfilePath` to an absolute path. Private repo-specific
profiles can live under `profiles/local/` (git-ignored).

Models, agents and their instructions are set on the **Agents** page. Sign-in, tokens, and
API keys are under **Settings**, **Providers**. The model picker offers the effort levels each
model has. For Codex, supported effort values and defaults are loaded from Codex's
`models_cache.json`, so changing models cannot carry an unsupported effort label
into the next review. Ultra is deliberately excluded because it delegates to
native Codex subagents, while AI Reviewer already owns that orchestration layer.
These overrides are stored in the main app config so you no
longer need separate `default-review-cursor.json` or cursor-specific profile
files to switch engines.

Model selections are remembered per engine, so switching engines and back
restores each engine's default and per-agent models; prompts are shared by all
engines. A model is only used by the engine it belongs to (`claude-*` and the
Claude aliases for Claude Code, `vendor/model` IDs for OpenRouter, Cursor's first-party
`composer-*` and `grok-*` models for Cursor, `gemini-*` for Antigravity, everything
else for Codex). Profile models such as `gpt-*` are never
copied into another engine's selection, incompatible stored models are removed
when the app loads its config, and an agent without a compatible model inherits
the engine's default. Claude Code rows also have an effort selector.

Model menus follow what each engine reports, so new models appear without an app
update:

| Engine | Source |
|---|---|
| Codex | `models_cache.json` in the Codex home |
| Claude Code | The list Claude Code saves in `~/.claude/cache/model-catalog` |
| Antigravity | `agy models`, Google's own models only |
| Cursor | `agent models` when signed in, Composer and Grok only |
| OpenRouter | A short built-in list; its full catalog is too long for a menu |

Codex and Claude Code refresh their files when you use them. The Antigravity and
Cursor lists are saved in `model-lists.json` beside the config and refreshed when
the window is open or `ai-reviewer models list` runs, at most every ten minutes.
A built-in list is used until an engine has reported its own. Any other model that
belongs to the engine can be set with `ai-reviewer models set`.

The local example uses GPT-6.1 Sol at medium effort for substantive review.
GPT-6 Luna is the economical option for focused compliance and quality passes;
GPT-6 Astra is available for deliberately selected difficult reviews. Existing
model selections remain explicit overrides and are not automatically migrated.
Without a Codex model cache, the picker includes the GPT-6 family and supports
`low`, `medium`, `high`, `xhigh`, and `max`; with a cache, Codex's exact model
availability and effort defaults take precedence.

As of 30 September 2026, OpenAI's standard API prices per million tokens for
prompts up to 272K input tokens are:

| Model | Input | Cached input | Output |
| --- | ---: | ---: | ---: |
| GPT-6.1 Sol | $2.00 | $0.10 | $10.00 |
| GPT-6 Sol | $2.00 | $0.20 | $10.00 |
| GPT-6 Luna | $0.10 | $0.01 | $0.50 |
| GPT-6 Astra | $10.00 | $1.00 | $50.00 |
| GPT-5.6 Sol | $4.00 | $0.40 | $20.00 |
| GPT-5.6 Terra | $2.00 | $0.20 | $12.00 |
| GPT-5.6 Luna | $0.20 | $0.02 | $1.20 |

These are [API token prices](https://developers.openai.com/api/docs/pricing),
not Codex subscription usage rates or a measured review-quality comparison.
Preserve each specialist's effort when migrating and compare representative
reviews before changing its quality tier. See the
[GPT-6 migration guidance](https://developers.openai.com/api/docs/guides/latest-model#migration-quickstart).

Codex review subprocesses explicitly disable native multi-agent delegation because
AI Reviewer already owns the specialist orchestration. Each specialist therefore
runs at its selected effort and completes its assigned pass directly, without
creating another layer of Codex agents.

Set `aiProvider` to `cursor` (or choose one of its models on the Agents page)
to run reviews through the Cursor Agent CLI instead of Codex. The app still
materializes bundles and keeps the AI away from the live repository; only the
executor and bundled instruction profile change.

Set `aiProvider` to `openrouter` (or choose one of its models on the Agents
page) to run the same specialist review passes through OpenRouter's chat
completions API. The default OpenRouter model is `deepseek/deepseek-v4-pro`.
Save an API key under **Settings**, **Providers** or launch the app with
`OPENROUTER_API_KEY` set.

Set `aiProvider` to `claude` (or choose one of its models on the
Agents page) to run the specialist passes through the Claude Code CLI (`claude -p`).
Reviews run with an isolated scratch home, so the Keychain login from your
interactive `claude` session is not visible to them. Save one of these under
**Settings**, **Providers** or with `ai-reviewer config set`:

- `claudeOAuthToken`: a one-year token from `claude setup-token`. This uses your
  Claude subscription (Pro, Max, Ultra, Team, or Enterprise) and counts against
  its usage limits. You can also launch the app with `CLAUDE_CODE_OAUTH_TOKEN` set.
- `claudeAPIKey`: an Anthropic API key, billed to the API rather than the plan.
  Saving one of the two replaces the other. `CLAUDE_CODE_OAUTH_TOKEN` in the
  environment goes before a saved API key. `ANTHROPIC_API_KEY` is
  deliberately not read from the environment, so the API is never billed by
  accident.

The model picker on the Agents page lists the exact model IDs that Claude Code offers
your account, such as `claude-opus-5-6`, so reviews stay on a pinned version. `claudeModel` also accepts a typed Claude Code alias such as
`opus`, which follows the newest model in that family; when empty, Claude Code's
default model is used. Effort levels also come from Claude Code's list, usually
`low` to `max`, defaulting to `high` in the picker. Claude Code's print mode can exit with status
0 while reporting an error, so AI Reviewer checks `is_error` in the JSON result.
A usage limit pauses reviews on that engine until it works again.

Set `aiProvider` to `antigravity` (or choose one of its models on the
Agents page) to run the specialist passes through Google's Antigravity
CLI (`agy`). It uses your Google sign-in, so reviews count against your Google AI
plan; no Gemini API key is read or needed. Install the CLI with
`brew install --cask antigravity-cli` and sign in by running `agy` once.
Antigravity keeps that sign-in in the macOS login keychain, which review runs
reach through their scratch home (see Permission Policy).

The picker lists the Gemini models your plan offers by exact ID, read from
`agy models`. Most IDs include a thinking level, for example `gemini-4-neon-high`,
so there is no separate effort selector. Antigravity can also route to Claude
models, but those are left out because Claude Code is its own engine. When the
model is empty, Antigravity's default is used. A result whose status is not
`SUCCESS`, or that has an empty response, fails the review.

After `brew upgrade --cask antigravity-cli`, macOS may ask once whether the new
`agy` binary can use the keychain item. Run `agy` in Terminal and choose
**Always Allow**, because background reviews cannot show that prompt.

Open the manager window with:

```bash
open build/AI\ Reviewer.app
```

The watcher runs inside the app process. Pause and start it from the menu bar icon or from
the card at the foot of the sidebar. Closing the window leaves an active watcher running; reopen the
window from the app menu, status item, or Dock icon
when the Dock icon is enabled.

The menu bar icon shows one of five things, with the same verdict as the window:

| Icon | Meaning |
| --- | --- |
| Green tick | Watching, and nothing needs attention. |
| Blue dots | Reviewing, or a rerun is waiting for its turn. |
| Orange exclamation mark | A review did not finish or something else needs a look. Other commits are still reviewed. |
| Red cross | No review can run until something is fixed. |
| Grey pause | Not watching. |

Orange and red stay until the cause is gone or you ignore the errors, and the menu
says what it is. Blue covers orange while a review runs, but never red.

Turn on **Review commits in every worktree** under Settings to have the watcher
poll every checkout returned by `git worktree list` for the configured
repository. Worktrees are local-only checkout directories; the review ledger is
still shared by commit SHA, so the same commit is not reviewed twice if it
appears in more than one worktree. A commit the watcher has seen stays queued if
its worktree switches branch or is removed; it is let go only when no branch
contains it any more. A worktree Git cannot read is reported, and the others
carry on.

Turn on **Open when you log in** to register the app with macOS Login
Items. Watching when the app opens (`startWatcherOnLaunch`) is enabled by default so the watcher
resumes automatically when the app is opened manually or by macOS at login.
**Show in the Dock** is off by default so the app behaves like a menu-bar
utility. If no repository is configured yet, the window opens instead
of failing invisibly in the background.

AI Reviewer uses local lock files under
`~/Library/Application Support/com.ai-reviewer/` to prevent accidental duplicate
GUI app instances and duplicate watcher loops. The foreground CLI watcher and
GUI watcher share the same watcher lock.

## Commands

```bash
ai-reviewer-watcher validate --config <path>
ai-reviewer-watcher watch --config <path>
ai-reviewer-watcher materialize-head --config <path>
ai-reviewer-watcher review-head --config <path>
ai-reviewer-watcher review-once --config <path>
```

`materialize-head` writes to:

```text
~/Library/Caches/com.ai-reviewer/bundles/<sha>/
```

The bundle contains:

- `bundle.json`
- `commit.txt`
- `diff.patch`
- `changed-files.json`
- `context.txt` with the documents that the profile asks for, as they were at the commit
- `context-files.json` recording included, excerpted, missing and capped context

Profiles can declare `contextRules` with `paths`, optional `whenPathPrefixes`
and optional exact Markdown `headings` (including their `#` prefix). Matching
rules for one document merge their sections; a whole-file rule takes precedence.
Sections retain original starting line numbers. Context is limited to 192 KiB
overall and 64 KiB per file. Omissions are explicit, and agents can read the rest
of the project with their tools. Context is read
from Git blobs, never from dirty working files or symlink targets.

Agents can use `runIfPathPrefixes` for directory routing without broad vocabulary matches;
legacy substring/diff triggers continue to work. Installed instruction overrides
take precedence over profile prompts, so update both when migrating an existing
installation.

A finished review adds `review.md`, and `agent-<n>-<id>.md` and `.log` for each agent.
Bundles of older versions may hold `codex-review.md` and `codex.log`; the app reads those too.

`review-head` materializes the current HEAD, then runs the configured review
profile against that bundle.

`review-once` materializes HEAD, runs the configured review profile, copies
`review.md` back to the configured reports path, and records the SHA in
local state. Already reviewed SHAs are skipped.

`watch` runs in the foreground and does what the app does. Every
`pollIntervalSeconds` it looks at the last `sweepDepth` commits of each watched
worktree and reviews, oldest first, the ones that have no result yet. That
includes commits made while the reviewer was not running. Checking carries on
while reviews run. Merge commits and commits whose message contains
`[skip-review]` or `[no-review]` are recorded as skipped, as are commits over the
diff limit and commits that no agent looks at. Asking for a review of one commit
reviews it whatever its message says. On the very first run only the current HEAD onwards is reviewed;
`reviewCurrentHeadOnStartup` starts with the whole `sweepDepth` instead.

A commit has one result, whichever worktree it is found in. If its worktree is
removed, it is still reviewed from the main repository as long as a branch
holds it.

A review is finished only when every specialist has answered. One that stumbles
is asked once more; if it still does not answer, the review is recorded as failed
with the names of the ones that are missing, never as a pass. What the others
found is kept, so the next try asks only the missing ones.

Failed reviews are tried again after `retryFailedAfterSeconds` (one hour by
default), and each further failure doubles the wait. After five attempts or
seven days a commit is left for you to rerun. When a usage limit is reached, the
engine is signed out, or its tool is missing, the other commits wait instead of
failing one by one, with a new try at least every 15 minutes until it works.
Signing in, saving a key or moving to another provider starts them again at once.

Quitting stops the engines that are running. A review cut short by that, or by a
crash, is not a failure and starts again at the next launch.

Every engine run, whichever engine it is, is ended after `codexTimeoutSeconds`;
the default is 30 minutes. Diff output is bounded before buffering by the active
`maxDiffBytes` value: the app setting overrides the review profile default when
present. The prompt holds the changed files in full, the smallest first, up to
`maxPromptSnapshotBytes` together (150000 by default); it names the others, which
agents read with their tools.

AI scratch runs under `ai-runs`, which hold the copy of the project, are transient and removed after each
review subprocess finishes. Legacy `codex-runs` directories are trimmed too.
Startup/review cleanup also trims old scratch and bundle
directories according to `maxCodexRunCacheEntries` and `maxBundleCacheEntries`,
and abandoned active-run markers stop protecting scratch directories after the
configured review timeout plus a short grace period.
Defaults keep no scratch runs and the latest 200 bundles.

Validation accepts normal Git worktrees, including linked `git worktree`
checkouts, and creates the configured reports directory if it does not exist.
When `watchAllWorktrees` is enabled, validation reports how many local worktrees
are currently discovered for the configured repository.

## Planned Runtime Locations

- App: `~/Applications/AI Reviewer.app`
- Config: `~/Library/Application Support/com.ai-reviewer/config.json`
- Provider keys: login keychain, service `com.ai-reviewer`. Keys that an older
  version saved in the config or its backups are moved there on the next launch.
  Apple's `security` tool owns the items, so rebuilding the app never triggers a
  permission prompt. The protection is against keys being read or copied by
  accident; a program running as you can still ask the keychain for them.
- Bundles/cache: `~/Library/Caches/com.ai-reviewer/`
- State: `~/Library/Application Support/com.ai-reviewer/state.json`
- Locks: `~/Library/Application Support/com.ai-reviewer/*.lock`
- Logs: `~/Library/Logs/com.ai-reviewer/watcher.log`

Install the built app bundle with:

```bash
scripts/install.sh
```

Pass `--no-build` only when a verified `build/AI Reviewer.app` already exists.
Builds default to release mode; set `AI_REVIEWER_BUILD_CONFIGURATION=debug`
when you specifically need a debug bundle.

## Permission Policy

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

No run can use the system's shared temporary folders, where other apps keep files.
Each has a temporary folder of its own.

Provider keys are in the login keychain, not in the config. The config still
names private projects and holds your prompts, so the app writes it and its
backups with owner-only permissions (`0600`) and tightens older copies on launch.

Deny unrelated macOS permission prompts such as Media Library, Photos, Contacts,
Calendar, Camera, and Microphone.

## Signing

By default the app is ad-hoc signed. For a permission identity that is more
stable across rebuilds, set a real signing identity before building:

```bash
AI_REVIEWER_CODESIGN_IDENTITY="Developer ID Application: Example" scripts/build.sh
```

## GUI

The app opens to a review manager rather than a raw settings form. The
**Reviews** view shows recent Git commits from the watched repository and joins
them with the local state ledger so each commit is marked completed, failed,
skipped, running, or pending. Selecting a completed review loads the review
text in the app; selecting a failed or skipped review shows the recorded reason.
The selected commit can be manually rerun. Its new result replaces the previous
ledger entry when the run finishes.
Manual reruns enter an in-app queue. `maxParallelCommitReviews` controls how
many whole commit reviews may run at once; the default is `1`. `maxParallelReviews`
controls how many specialist agents may run at once inside one commit
review.

The window has two pages, **Reviews** and **Agents**, with the state of the watcher and
**Settings** at the foot of the sidebar. When something stops every review, a red strip
on both pages says what it is in one sentence, with a button that fixes it, such as
signing in again or moving to another provider.

**Reviews** lists commits by day, newest first, with what is being reviewed now at the top:
which agents are still reading and which have finished. **To check**, **In progress** and
**Not reviewed** narrow the list. Opening a review shows its findings in three parts:

- **Must fix:** scored 95 or more
- **Worth checking:** 80 to 94
- **Minor:** anything lower, one line each

A finding is a headline, what goes wrong and how to fix it. When several agents raise the
same thing it appears once, with all their names. **Done** takes a finding off the list and
out of the count; until then its review stays in the list, however old it gets. The report
keeps it, and a later review raises it again if it is still there. What is done is kept in
`done-findings.json` beside the config. **Copy findings** copies what is left as text for
whoever fixes it. A file name opens at its line in VS Code, Cursor or Zed, or in Finder when
none of them is installed.

**Agents** holds the model every agent uses and what every agent is told about the project,
then each agent with a switch. An agent has a name, what it looks for, when it runs (every
commit, or when certain folders change) and, if it needs one, a model of its own, which can
be from another provider. Agents can be added and removed; one that came with the review
profile can be brought back from **Add agent**. Only what differs from the profile is saved,
so a newer profile still reaches everything else. A review needs every provider its agents
use: while one of them is unavailable, commits wait.

The card at the foot of the sidebar opens how things stand: the project, when it was last
checked, the last review, the last problem, and every worktree with its last review.
**Pause reviews** is there too.

**Settings** has three parts:

- **Providers:** whether each is installed, signed in and up to date, with the button for
  whichever comes next. The menu beside it holds the version, signing in again and using a
  key instead.
- **Project:** the folder, whether every worktree is watched, and how many commits are
  reviewed at the same time
- **App:** opening at login, the Dock icon and the log

Every change is saved as soon as it is made, on top of whatever the config file holds at that
moment, so a setting changed in Terminal while the window is open is kept. A config file that
cannot be read is never replaced: the app says so and offers to put it aside. Everything that
is not in the window (time limits, sizes, folders, retry delay) is in the config file and
`ai-reviewer config set`.

Install, sign-in and update open in Terminal and run the tool's own command (`codex login`,
`agent update`, `claude setup-token`, `agy login`, `brew upgrade --cask antigravity-cli`, and
so on), so prompts and browser sign-in pages behave as usual. The window checks again when
you come back to the app. Looking for updates fetches the newest version number from the npm
registry (Codex, Claude Code), the Homebrew cask API (Antigravity), and cursor.com's
installer (Cursor); the request carries nothing about you or your repository. It runs at
most every half hour, while the window is open.

The window is a page in `window/` (HTML, CSS and JavaScript, no dependencies and no build
step) shown by WebKit. It has no network access and no storage, and everything it can ask
the app to do is listed in `perform` in `App.swift`. Icons are from
[Lucide](https://lucide.dev) (ISC licence).

`ai-reviewer-watcher ui-snapshot <directory>` draws every page to PNG files in light and dark
from a private copy of the settings, without starting the watcher. `scripts/check-window.py`
uses the real window on a throwaway project.

## Review Profiles

A review profile is a JSON file that defines:

- ignored paths, such as generated report folders
- default maximum reviewable diff bytes, overridden by the app-level
  `maxDiffBytes` setting when present
- global review instructions
- optional `provider` (`codex`, `cursor`, `openrouter`, `claude`, or `antigravity`) for compatibility with
  legacy profile metadata only; engine selection is configured on the Agents
  page
- specialist agents, categories, optional model overrides, and conditional
  activation rules

AI Reviewer copies the active profile into each local bundle as
`review-profile.json`. Instruction-set overrides from the config are merged on top
so you can keep profiles engine-agnostic. Specialist runs receive the profile
instructions through prompts.

Bundled profiles:

- `profiles/default-review.json`: general-purpose enterprise review with
  correctness, security, data integrity, contract, workflow, resilience,
  frontend, and test specialists (used by both engines)
