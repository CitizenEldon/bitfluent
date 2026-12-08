# Bitfluent

A Mac menu-bar app that rewrites a prompt in place for the AI model it's going to. Type or dictate into the ChatGPT app, the Claude app or Antigravity, press **⌃⌥⌘R**, and your text is replaced by a rewrite that follows that lab's official prompting guide. It keeps your meaning and facts, drops filler, and never presses Send: you read the rewrite in the box, then send it yourself.

| Shortcut | Action |
|---|---|
| ⌃⌥⌘R | Rewrite the text in the box (or the selection) |
| ⌃⌥⌘Z | Put the original back |
| ⌃⌥⌘V | Paste the last rewrite |

Shortcuts can be changed in Settings › Shortcuts.

A small capsule on the text box shows "Rewriting prompt", then "Prompt rewritten · Undo". When Bitfluent can't read which model the app is set to, it asks first: Return takes its best guess, number keys pick another, Esc cancels. History, Stats and Settings live in one window, opened from the menu bar. In Settings › Rewriter you choose the default rewriter, and rules for particular models, such as "Claude Fable 5.2 in Claude Code → Gemini 4 Neon, high".

## Install

1. Download `Bitfluent-<version>.zip` from [Releases](https://github.com/CitizenEldon/bitfluent/releases), check it against the `.sha256` file if you like (`shasum -a 256 -c Bitfluent-<version>.zip.sha256`), unzip it and move **Bitfluent** to Applications.
2. Open it. Bitfluent isn't notarized by Apple, so macOS blocks the first launch: open **System Settings › Privacy & Security**, scroll to the message about Bitfluent and click **Open Anyway**, then confirm.
3. The first-run window walks you through the rest:
   - **Accessibility** (required): reads the text box, the model picker and recent messages, and replaces your text.
   - **Screen Recording** (optional): reads the window with on-device text recognition when an app exposes no text.
   - **An API key** for at least one rewriter: Google (default rewriter, Gemini 4 Hydrogen), OpenAI or Anthropic, or any OpenAI-compatible endpoint. Keys are kept in your Keychain and used only for rewriting.
   - **The guidance library**: more than 500 official prompting pages from 12 labs, downloaded to your Mac in a minute or two and kept up to date.
4. Try the practice rewrite on the last page.

Requires macOS 27 on Apple silicon.

**Keychain prompt.** The first time, macOS asks whether "bitfluent-keys" (Bitfluent's key helper) may use the saved keys. Choose **Always Allow**; the helper stays the same between versions, so updates don't ask again. Bitfluent is signed without an Apple Developer ID; one would also remove the Gatekeeper step above.

## What it sends where

Your prompt, a few recent messages from the same window (for context) and the lab's guidance pages go to the rewriter you chose, through that provider's API with your key. Nothing goes anywhere else. History stays on your Mac (`~/Library/Application Support/Bitfluent/`).

## Tested

| Where | Result |
|---|---|
| ChatGPT app, Chat | Rewrite, undo, paste last, and Send sends the rewritten text |
| ChatGPT app, Work | Rewrite in place |
| Antigravity | Rewrite (pasted over your text), Esc stops it |
| Claude app | Rewrite, undo, Esc or the bubble's X stops it |
| Grok Build, Grok Bot | Rewrite and undo |
| Terminal agents in Ghostty: Claude Code, Codex, Antigravity CLI, Grok, Muse, OpenCode, Hermes | Rewrite with nothing selected, undo, paste last, Esc stops it; the model is read from the agent's screen |
| Browsers, Qwen Code, other terminals | Not tested |

## Build from source

Needs Xcode 27 and [uv](https://docs.astral.sh/uv/). The engine build uses a checkout of [prompting-guides](https://github.com/CitizenEldon/prompting-guides) next to this one, or clones it when there is none.

```bash
app/engine.sh                                   # the Python engine the app embeds
ENGINE_DIR=$PWD/app/build/engine app/build.sh   # app/build/Bitfluent.app (ad hoc; SIGN_IDENTITY to sign)
```

The engine is also a command-line tool: `uv sync`, then `.venv/bin/bitfluent rewrite --target anthropic:"Opus 5.5" draft.txt` through a local service (`bitfluent install-agent`, which reads keys with the 1Password CLI from the `op://` references under `[keys]` in `config.toml`). `SPEC.md` has the design and the app's engine API; `eval/` compares rewriter models on your own prompts (its data stays local).

MIT licence. The prompting guides belong to their labs: this repository holds only code, and each install downloads the pages for its own use.
