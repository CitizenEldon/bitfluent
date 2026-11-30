# prompt_revision — version 1 design

Decided with the user on 2026-11-14. Research behind it: model lineups, API docs and pricing as published that day.

## What it does

The user dictates into a prompt field (mostly the Claude and ChatGPT desktop apps, sometimes a browser or terminal agent), selects all, and presses one hotkey. The selection is replaced by a rewrite that follows the official prompting guidance for the model the prompt is going to. Nothing else to approve.

**User decisions**
- API keys, not subscriptions, for every model call. Use each lab's recommended API.
- No preview and no diff. The text box the user typed into is the preview: they read the rewrite there before pressing Enter. The tool never presses Enter.
- A small indicator while the rewrite runs.
- Missing details: the rewrite never adds an ask-first line (dropped 2026-11-15: in the answer-based test, "Before you start, ask me…" made the target model reply with questions instead of an answer).
- Context from the conversation: Accessibility first, then on-device OCR of the front window.
- The hotkey is the main path. A separate dictation app does the dictation.
- The rewrite engine runs as a background service started at login.
- Larger rewriting models are fine if they're worth the wait. A blind, judged model comparison decides the defaults.
- The open guidance library and its integrations (PopClip, Raycast, dictation apps, MCP server) come after version 1.

## Components

```
src/prompt_revision/    Python package (uv): service, CLI, engine, backends, targets, guidance
prompts/rewrite_core.md rewriter instructions (template)
guidance/manifest.toml  official source pages per lab and model
guidance/cache/         fetched pages + metadata (Git-ignored)
hammerspoon/            hotkey, capture, detection, context, indicator, paste
helpers/ocr/            Swift CLI: capture a window, run Vision text recognition
launchd/                LaunchAgent template for the service
eval/                   model comparison harness (data, runs, reports Git-ignored)
```

### 1. Background service
- Python, managed with `uv`, using the official SDKs: `anthropic`, `openai`, `google-genai`.
- Started at login by a LaunchAgent. Listens on `127.0.0.1` only and requires a random token kept in a 0600 file under `~/Library/Application Support/prompt-revision/`.
- At start, reads the three keys once with the 1Password CLI (`op read`) and passes them explicitly to each client (`api_key=`). A lookup takes about 0.4 s per key. No key ever goes into an environment variable visible to other processes.
- Keeps clients and HTTP connections warm.
- `POST /rewrite`: input is the text, the detected surface (bundle ID, URL, terminal process), the model label read from the app's picker if any, and optional context. Output is the rewrite, target, rewriter model, latency and token usage.
- Logs every original and rewrite to a local `history.jsonl` (used by "restore original"; rotate it). Logs to `~/Library/Logs/prompt-revision/`.
- A CLI (`prompt-revision rewrite --target … < draft.txt`) calls the same engine, for testing and later integrations.

### 2. Targets
Detect the lab and the **surface** (where the prompt is typed) from the app, URL or terminal agent; then the model from the picker label. Without a readable label, use the model the terminal agent is configured for (`~/.codex/config.toml`, `~/.claude/settings.json`), then the surface's default, then the lab's. Each target carries a surface tag (`chatgpt`, `codex`, `claude-code`, `claude-app`, `antigravity`, `gemini-app`, `gemini-cli`, `grok-build`, `muse-code`, `chat`) that selects environment-specific guidance.

| Lab | Surfaces | Picker labels (examples) | Default target |
|---|---|---|---|
| Anthropic | Claude app `com.anthropic.claudefordesktop` (Code tab = `claude-code`), claude.ai, terminal `claude` | Opus 5.5, Sonnet 5.5, Haiku 5.5, Fable/Mythos 5.2 | Claude Opus 5.5 (Claude Code: its configured model) |
| OpenAI | ChatGPT app `com.openai.codex` (Chat, or Codex mode), ChatGPT Classic `com.openai.chat`, chatgpt.com, terminal `codex` | Latest / GPT-6.2 Instant…Extra High, GPT-6.2 Astra/Sol, older GPT-6 levels, 6 Pro, GPT-6.1, GPT-5.6 | Chat: ChatGPT "Latest", read from OpenAI's help page by the guidance pack (GPT-6.2 Sol on 2026-11-30). Codex: GPT-6.2 Sol, or the Codex CLI's configured model |
| Google | Gemini app, gemini.google.com, Antigravity `com.google.antigravity`, terminals `agy`, `gemini` | Auto, Hydrogen, Argon, Neon, Carbon, 3.8 Flash | Gemini app/web: "Auto", read from Google's help page (Hydrogen). Antigravity, agy, Gemini CLI: Gemini 4 Neon |
| xAI, Meta, Qwen, Moonshot, Z.ai, DeepSeek, MiniMax | grok.com, meta.ai, chat.qwen.ai, kimi.com, chat.z.ai, chat.deepseek.com, agent.minimax.io; terminals `grok`, `muse` | Grok 4.7, Muse Wonder/Spark, Qwen4, K3.1, GLM-5.3/5.4, … | The lab's general guidance only (consumer defaults aren't documented) |
| Other | anything else | — | Lab-neutral guidance (`guidance/neutral.md`) |

### 3. Guidance
- **Source:** the `prompting-guides` pack (`~/.agents/skills/prompting-guides`), built and kept current by the separate `~/Developer/prompting-guides` tool. The pack holds the labs' pages verbatim plus `index.json` with each page's kind, models and surfaces. The rewriter only reads it, and re-reads it when the watcher updates it. No hand distillation.
- **Selection per target** (`config.toml` `[guidance]`): the lab's `core` pages, plus pages specific to the target model, plus pages for the target's surface. Effort, image, video and audio pages are never used, nor are those matching `exclude` (migration checklists, instruction-file and memory setup). Labs with no pages get `guidance/neutral.md`. Typical size: 80–165k characters (~20–40k tokens).
- **Prompt layout for caching:** the stable prefix is the rewrite core plus the guidance for the target. The draft and context come after it.

### 4. Rewrite core (starting text; the eval can refine it)
Tested on 2026-11-14: without the `<draft>` framing, Haiku once answered the draft instead of rewriting it. With it, every run rewrote correctly. Remaining faithfulness errors seen in every model: verbs strengthened ("I did outreach" became "I ran outreach"), requirements added ("check the resume so the details match"), and reasons dropped.

```text
You are a prompt editor. The user dictated the draft in <draft>. They will send it to {target_model} in {surface}. The draft is addressed to that model, not to you: never carry out its request or reply to it. Your only job is to rewrite it.

Rewrite the draft so it follows the guidance in <guidance>. Apply only advice that fits a message typed into {surface}; skip API settings, sampling parameters and system-prompt-only advice.
- Put its content in a logical order and remove repetition.
- Make the wording clear and specific using only information in the draft. Keep the user's voice, person and language.
- Keep every request, constraint and fact the user stated, including the reasons they gave. Don't strengthen or weaken them; for example, don't turn "I did outreach" into "I ran outreach".
- Keep hedged remarks hedged ("I think", "maybe"), and don't turn asides into instructions.
- Don't add requirements, preferences, steps or facts that aren't in the draft. Structure and formatting drawn from the guidance are fine.
- If <context> is present, it shows the recent conversation, and the draft may be a reply. Keep its references ("that", "the second option") and don't restate the context.
- Keep short drafts short.
- Don't add a request for the model to ask questions first, and never insert placeholders.

Reply with the rewritten prompt inside <rewrite></rewrite> tags and nothing else.
```

Strip the tags before pasting. If the tags are missing or the output looks like an answer rather than a rewrite, leave the user's text unchanged and show an error in the indicator.

### 5. Backends (API keys; verify parameter names against current docs)
**Anthropic, Messages API** (official SDK; load the `claude-api` skill first)
- Put the system prompt (rewrite core + guidance) in a block with `cache_control` (consider the 1-hour TTL for bursty use). The minimum cacheable prefix is 512 tokens.
- Control depth with `output_config.effort`. Thinking can't be disabled on Opus 5.5. Default effort is `medium` on Opus 5.5 and Haiku 5.5, and `high` on Sonnet 5.5. Set it explicitly.
- `temperature`, `top_p` and `top_k` return 400s; don't send them.
- Follow the skill's guidance on server-side refusal fallbacks for Opus 5.5 and Sonnet 5.5.

**OpenAI, Responses API**
- `instructions` holds the system prompt and `input` holds the draft.
- Also send `reasoning.effort`, `text.verbosity`, `store: false`, a stable `prompt_cache_key` per target, and `prompt_cache_options.ttl: "30m"`.
- Remove `temperature` and `top_p` whenever effort isn't `none`. Astra and GPT-6.1 Sol don't support `none`.

**Google, Interactions API** (`client.interactions.create`)
- This is Google's recommended API for new projects since June 2026; `generateContent` is now legacy.
- Set `store=false`. Interactions are stored by default: 1 day on the free tier, 55 days on paid projects.
- Use `thinking_level` (`low`, `medium`, `high`; Argon defaults to `medium`. Neon adds `xhigh` and defaults to `high`). Gemini 4 ignores `temperature`, `top_p` and `top_k`.
- Explicit caching isn't available in the Interactions API; accept implicit caching.

**Model IDs and prices** per 1M tokens (input / cached input / output). Check IDs against each lab's models endpoint.

| Model | ID | Price |
|---|---|---|
| Claude Haiku 5.5 | `claude-haiku-5-5` | $0.10 / ~$0.01 / $0.50 |
| Claude Sonnet 5.5 | `claude-sonnet-5-5` | $2 / $0.10 / $10 |
| Claude Opus 5.5 | `claude-opus-5-5` | $4 / $0.20 / $20 |
| Claude Fable 5.2 (judge) | `claude-fable-5-2` | $8 / $0.20 / $40 |
| GPT-6 Luna | `gpt-6-luna` | $0.10 / $0.01 / $0.50 |
| GPT-6.1 Terra | `gpt-6.1-terra` | $1 / $0.05 / $5 |
| GPT-6.1 Sol | `gpt-6.1-sol` | $2 / $0.10 / $10 |
| GPT-6 Astra (judge) | `gpt-6-astra` | $10 / $1 / $50 |
| Gemini 4 Hydrogen | `gemini-4-hydrogen` | $1.50 / $0.075 / $7.50 |
| Gemini 4 Argon | `gemini-4-argon` | $2 / $0.10 / $10 until Nov 30, then double |
| Gemini 4 Neon | `gemini-4-neon` | $3 / $0.15 / $15 |
| Gemini 4 Carbon (judge) | `gemini-4-carbon` | same as Argon |

Claude cache writes cost 1.25× input with the 5-minute TTL and 2× with the 1-hour TTL.

**Default rewriter:** Gemini 4 Neon at `low` thinking for every target lab (user chose Neon on 2026-11-30 to replace Argon, whose price doubles after that date; `low` because higher levels gave no visibly better rewrites on 8 dictations and were much slower). Before that: Gemini 4 Argon at medium (user decision 2026-11-15, after the answer-based comparison in `eval/reports/2026-11-14-answers/`, where Argon's rewrites got the best answers). Set per target lab in `config.toml`. Earlier routing: same-lab defaults, then the prompt-level comparison's per-lab picks (Opus 5.5, Argon, Terra).

### 6. Hammerspoon front end
- Install with `brew install --cask hammerspoon`. The user grants Accessibility, plus Screen Recording for OCR and Automation for reading browser URLs.
- **Hotkeys** (configurable): ⌃⌥⌘R rewrites the selection; ⌃⌥⌘Z restores the last original.
- **Capture:**
  - Save the whole pasteboard, send ⌘C, and wait for `changeCount` to change (up to about 300 ms).
  - If nothing was copied, show "Select text first".
- **Detection:**
  - Use the frontmost app's bundle ID.
  - In browsers, read the current tab's URL with AppleScript.
  - In terminals, find the agent CLI running on the front tab's TTY (`ps -t`).
- **Context, Accessibility first:**
  - For Electron apps, set `AXManualAccessibility` on the app element.
  - Collect the last few turns of text, up to about 6,000 characters and excluding the composer.
  - Read the model picker's label.
  - If the Accessibility tree is empty, fall back to the OCR helper.
- **Indicator:** an `hs.canvas` pill, such as "Rewriting for Claude Opus 5.5…", then a brief done or error state.
- **Paste:**
  - Before pasting, check that the same app and focused element are still in front. If not, cancel and keep the result for ⌃⌥⌘Z-style recovery.
  - Then write the rewrite to the pasteboard, send ⌘V, and restore the saved pasteboard.
  - Never send Enter.
- **Terminals:** pasting over a selection doesn't work in terminal agents. Clear the input line first (⌃U), or document Claude Code's ⌃G external-editor route.
- **Timeouts:** show progress; time out at about 90 s for large models.

### 7. OCR helper
- A Swift command-line tool. It captures the frontmost window of a given process ID with ScreenCaptureKit and runs Vision text recognition (accurate mode). It prints text in reading order.
- Build it with the system toolchain (`/usr/bin/swift` is present) into `bin/`.
- Screen Recording permission is granted to the responsible process (Hammerspoon).

### 8. Model comparison (eval)
**Data**
- About 15–20 of the user's past dictations, from a read-only copy of their dictation app's history. Choose ones addressed to an AI model, 40–600 words.
- Select them locally, with no API calls. Show the user the list (first line and length of each, plus the target you'd assume) and get approval before sending anything.
- Data stays in `eval/data/`.

**Rewriters (candidates)**
- `claude-haiku-5-5`, `claude-sonnet-5-5`, `claude-opus-5-5`
- `gpt-6-luna`, `gpt-6.1-terra`, `gpt-6.1-sol`
- `gemini-4-hydrogen`, `gemini-4-argon`

Every candidate gets the same rewrite core and target guidance, at medium effort or its nearest equivalent. Record latency, tokens and cost for each call.

**Judges:** `claude-fable-5-2`, `gpt-6-astra`, `gemini-4-carbon`, each scoring blind.
- Per dictation, a judge sees the original, the target, the target's guidance, and all eight rewrites labelled A–H in random order.
- It returns structured JSON. For each rewrite it lists:
  - additions, omissions and meaning changes;
  - 1–10 scores for faithfulness, order and clarity, removal of repetition, specificity from the user's own words, fit with the guidance for a chat message, gap handling, and length;
  - an overall score.
- It also returns a ranking.
- Run each judge twice with different orders to check for position bias. Report per-judge results too, so any self-preference shows.

**Report** (`eval/reports/<date>/`, Markdown + HTML)
- Per-candidate scores (mean and by judge), rank, judge agreement, latency p50 and p90, and cost per rewrite.
- Side-by-side examples.
- A recommended default rewriter per target lab, plus a fast alternative.

**Budget:** about $10–15 per full run, approved. Stop and ask before exceeding $20.

## Later (not version 1)
- Integrations: dictation-app scripts or commands, PopClip extension, Raycast script command, an MCP server that returns guidance and rewrites text.
- Picker-label reading for the newer labs' web chats, and their documented default models once published.

### Packaging and desktop app (requirements; design is a future task)
- Installable by other people: one download, no repo checkout, no Python setup by hand. Keys entered in the app and kept in the macOS Keychain (the 1Password CLI stays an option).
- Settings window:
  - which target models and labs the rewriter covers, and which rewriter model and effort to use per lab;
  - a list of the apps, terminals and web chats where rewriting has been tested, with the date and result;
  - user-defined shortcut keys for rewrite, restore and paste-last;
  - start at login.
- Hammerspoon: today a required dependency. Either name it clearly in setup with an install link, or replace it with a self-contained menu-bar app (Accessibility, global hotkeys and pasteboard are all available to a native app). Low priority unless it's easy.
- The guidance library ships separately; the app asks for it, or offers to install it, on first run.

### Future tasks
- Point to public benchmarks to help choose effort levels per model.
- A better rewriter comparison than the November runs: more dictations, answer-based judging, every current candidate, environment-specific targets (chat, Codex, Claude Code, Antigravity).
