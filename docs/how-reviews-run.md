# How reviews run

What happens between a commit and its report, and the profiles that say what reviewers look for. How the code is organised is in [Architecture](architecture.md).

## The commands

These work on any settings file. The everyday commands, and how to run `ai-reviewer`, are in
[Command line](command-line.md).

```bash
ai-reviewer validate --config <path>
ai-reviewer watch --config <path>
ai-reviewer materialize-head --config <path>
ai-reviewer review-head --config <path>
ai-reviewer review-once --config <path>
```

`materialize-head` writes to:

```text
~/Library/Caches/com.ai-reviewer/bundles/<sha>/
```

`review-head` materializes the current HEAD, then runs the configured review
profile against that bundle.

`review-once` materializes HEAD, runs the configured review profile, copies
`review.md` back to the configured reports path, and records the SHA in
local state. Already reviewed SHAs are skipped.

Validation accepts normal Git worktrees, including linked `git worktree`
checkouts, and creates the configured reports directory if it does not exist.
When `watchAllWorktrees` is enabled, validation reports how many local worktrees
are currently discovered for the configured repository.

## What is in a bundle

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

## What is reviewed, and when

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
A provider that is too busy is tried again after a minute, and then each time after as long as it has been busy,
up to those 15 minutes.
Signing in, saving a key or moving to another provider starts them again at once.

Quitting stops the engines that are running. A review cut short by that, or by a
crash, is not a failure and starts again at the next launch.

## Limits and clean-up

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

## Review profiles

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
  frontend, and test specialists (used by every provider)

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
