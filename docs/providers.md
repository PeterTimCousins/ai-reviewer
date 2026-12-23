# Providers and models

Which model each agent uses, and how each provider is signed in to and run.

## Choosing models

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

## Codex

The example settings in `config/local.example.json` use GPT-6.1 Sol at medium effort for substantive review.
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

## Cursor

Set `aiProvider` to `cursor` (or choose one of its models on the Agents page)
to run reviews through the Cursor Agent CLI instead of Codex. The app still
materializes bundles and keeps the AI away from the live repository; only the
executor and bundled instruction profile change.

## OpenRouter

Set `aiProvider` to `openrouter` (or choose one of its models on the Agents
page) to run the same specialist review passes through OpenRouter's chat
completions API. The default OpenRouter model is `deepseek/deepseek-v4-pro`.
Save an API key under **Settings**, **Providers** or launch the app with
`OPENROUTER_API_KEY` set.

## Claude Code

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

## Antigravity

Set `aiProvider` to `antigravity` (or choose one of its models on the
Agents page) to run the specialist passes through Google's Antigravity
CLI (`agy`). It uses your Google sign-in, so reviews count against your Google AI
plan; no Gemini API key is read or needed. Install the CLI with
`brew install --cask antigravity-cli` and sign in by running `agy` once.
Antigravity keeps that sign-in in the macOS login keychain, which review runs
reach through their scratch home (see [Permissions and privacy](permissions.md)).

The picker lists the Gemini models your plan offers by exact ID, read from
`agy models`. Most IDs include a thinking level, for example `gemini-4-neon-high`,
so there is no separate effort selector. Antigravity can also route to Claude
models, but those are left out because Claude Code is its own engine. When the
model is empty, Antigravity's default is used. A result whose status is not
`SUCCESS`, or that has an empty response, fails the review.

After `brew upgrade --cask antigravity-cli`, macOS may ask once whether the new
`agy` binary can use the keychain item. Run `agy` in Terminal and choose
**Always Allow**, because background reviews cannot show that prompt.
