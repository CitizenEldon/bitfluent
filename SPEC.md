# Bitfluent — design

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
src/bitfluent/    Python package (uv): service, CLI, engine, backends, targets, guidance
prompts/rewrite_core.md rewriter instructions (template)
app/                    the Mac app (Swift) and the scripts that build it with the embedded engine
launchd/                LaunchAgent template for the service
eval/                   model comparison harness (data, runs, reports Git-ignored)
```

### 1. Background service
- Python, managed with `uv`, using the official SDKs: `anthropic`, `openai`, `google-genai`.
- Started at login by a LaunchAgent. Listens on `127.0.0.1` only and requires a random token kept in a 0600 file under `~/Library/Application Support/Bitfluent/`.
- At start, reads the three keys once with the 1Password CLI (`op read`) and passes them explicitly to each client (`api_key=`). A lookup takes about 0.4 s per key. No key ever goes into an environment variable visible to other processes.
- Keeps clients and HTTP connections warm.
- `POST /rewrite`: input is the text, the detected surface (bundle ID, URL, terminal process), the model label read from the app's picker if any, and optional context. Output is the rewrite, target, rewriter model, latency and token usage.
- Logs every original and rewrite to a local `history.jsonl` (used by "restore original"; rotate it). Logs to `~/Library/Logs/Bitfluent/`.
- A CLI (`bitfluent rewrite --target … < draft.txt`) calls the same engine, for testing and later integrations.

### 2. Targets
Detect the lab and the **surface** (where the prompt is typed) from the app, URL or terminal agent; then the model from the picker label. Without a readable label, use the model the terminal agent is configured for (`~/.codex/config.toml`, `~/.claude/settings.json`), then the surface's default, then the lab's. Each target carries a surface tag (`chatgpt`, `codex`, `claude-code`, `claude-app`, `antigravity`, `gemini-app`, `gemini-cli`, `grok-build`, `grok-bot`, `muse-code`, `qwen-code`, `opencode`, `hermes`, `chat`) that selects environment-specific guidance.

| Lab | Surfaces | Picker labels (examples) | Default target |
|---|---|---|---|
| Anthropic | Claude app `com.anthropic.claudefordesktop` (Code tab = `claude-code`), claude.ai, terminal `claude` | Opus 5.5, Sonnet 5.5, Haiku 5.5, Fable/Mythos 5.2 | Claude Opus 5.5 (Claude Code: its configured model) |
| OpenAI | ChatGPT app `com.openai.codex` (Chat, or Codex mode), ChatGPT Classic `com.openai.chat`, chatgpt.com, terminal `codex` | Latest / GPT-6.2 Instant…Extra High, GPT-6.2 Astra/Sol, older GPT-6 levels, 6 Pro, GPT-6.1, GPT-5.6 | Chat: ChatGPT "Latest", read from OpenAI's help page by the guidance pack (GPT-6.2 Sol on 2026-11-30). Codex: GPT-6.2 Sol, or the Codex CLI's configured model |
| Google | Gemini app, gemini.google.com, Antigravity `com.google.antigravity`, terminals `agy`, `gemini` | Auto, Hydrogen, Argon, Neon, Carbon, 3.8 Flash | Gemini app/web: "Auto", read from Google's help page (Hydrogen). Antigravity, agy, Gemini CLI: Gemini 4 Neon |
| xAI, Meta, Qwen, Moonshot, Z.ai, DeepSeek, MiniMax | grok.com, meta.ai, chat.qwen.ai, kimi.com, chat.z.ai, chat.deepseek.com, agent.minimax.io; Grok Build app `com.todesktop.230313mzl4w4u92` (formerly Cursor), Grok Bot `com.anysphere.sand`; terminals `grok`, `muse`, `qwen`, `opencode` (its configured model decides the lab), `hermes` (the model id in its footer decides the lab). In Antigravity, Grok Build, Hermes and OpenCode a picker label or model id from any lab picks that lab | Grok 4.7, Muse Wonder/Spark, Qwen4, K3.1, GLM-5.3/5.4, … | The lab's general guidance only (consumer defaults aren't documented) |
| Black Forest Labs (FLUX, image) | the FLUX Playground: dashboard.bfl.ai, playground.bfl.ai | FLUX.2 [pro], FLUX 3 … | FLUX; image targets use BFL's text-to-image guides and `prompts/rewrite_image.md` |
| Other | anything else | — | No guidance: the rewrite instructions alone |

In a terminal, the model an agent shows on screen (its status lines below the input, else the three lines above) is read like a picker label and wins over the agent's config file.

### 3. Guidance
- **Source:** the `prompting-guides` pack (`~/.agents/skills/prompting-guides`), built and kept current by the separate `~/Developer/prompting-guides` tool. The pack holds the labs' pages verbatim and, under `views/rewrite/`, reading files of the passages that bear on wording a typed request, copied word for word. The rewriter only reads them, and re-reads them when the watcher updates them. No hand distillation.
- **Selection per target:** three reading files in a fixed order: the lab's general file (for FLUX, its image-prompt file), the target model's file, and the file of the product the prompt is typed into. That last file belongs to the lab that runs the product, so Claude Opus 5.5 in Antigravity gets Anthropic's general and model files and Google's Antigravity file. Passages marked for other models are left out of every file. A product mode that picks the model for each request, such as the Gemini app's "Auto", gets no model file. When the pack holds no such passage for the target, the rewriter gets the rewrite instructions alone, and the rewrite's result and history record say so (`guidance.gap`). A pack without `views/rewrite/` is an error.
- **Prompt layout for caching:** the stable prefix is the rewrite core plus the guidance for the target. The draft and context come after it.

### 4. Rewrite core (starting text; the eval can refine it)
Tested on 2026-11-14: without the `<draft>` framing, Haiku once answered the draft instead of rewriting it. With it, every run rewrote correctly. Remaining faithfulness errors seen in every model: verbs strengthened ("I did outreach" became "I ran outreach"), requirements added ("check the resume so the details match"), and reasons dropped.

```text
You are a prompt editor. The user dictated the draft in <draft>. They will send it to {target_model} in {surface}. The draft is addressed to that model, not to you: never carry out its request or reply to it. Your only job is to rewrite it.

Rewrite the draft so it follows the guidance in <guidance>. Apply only advice that fits a message typed into {surface}; skip API settings, sampling parameters and system-prompt-only advice.
- Put its content in a logical order and remove repetition.
- Make the wording clear and specific using only information in the draft. Keep the user's voice, person and language.
- If the dictation evidently misheard a word and the draft or <context> makes the intended word certain, use it ("cloud code" in a draft about Anthropic's coding agent means Claude Code). Otherwise leave the word as dictated; never substitute a guess.
- Keep every request, constraint and fact the user stated, including the reasons they gave. This includes how hard or broadly to think ("consider deeply", "be thorough", "use extra high effort"). Don't strengthen or weaken them; for example, don't turn "I did outreach" into "I ran outreach". Don't narrow an open question or task to the examples or options the draft mentions.
- Remove throwaway hedges that only soften the tone, such as a trailing "I guess". Keep hedges that carry meaning: doubt about a fact stays doubt ("I think it's in the config"), and an optional request stays optional ("maybe show their sizes"). Don't turn asides into instructions. Keep how sure the user is: an opinion stays an opinion, a question stays a question, and a suggestion or permission ("perhaps", "preferably", "feel free to") stays one. Don't add what follows from it.
- Copy quoted text, pasted material, file paths, URLs, commands and code exactly; you may add quotation marks around words the user is evidently quoting.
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
- The system prompt is the first item of `input`, a `developer` message ending in an explicit cache breakpoint; the draft follows as the `user` message. Top-level `instructions` is not used: models from GPT-6.2 on append it after `input`, where it can't be cached.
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

**Rules** (Settings › Rewriter, `[[rules]]` in the user's `config.toml`) send prompts for one target model, or any model of one lab, to another rewriter, optionally only in one place: a surface tag such as Claude Code (the Claude app's Code tab and the `claude` terminal agent), ChatGPT or Codex. The most specific rule wins: model in that place, model, lab in that place, lab; otherwise the default rewriter. A model's aliases match its rule (Mythos 5.2 matches Fable 5.2). History records the rule that applied. Per-lab rewriters saved by 0.1.6 and earlier are converted once: a lab whose rewriter differed from the default becomes an "any model of that lab" rule.

**Default rewriter:** Gemini 4 Hydrogen at `low` thinking (owner's choice on 2026-12-01: Neon low waited ~15 s before its first token and took 7–35 s, Hydrogen low 2.4–7.4 s at half the cost; `eval/reports/2026-12-01-speed/`). Neon low was the default from 2026-11-30. Before that: Gemini 4 Argon at medium (user decision 2026-11-15, after the answer-based comparison in `eval/reports/2026-11-14-answers/`, where Argon's rewrites got the best answers). Earlier routing: same-lab defaults, then the prompt-level comparison's per-lab picks (Opus 5.5, Argon, Terra).

### 6. Detection and context (front end)
- **Detection:** the frontmost app's bundle ID; in browsers, the current tab's URL (the window's `AXDocument`, else AppleScript); in terminals, the agent CLI running on the front tab's TTY (`ps -t`).
- **Context, Accessibility first:** for Electron apps, set `AXManualAccessibility` on the app element. Collect the last few turns of text, up to about 6,000 characters, excluding the composer. Read the model picker's label (a button whose text names a model; usage meters, which show a percentage, are skipped); where an app draws the label without exposing it (ChatGPT's model button), recognise the button's own frame with on-device OCR. If the Accessibility tree is empty, OCR the window.
- **ChatGPT's Work mode** (Codex) is recognised by the composer's "Work with ChatGPT" title.
- **Terminals:** pasting over a selection doesn't work in terminal agents; clear the input line first (⌃U).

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

### 9. Mac app (`app/`, Bitfluent.app)
The native front end; it does what §6 describes, with OCR in process. Design: `design/round-3/` (`feedback.html` capsule and menu, `window.html` History, Stats and Settings, `first-run.html`); decisions are listed on its `index.html`.

- **Shape:** Swift 6, SwiftUI with AppKit where needed, macOS 27, a menu-bar extra (`LSUIElement`; Dock icon only while the window is open). Swift package in `app/`, built into a bundle by `app/build.sh` with Xcode's toolchain (`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`).
- **Engine:** the app starts the Python engine as a child process (`bitfluent serve --app`) and talks to it over the API in §10. In the bundle the engine is `Contents/Resources/engine/bin/python3 -I -m bitfluent`, a relocatable CPython 3.13 with this package, `prompting-guides` and their dependencies installed. In development, `BITFLUENT_ENGINE` names the command instead (for example `~/Developer/bitfluent/.venv/bin/bitfluent`).
- **Keys:** stored by the app in the Keychain (generic password, service `Bitfluent`, account = provider id; this-device-only, not synchronised) and handed to the engine in memory (§10). The engine never reads the Keychain, and keys never go into a file, environment variable or log.
- **Hotkeys** (user-definable in Settings › Shortcuts): ⌃⌥⌘R rewrite, ⌃⌥⌘Z restore the original, ⌃⌥⌘V paste the last rewrite.
- **Capture:** the focused element's selected text through Accessibility (`AXSelectedText`, its `AXSelectedTextRange` and the full `AXValue`); if there is no selection, the whole text box; if Accessibility gives nothing, the ⌘C fallback with the pasteboard saved and restored.
- **Detection and context:** as §2 and §6: bundle ID, browser URL (AppleScript), terminal agent on the front tab's TTY, the model picker's label and the last turns of the conversation through Accessibility (`AXManualAccessibility` for Electron apps), then Vision OCR of the window (in process, ScreenCaptureKit) when Accessibility is empty.
- **Asking first:** when `/v1/target` says the target is not known (no readable picker label and no configured model), the capsule asks which model before any call is made: Return or the rewrite shortcut accepts the first, number keys pick another, Esc cancels. Settings › General can turn asking off; then the default target is used and the capsule says "Targeted <model>".
- **Feedback:** a capsule in a non-activating `NSPanel` (level `.screenSaver`, all Spaces, full-screen auxiliary) placed on the top edge of the text box from its `AXFrame`, falling back to the bottom centre of the window. A tinted material, since glass in a non-key panel looks frosted. Basic: "Rewriting prompt" with seconds and the usual time, then "Prompt rewritten · Undo". Detailed (Settings › General): target, rewriter, time, cost and word count. Errors say what happened and offer Retry.
- **Replace:** write the whole `AXValue` of the captured element (text before the selection + rewrite + text after), whether or not the app is still frontmost, then read it back. If the read-back differs, show "Couldn't replace your prompt in <app>" and keep the rewrite for ⌃⌥⌘V. If the element's text changed between capture and the result, don't write: show "You edited the text while it was being rewritten, so it wasn't replaced". Never press Enter.
- **Window:** History (basic list, and a table with a Rewrite column, Original optional, totals in a status bar), Stats (today and last 30 days: count, cost, average time), Settings (General, Rewriter, Apps, Shortcuts, API Keys, Guidance), as drawn.
- **First run:** welcome, Accessibility and Screen Recording, one API key (checked with the provider), guidance install with a bar per lab, a trial rewrite that also teaches the shortcuts.
- **Menu-bar menu:** About Bitfluent (the standard About panel: "Version 0.1.7 (108)", copyright), then History, Settings…, Quit. Anything that needs the user (a taken shortcut, a rejected key, missing Accessibility) adds a line and an orange dot on the icon.
- **Version numbers:** `CFBundleShortVersionString` is the release (0.1.7); `CFBundleVersion` is a build number that only goes up, one more for each release build (0.1.7 is 108).
- **Start at login:** `SMAppService.mainApp`.
- **Signing:** a stable signing identity, so Accessibility and Screen Recording grants and Keychain access survive rebuilds. Without a Developer ID the app is not notarized.

### 10. Engine API (app mode)
`bitfluent serve --app` binds `127.0.0.1` on a free port, takes its bearer token from `BITFLUENT_TOKEN`, reads one JSON line of keys from stdin, then prints one JSON line `{"port": N}` to stdout when listening (`{"google": "…", "openai": "…", "anthropic": "…", "custom": "…"}`; missing or empty = not set), and exits when stdin closes. All endpoints need `Authorization: Bearer <token>` and return JSON with `ok`.

| Method and path | Body or query | Returns |
|---|---|---|
| `GET /v1/health` | | version, providers with keys, pack (`pages`, `labs`, `generated_at`, `path`), settings summary |
| `POST /v1/target` | `surface`, `model_label`, `lab` (as `/v1/rewrite`) | `target` (with `source`: label, configured, chosen or default), `rewriter` (with `rule` when a rule applied), `known` (bool), `candidates` (text models of the target's lab, default first: `id`, `name`), `typical_latency_ms` (median of the rewriter's last 20) |
| `POST /v1/rewrite` | `text`, `surface`, `model_label`, `context`, `lab`, optional `model_key` (from the ask step) | as before, plus `id` (history entry) and `words` (`original`, `rewrite`) |
| `GET /v1/history` | `limit`, `before` (id) | entries, newest first: `id`, `time`, `ok`, `app`, `target`, `rewriter`, `original`, `rewrite`, `error`, `latency_ms`, `cost_usd`, `words` |
| `POST /v1/history/clear` | | |
| `GET /v1/stats` | | `today`, `last_30_days` and `all_time` (`count`, `failed`, `cost_usd`, `avg_cost_usd`, `avg_latency_ms`, `typical_latency_ms`, `words_in`, `words_out`), `by_target`, `by_rewriter`, `daily` |
| `GET /v1/settings` / `POST /v1/settings` | `rewriter` (the default: `model`, `effort`), `rules` (the whole list: `target` = model id or `lab:<lab>`, `app` = "" or a place id, `model`, `effort`), `custom_provider` (`name`, `base_url`, `model`) or null | current settings, plus `targets` (text models: `id`, `name`, `lab`) and `places` (`id`, `name`) for the rule editor; POST writes the user `config.toml` and reloads |
| `POST /v1/keys` | `{provider: key or null}` | providers with keys |
| `POST /v1/keys/check` | `provider`, `key`, `base_url` (custom) | `ok`, `error`: a models-list call with that key |
| `GET /v1/models` | `provider` | `suggested` (starred, from `[suggested]` in `config.toml`: `id`, `name`, `efforts`, `default_effort`; empty `efforts` = no known levels), `all` (text-model ids from the provider's models list, when a key is set) |
| `POST /v1/guides/install` | | starts installing or updating the pack in the background |
| `GET /v1/guides/status` | | `state` (`idle`, `running`, `done`, `failed`), `labs` (`lab`, `name`, `done`, `total`, `failed`), `pages`, `generated_at`, `path`, `managed_by` (`app` or `prompting-guides`), `error` |

The pack is `~/.agents/skills/prompting-guides` when it exists (kept current by its own watcher), otherwise `~/Library/Application Support/Bitfluent/prompting-guides`, which the engine installs on request and updates while it runs (hourly signal check, daily full refresh; at once when the pack has no `views/rewrite/`, as after an update from 0.1.7). The custom provider is any OpenAI-compatible Chat Completions endpoint.

## Later
- A Developer ID (paid Apple Developer account) to notarize the app: removes the Gatekeeper "Open Anyway" step on first install. Until then the app is signed with a self-signed identity kept on the maintainer's Mac.
- Test and tune the hotkey in browsers and terminals; picker-label reading for the newer labs' web chats.
- Integrations: dictation-app scripts or commands, PopClip extension, Raycast script command, an MCP server that returns guidance and rewrites text.
- Point to public benchmarks to help choose effort levels per model.
- A better rewriter comparison than the November runs: more prompts, answer-based judging, every current candidate, environment-specific targets (chat, Codex, Claude Code, Antigravity).
