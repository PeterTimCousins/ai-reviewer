# Command line

How to use AI Reviewer from a terminal or a script. The most useful command for a coding agent is [`reviews wait`](#after-a-commit-wait-for-the-review).

## The basics

The app and the command line are one program, `ai-reviewer-watcher`, inside the app. `scripts/install.sh` also puts a short command, `ai-reviewer`, in
`~/.local/bin` when that folder exists; it runs the installed binary, and the
full path always works too:

```bash
"$HOME/Applications/AI Reviewer.app/Contents/MacOS/ai-reviewer-watcher" --help
```

Two things keep commands short:

- `--config <path>` is optional. Without it the app's own config is used
  (`~/Library/Application Support/com.ai-reviewer/config.json`), which is the
  one the app and its watcher run on. Pass `--config` only for another config.
- A commit can be a sha, a short sha, or anything Git resolves from the current
  directory (`HEAD`, `HEAD~1`, a branch). Left out, it means `HEAD`.

Run `ai-reviewer --help` for the complete command list; `--help` after any command shows it too. Common operations:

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

## After a commit: wait for the review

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
next: Read the findings and deal with them, highest score first. Each review names its full report. 1 scored below 80: minor notes that do not affect the verdict, but check them for a pattern.

0a1b2c3d4 completed WARN, 2 findings in feature-checkout: feat(checkout): take payment before confirming the order
  report: /path/to/repo/tmp_docs/reviews/feature-checkout-0a1b2c3d4-20260101-120000.md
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

A provider that is only too busy for a moment is not a result. `reviews wait` stays, says on standard error why the review is
held up and when it is tried again, and ends with the review itself. Only when that lasts longer than ten minutes does it
end as `blocked`. There is no need to rerun anything by hand.

A review that failed says so in three parts: `failure` (what kind, why, and what to do), when the watcher tries it again by
itself, and `to try now`, the command that does it at once. With `--json` those are `failure.reason`, `failure.advice`,
`failure.retryAt` and `failure.rerun`, in `reviews show`, `reviews list` and `reviews wait` alike.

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
  "advice": "Read the findings and deal with them, highest score first. Each review names its full report. ...",
  "waitedSeconds": 184,
  "reviews": [{
    "sha": "...", "shortSha": "...", "subject": "...", "status": "completed",
    "verdict": "WARN", "findings": ["[80|correctness] src/...:102 - ..."],
    "reportPath": "...", "failure": null, "progress": null,
    "worktree": { "id": "feature-checkout", "path": "...", "branch": "..." }
  }],
  "reviewer": { "health": "ok", "summary": "...", "watcherRunning": true, "willReviewNewCommits": true, "heldUpBy": null }
}
```

Each entry in `reviews` is what `reviews show --json` prints for that commit,
plus `progress` (`agentsStarted`, `agentsFinished`, `startedAt`) while it is
running. `status` is one of `pending`, `queued`, `running`, `completed`,
`failed` or `skipped`.

## Choose settings for a single review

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

## Is the reviewer healthy?

`activity` is the command for an agent (or a script) that needs to know whether
to trust the reviewer and carry on. It reports what the window
shows: what is being reviewed, whether the watcher is running and over how many
worktrees, and the errors from the last 7 days with a verdict on each.

```json
{
  "health": "ok",
  "summary": "Nothing needs attention. 3 errors in the last 7 days cleared on their own.",
  "willReviewNewCommits": true,
  "heldUpBy": null,
  "watcher": { "running": true, "worktrees": 4, "repository": "my-repo", "since": "..." },
  "reviewing": [{ "sha": "...", "subject": "...", "worktree": "...", "agentsStarted": 7, "agentsFinished": 4 }],
  "errors": [{
    "kind": "worktree-removed", "severity": "transient", "needsAction": false, "resolved": false,
    "title": "...", "message": "...", "advice": "Nothing to do. ...",
    "count": 3, "firstSeen": "...", "lastSeen": "...", "retryAt": null, "sha": null, "worktree": null
  }],
  "errorCounts": { "blocking": 0, "needsAction": 0, "waiting": 0, "transient": 3, "resolved": 0 },
  "consecutiveFailedReviews": 0,
  "lastSuccessfulReviewAt": "..."
}
```

`health` is the one field to branch on:

| `health` | Meaning | `--check` exit |
| --- | --- | --- |
| `ok` | Nothing to do. Any errors listed are `transient` or `resolved`. | 0 |
| `attention` | One or more reviews did not finish and can be rerun, or the provider is too busy for a moment and reviews carry on by themselves. Other commits are still reviewed. | 10 |
| `blocked` | No review can finish until something is fixed, or the last three reviews all failed. Do not wait for a review; report it. | 20 |

Each error carries a `severity` and an `advice` sentence saying what to do:

- `transient`: cleared on its own, such as a worktree deleted while it was
  being checked. Never a reason to stop.
- `waiting`: the provider is too busy for a moment. Reviews are held up and carry on by themselves at `retryAt`. Nothing to do.
- `attention`: one commit's review did not finish (the engine exited or timed
  out). `advice` gives the `reviews rerun <sha> --wait` command.
- `blocking`: the engine is signed out or missing, its plan limit is reached,
  the Xcode license is not accepted, or a setting is invalid. A blocking error
  that is followed by a successful review is marked `resolved` and stops
  counting. Being too busy for more than ten minutes counts as blocking too.

When something is in the way of every review, `heldUpBy` says what. It is `null` otherwise.

```json
{
  "kind": "overloaded",
  "reason": "Claude is too busy at the moment.",
  "passing": true,
  "advice": "Nothing to fix, and no need to rerun it. The watcher tries it again at 02:43. ...",
  "since": "...", "retryAt": "...",
  "rerun": "reviews rerun 0a1b2c3d4e5f --wait"
}
```

`passing` is true when it is expected to clear by itself within minutes. `kind` is that of the error, or `watcher-stopped`,
`repeated-failures` or `unreadable` (the project or the record of reviews). In words, `activity` prints the same as `held up by`,
`next try` and `to try now`.

`willReviewNewCommits` is false when the watcher is stopped or health is
`blocked`. `status` shows the same `health` line, and a failed review in
`reviews show --json` or `reviews list --json` carries a `failure` object with
the same `kind`, `severity`, `advice` and `retryAt`, with the `reason` and the `rerun` command.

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
