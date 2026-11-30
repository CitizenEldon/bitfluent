# prompt_revision

Select a dictated prompt in the Claude or ChatGPT app (or a browser chat, or a terminal agent), press **⌃⌥⌘R**, and it's replaced in place by a rewrite that follows the official prompting guidance for the model it's going to. Nothing is sent: you read the rewrite in the text box, then press Enter yourself.

| Hotkey | Action |
|---|---|
| ⌃⌥⌘R | Rewrite the selection for the detected model |
| ⌃⌥⌘Z | Put the last original back (selects the text box's contents, then pastes) |
| ⌃⌥⌘V | Paste the last rewrite (when focus changed before it arrived) |

A pill above the text box shows the target ("Rewriting for Claude Opus 5.5… 3s"), then done or the error. On any error your text stays unchanged.

**How it works:** Hammerspoon reads the selection, the app (and browser URL or terminal agent), the model picker's label and the recent conversation (Accessibility; OCR if the app exposes nothing), and calls a local service. The service (`127.0.0.1`, bearer token) sends the draft with the lab's unabridged guidance pages (from the separate prompting-guides pack, `~/.agents/skills/prompting-guides`) to the configured rewriter, using API keys it reads from 1Password at start. Design: `SPEC.md`.

## Requirements

- macOS with [Hammerspoon](https://www.hammerspoon.org) (`brew install --cask hammerspoon`) and [uv](https://docs.astral.sh/uv/).
- API keys for the labs you want as rewriters, stored in 1Password and read with the [1Password CLI](https://developer.1password.com/docs/cli/) (`op`). Set the `op://` references in `config.toml`. Keys stay in the service's memory, never in files or the environment.
- The guidance pack from [prompting-guides](https://github.com/CitizenEldon/prompting-guides), installed at `~/.agents/skills/prompting-guides`.

## Setup

1. Install prompting-guides and run its `install`.
2. `uv sync && .venv/bin/prompt-revision install-agent` starts the service as a LaunchAgent.
3. Copy `hammerspoon/init.lua` to `~/.hammerspoon/init.lua` and point its `package.path` at this folder. Grant Hammerspoon Accessibility and Screen Recording, then quit and reopen it. Allow Automation the first time you rewrite in a browser.
4. Optional OCR fallback: `helpers/ocr/build.sh`.

Try it without the hotkey: `.venv/bin/prompt-revision rewrite --target anthropic draft.txt`.

## Settings

`config.toml` holds the rewriter per lab (default: Gemini 4 Neon at `low`), the guidance selection, the port and the cache TTL. Override any of it in `~/Library/Application Support/prompt-revision/config.toml`. History of originals and rewrites is kept locally in `~/Library/Application Support/prompt-revision/history.jsonl`.

## Status

Personal project, version 1. The hotkey is verified in the ChatGPT and Claude desktop apps, and rewrites through the service are verified for the Claude app, ChatGPT, Gemini web, Antigravity, Claude Code and grok.com. Browsers and the other terminals are untested. `SPEC.md` has the design, the evaluation method and the plans for a desktop app. The `eval/` scripts compare rewriter models on your own dictations; their data and reports stay local and are Git-ignored.

MIT licence.
