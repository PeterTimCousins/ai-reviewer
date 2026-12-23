# Architecture

How the app is put together, and why. The [README](../README.md) says what it does, and links to the pages on how to use it.

## Goals

- Keep the AI provider away from the live repository, which may be on protected or removable storage.
- Use one stable macOS permission identity for repository access, and no Full Disk Access.
- Make reviews queue based, bounded and auditable.
- Only ever run one app and one watcher.

## Process boundary

The app is the only process that reads the watched repository. A provider gets the commit's details, its diff and the smaller
changed files in its instructions. Everything else it looks up in a clean copy of the project at that commit, which the app
takes out of Git and deletes after the review.

Every provider looks things up with the same three read-only tools, which are the app's own (`ProjectTools.swift`). So they
all see the same, and what they can reach is decided in one place and not by the rules of each provider.

| Provider | How it runs |
| --- | --- |
| Codex, Claude, Antigravity | Their own command line tool, under `sandbox-exec`, with a stripped environment and a home folder made for that one run |
| Cursor | The same, but in the sandbox that Cursor's tool brings itself |
| OpenRouter | An HTTPS request from the app |

- The app's `sandbox-exec` profile keeps a run away from the repository and from the provider's own home folder.
- Codex runs without the apps, plugins and web search of the ChatGPT account: those work outside the sandbox. Its commands are
  off too, because they cannot start inside ours.
- A run's folder is removed afterwards. Folders of runs that were cut short are removed at the next start.
- A provider starts in an empty folder, so it does not take the project's agent files, rules or scripts for instructions. All
  instructions come from the review profile and the settings.

## Signing in

- Codex, Cursor and Antigravity use the sign-in of their own tool. Claude's token and any API keys are in the macOS keychain,
  never in the settings file.
- A Codex run gets a copy of the sign-in without its refresh token. That token works once, so a copy that used it would sign
  the original out. When the sign-in would end during a run, the app first has Codex renew the original.
- Everything a provider writes goes to its private folder first. The app takes out the keys that run was given, checks the
  answer, and only then publishes it. A finished answer in the cache is therefore always a usable one.

## From commit to report

1. The watcher looks at the HEAD of every watched worktree and walks its recent commits, up to `sweepDepth`.
2. Commits that are already in the ledger, merges, empty commits, and those marked `[skip-review]` or `[no-review]` are passed
   over. One that is too large is recorded as skipped.
3. The commit's diff and documents are saved in a bundle in the cache folder, with the review profile. The project as it was at
   the commit goes into the folder of the run.
4. The agents that apply run side by side, up to `maxParallelReviews` for each commit. Up to `maxParallelCommitReviews` commits
   are reviewed at once. Every run has a time limit. They are all sent the same text first and their own assignment last, so
   that a provider can reuse what it has read. For Claude the first agent goes a moment ahead of the others: they then pay a
   twentieth for that text, which is most of what a review costs. Codex only reuses text within a session, and a fork is a new
   one. So one session reads the text first, and each agent continues its own copy of that session. When this fails, the
   agents send everything themselves. Antigravity cannot do this: it puts the agent's folder and the conversation's id in
   front of the text, so no two agents start the same, forks included. Each one reuses only what it sent itself.
5. Their findings are merged in the profile's order into one report, which is copied to the reports folder.
6. The result is recorded in the ledger as reviewed, skipped or failed.

A failed review is tried again after `retryFailedAfterSeconds`. When a provider cannot be used at all, such as when it is
signed out or has reached its limit, its reviews wait until that is put right. One that is only too busy is tried again
within a minute or so, and is not reported as blocked until that has gone on for ten minutes.

Asking for a review again puts the commit in a queue. The earlier report stays until there is a new one; if the new review
fails or is skipped, both are shown.

## What is kept where

| Place | What |
| --- | --- |
| `~/Library/Application Support/com.ai-reviewer/` | Settings, a ledger for each project, which findings are done, and lock files |
| `~/Library/Caches/com.ai-reviewer/` | Bundles, logs of each agent, and the lists of models |
| `~/Library/Logs/com.ai-reviewer/` | The watcher's log |
| The reports folder in the project | The finished reports |
| macOS keychain | Claude's token and API keys |

Lock files make sure that there is one app, one watcher (in the app or in the command line) and one review of each commit.

## The window and the command line

The window is a page in `window/`, without dependencies or a build step, shown by WebKit with no network access. The app sends
it plain data (`WindowState.swift`), and it can only ask for the actions listed in `perform` in `App.swift`.

The command line is the same program. It reads the same settings and ledger, and passes requests for reviews to the running app.

## Where to look

| File | What it holds |
| --- | --- |
| `App.swift`, `AppWindow.swift` | The app itself: menu bar, window, and what the window can ask for |
| `WindowState.swift` | What the window shows, worked out from the ledger and the settings |
| `ReviewWatcher.swift` | Finding commits, the queue, retries and pauses |
| `Git.swift`, `ReviewBundle.swift` | Reading the repository and its worktrees, and copying a commit for review |
| `ReviewAgents.swift`, `ReviewPrompt.swift`, `ReviewReport.swift` | Running the agents of one review, what each is told, and the report made of what they found |
| `Engines.swift`, `CodexEngine.swift` and one more for each provider | Running a provider, and the sandbox around it |
| `ProjectTools.swift` | What an agent can look up in the project, and the server that offers it |
| `EngineProcess.swift` | Starting a provider's tool, its time limit, and stopping it with everything it started |
| `ReviewLedger.swift`, `ReviewHistory.swift` | The ledger, and the list of reviews made of it |
| `Settings.swift`, `SettingsFile.swift`, `ReviewProfile.swift`, `AgentSettings.swift` | The settings, and which agents there are and what each is told |
| `Providers.swift`, `ModelCatalog.swift`, `ModelChoices.swift` | What is installed and signed in, and which models each provider offers |
| `SecretStore.swift` | The keychain, and keeping keys out of what is saved |
| `Findings.swift` | Reading findings from reports, and which are done |
| `main.swift`, `CommandLine.swift`, `ReviewsCommand.swift`, `ReviewOverrides.swift` | Where the program starts, and the command line |
| `AgentCLI.swift`, `Activity.swift` | `reviews wait` and `reviews rerun`, and what `activity` and `status` report |
| `ReviewCache.swift`, `Support.swift` | Keeping the cache small, and small things everything else uses |

`scripts/check.sh` builds the app and runs every check. None of them needs a network, a real provider or the real settings.
