# The window and the menu bar

What is on each page, what the menu bar icon means, and how the app starts.

## The pages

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

`ai-reviewer ui-snapshot <directory>` draws every page to PNG files in light and dark
from a private copy of the settings, without starting the watcher. `scripts/check-window.py`
uses the real window on a throwaway project, and `python3 scripts/screenshots.py` takes the pictures in the README
with a made-up one.

## Opening, watching and the menu bar

Open the manager window with:

```bash
open ~/Applications/AI\ Reviewer.app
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
