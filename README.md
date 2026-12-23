<div align="center">

<img src="Assets/AppIcon.png" alt="" width="112">

# AI Reviewer

**A team of AI reviewers for every commit, running quietly on your Mac.**

Commit as usual. AI Reviewer reads each change in the background<br>
and tells you what could go wrong, where, and how to fix it.

![macOS 14 or newer](https://img.shields.io/badge/macOS-14%2B-111111?logo=apple&logoColor=white)
![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)
[![Licence: PolyForm Shield](https://img.shields.io/badge/licence-PolyForm%20Shield-6E56CF)](LICENSE.md)

[Quick start](#quick-start) · [How it works](#how-it-works) · [Coding agents](#made-for-coding-agents) · [Privacy](#what-the-ai-can-see) · [Documentation](#documentation)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/review-dark.png">
  <img src="docs/images/review-light.png" alt="A review in AI Reviewer: one problem that must be fixed and one worth checking, each with what goes wrong and how to fix it" width="900">
</picture>

</div>

## Why use it

- **Nothing to remember.** It watches your Git project and reviews new commits by itself, in every worktree if you like.
- **Specialists, not one general opinion.** Separate agents look for bugs, security holes, data loss, broken contracts,
  race conditions, missing tests and more.
- **Worst first.** Every finding has a score for how bad the result would be, so what matters is at the top and
  small notes stay out of the way.
- **Works with what you have.** Use your Claude, Codex, Cursor or Antigravity sign-in, or an OpenRouter key. Each agent can
  have its own model.
- **Kept at arm's length.** The AI works on a clean copy of the commit, not in your working folder.

## How it works

```mermaid
flowchart LR
    A["You commit"] --> B["AI Reviewer takes<br>a clean copy"]
    B --> C["Specialist agents<br>read the change"]
    C --> D["One report,<br>worst first"]
    D --> E["You, or your<br>coding agent, fix it"]
```

1. The app notices a new commit in the project you chose.
2. It copies the project out of Git as it was at that commit. Unfinished work, ignored files and secrets that are not
   committed are not in it.
3. Each agent reads the change for its own subject, and looks up whatever else it needs in that copy.
4. The findings are put together in one report, and the copy is deleted. Reports are saved in your project under
   `tmp_docs/reviews`, so you may want to add that folder to `.gitignore`.

<table>
  <tr>
    <td width="50%" valign="top">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/images/reviews-dark.png">
        <img src="docs/images/reviews-light.png" alt="The list of reviewed commits, by day, each with its result">
      </picture>
      <br><b>Every commit at a glance.</b> See what needs fixing, what is worth a look, and what came back clean.
    </td>
    <td width="50%" valign="top">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/images/agents-dark.png">
        <img src="docs/images/agents-light.png" alt="The list of agents, each with what it looks for, when it runs, its model and a switch">
      </picture>
      <br><b>Your own team of reviewers.</b> Switch agents on or off, rewrite what they look for, or add your own.
    </td>
  </tr>
</table>

## Quick start

You need **macOS 14** or newer, **Xcode 16** or its command line tools, and an account with one of the
[providers](docs/providers.md). To install Codex or Antigravity from the app you also need [Homebrew](https://brew.sh). There is no ready-made download yet, so you build the app yourself with one command.

```bash
git clone https://github.com/PeterTimCousins/ai-reviewer.git
cd ai-reviewer
mkdir -p ~/.local/bin   # where the short `ai-reviewer` command goes
scripts/install.sh
open ~/Applications/AI\ Reviewer.app
```

Then, in the app:

1. **Settings, Providers:** install or sign in to the one you want to use.
2. **Agents, Change model:** choose the model that your agents run on. This also chooses the provider.
3. **Reviews, Choose a folder:** pick the Git project to watch.

The review of your latest commit starts right away, and every new commit follows by itself. More options are in
[Installing](docs/install.md).

## Made for coding agents

If an AI agent writes your code, let it wait for the review and fix what was found. One command does it:

```console
$ ai-reviewer reviews wait
finished: 1 review finished: WARN, 2 findings.
next: Read the findings and deal with them, highest score first. Each review names its full report. 1 scored below 80: minor notes that do not affect the verdict, but check them for a pattern.

0a1b2c3d4 completed WARN, 2 findings in feature-checkout: feat(checkout): take payment before confirming the order
  report: /path/to/repo/tmp_docs/reviews/feature-checkout-0a1b2c3d4-20260101-120000.md
  [80|correctness] src/checkout/confirm.ts:102 - ...
  [40|quality] src/checkout/totals.ts:41 - ...
```

To make it a habit, add a line like this to your project's `AGENTS.md` or `CLAUDE.md`:

```text
After every commit, run `ai-reviewer reviews wait` and deal with the findings before you carry on.
```

The app puts the short command `ai-reviewer` in `~/.local/bin`, which a new Mac does not search. If your terminal
answers `command not found`, run this once and open a new terminal:

```bash
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc
```

Exit codes and `--json` output are described in [Command line](docs/command-line.md).

## What the AI can see

The provider you choose receives the commit, its diff, the files it changed, and anything else its agents open in
the copy of the project. So use one you trust with your code.

- The app gives the agents three tools, to **list, search and read** files in that copy. None of them can change anything.
- Codex, Claude and Antigravity run inside a **macOS sandbox** that keeps them away from your repository. OpenRouter only
  gets what the app sends it.
- **Cursor is the exception.** It keeps its own tools and relies on its own sandbox. When you sign in with your account
  instead of a key, it also runs in your real home folder.
- Tokens and API keys that you save in the app are kept in the **macOS keychain**, not in a settings file.

The details are in [Permissions and privacy](docs/permissions.md).

## Documentation

| Page | What is in it |
| --- | --- |
| [Installing](docs/install.md) | Requirements, setup from a config file, and where things are kept |
| [The window and the menu bar](docs/window.md) | Every page of the app, and what the icon's colours mean |
| [Findings and scores](docs/findings.md) | What the scores and verdicts mean |
| [Providers and models](docs/providers.md) | Signing in, and choosing models |
| [Command line](docs/command-line.md) | Waiting for reviews, running them again, and checking that all is well |
| [How reviews run](docs/how-reviews-run.md) | What is reviewed or skipped, retries, limits, and review profiles |
| [Permissions and privacy](docs/permissions.md) | What the app and each provider can reach |
| [Architecture](docs/architecture.md) and [building](docs/build.md) | For working on the app itself |

## Status

AI Reviewer is early-stage software, so things still change.
[Open an issue](https://github.com/PeterTimCousins/ai-reviewer/issues) if something goes wrong or is missing.

## Licence

AI Reviewer is **free to use**, at home or at work, and its source is open to read. It is source available under the
[PolyForm Shield License 1.0.0](LICENSE.md).

- **You can** use it, and change it to suit you.
- **You cannot** use it to provide a product that competes with AI Reviewer. That includes selling it, putting it behind
  a paywall, and releasing it under another name, even for free.
- **If you share a copy**, pass on the licence and its copyright notice.

This is a summary; the licence itself is what counts. The [Lucide](https://lucide.dev) icons in the window keep
[their own licence](window/icons-LICENSE.txt), and the provider marks belong to their owners.
