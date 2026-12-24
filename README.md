# Bitfluent

A Mac menu-bar app that rewrites a prompt in place for the AI model it's going to. Type or dictate into an app such as ChatGPT, Claude or Antigravity, press **⌃⌥⌘R**, and Bitfluent replaces your text with a rewrite that follows the official prompting guidance of the lab that makes that target model. The rewrite keeps your meaning and facts and drops filler. Bitfluent never presses Send: you read the rewrite in the box and send it yourself.

| Shortcut | Action |
|---|---|
| ⌃⌥⌘R | Rewrite the selection, or the whole text box when nothing is selected |
| ⌃⌥⌘Z | Put the original back |
| ⌃⌥⌘V | Paste the last rewrite |

These are the default shortcuts; you can change them in Settings › Shortcuts.

While it works, a small capsule on the text box shows "Rewriting prompt", then "Prompt rewritten · Undo". When Bitfluent can't read which model the app is set to, it asks before rewriting: Return accepts its best guess, a number key picks another model from the list it shows, and Esc cancels. While a rewrite is running, Esc or the capsule's X stops it and leaves your text as it was. The menu-bar icon opens one window with History, Stats and Settings. The rewriter is the model that writes the rewrite. In Settings › Rewriter you choose the default rewriter and, optionally, rules that assign a different rewriter to particular target models, such as "Claude Fable 5.2 in Claude Code → Gemini 4 Neon at high effort".

## Install

1. Download `Bitfluent-<version>.zip` from [Releases](https://github.com/CitizenEldon/bitfluent/releases), optionally check it against the `.sha256` file (`shasum -a 256 -c Bitfluent-<version>.zip.sha256`), unzip it and move **Bitfluent** to Applications.
2. Open it. Bitfluent isn't notarized by Apple, so macOS blocks the first launch: open **System Settings › Privacy & Security**, scroll to the message about Bitfluent and click **Open Anyway**, then confirm.
3. The first-run window walks you through the rest:
   - **Accessibility** (required): reads the text box, the model picker and recent messages, and replaces your text.
   - **Screen Recording** (optional): reads the window with on-device text recognition when an app exposes no text.
   - **An API key** for at least one rewriter provider: Google (whose Gemini 4 Hydrogen is the default rewriter), OpenAI, Anthropic, or any OpenAI-compatible endpoint. Bitfluent stores keys in your Keychain and uses them only for rewriting.
   - **The guidance library**: more than 500 official prompting pages from 12 labs, which Bitfluent downloads to your Mac in a minute or two and keeps up to date.
4. On the window's last page, try the practice rewrite.

Requires macOS 27 on Apple silicon.

**Keychain prompt.** The first time, macOS asks whether "bitfluent-keys" (Bitfluent's key helper) may use the saved keys. Choose **Always Allow**. The helper doesn't change between versions, so updates don't ask again. Bitfluent is signed without an Apple Developer ID; with one it could be notarized, which would remove the blocked first launch in step 2.

## What it sends where

Each rewrite sends your prompt, a few recent messages from the same window (for context) and the relevant passages of the lab's guidance pages to the rewriter you chose, through that provider's API with your key. Bitfluent also downloads the guidance library from the labs' sites and, once a day, a [list of model names and prices](https://github.com/CitizenEldon/prompting-guides/blob/model-list/models.json) from GitHub. It sends nothing anywhere else. History stays on your Mac, in `~/Library/Application Support/Bitfluent/`.

## Tested

| Where | Result |
|---|---|
| ChatGPT app, Chat | Rewrite, undo, paste last; pressing Send sends the rewritten text |
| ChatGPT app, Work | Rewrite in place |
| Antigravity | Rewrite (pasted over your text), Esc stops a running rewrite |
| Claude app | Rewrite, undo, Esc or the capsule's X stops a running rewrite |
| Grok Build, Grok Bot | Rewrite and undo |
| Terminal agents in Ghostty: Claude Code, Codex, Antigravity CLI, Grok, Muse, OpenCode, Hermes | Rewrite with nothing selected, undo, paste last, Esc stops a running rewrite; the model is read from the agent's screen |
| Browsers, Qwen Code, other terminals | Not tested |

## Build from source

Needs Xcode 27 and [uv](https://docs.astral.sh/uv/). The engine build uses a checkout of [prompting-guides](https://github.com/CitizenEldon/prompting-guides) in the same parent folder as this repository, or clones one when there is none.

```bash
app/engine.sh                                   # the Python engine the app embeds
ENGINE_DIR=$PWD/app/build/engine app/build.sh   # app/build/Bitfluent.app (ad hoc; SIGN_IDENTITY to sign)
```

The engine is also a command-line tool. Run `uv sync` and `.venv/bin/bitfluent install-agent`, which starts a separate local service (a LaunchAgent). That service reads its keys with the 1Password CLI from the `op://` references under `[keys]` in `config.toml`; the app never uses 1Password and keeps its keys in the Keychain. Then `.venv/bin/bitfluent rewrite --target anthropic:"Opus 5.5" draft.txt` rewrites `draft.txt` through that service. `SPEC.md` describes the design and the app's engine API. `eval/` compares rewriter models on your own prompts and keeps its data on your Mac.

MIT licence. The prompting guides belong to their labs. This repository holds none of their pages; each install downloads the pages for its own use.
