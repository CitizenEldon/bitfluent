# Bitfluent — design

## What it does

The user dictates into a prompt field (mostly in the Claude and ChatGPT desktop apps, sometimes in a browser or a terminal agent) and presses one hotkey. Bitfluent replaces the selection, or the whole field when nothing is selected, with a rewrite that follows the official prompting guidance for the model the prompt is going to. During a rewrite the user approves nothing; the one exception is choosing the model when Bitfluent can't determine it (§9, Asking first).

**Design decisions**
- Every model call uses an API key, not a subscription, and the API each lab recommends.
- No preview and no diff. The text box the user typed into is the preview: the user reads the rewrite there before pressing Enter. Bitfluent never presses Enter.
- A small indicator (the capsule, §9) shows while the rewrite runs.
- When the draft lacks details, the rewrite never adds a line such as "Before you start, ask me…", because with that line the target model replies with questions instead of an answer.
- Context from the conversation is read through Accessibility, or by on-device OCR of the front window when Accessibility gives no text (§6).
- The hotkey is the main way to start a rewrite. Dictation is done by a separate dictation app, not by Bitfluent.
- A larger, slower rewriter model is acceptable when its rewrites are better enough to justify the wait.

## Components

```
src/bitfluent/          Python package (uv): service, CLI, engine, backends, targets, guidance
prompts/                the rewriter's instructions: rewrite_core.md (text), rewrite_image.md (image prompts)
app/                    the Mac app (Swift) and the scripts that build it with the embedded engine
launchd/                LaunchAgent template for the service
eval/                   model comparison harness (data, runs, reports Git-ignored)
```

### 1. Engine
- Python, managed with `uv`, using the official SDKs: `anthropic`, `openai`, `google-genai`. It is an HTTP service on `127.0.0.1` that requires a random bearer token, and it keeps clients and HTTP connections warm.
- **In the app** it runs as a child process that gets its keys from the app in memory (§9, §10).
- **For development and the eval** it runs as a LaunchAgent (`bitfluent install-agent`) on a fixed port, with its token in a 0600 file under `~/Library/Application Support/Bitfluent/`. At start it reads the keys once with the 1Password CLI (`op read`) and passes them explicitly to each client (`api_key=`). In either mode no API key ever goes into an environment variable, a file or a log. A CLI (`bitfluent rewrite --target … < draft.txt`) calls this service.
- `POST /v1/rewrite`: input is the text, the detected surface (bundle ID, URL, terminal process), the model label read from the app's picker if any, and optional context. Output is the rewrite, target, rewriter model, latency, token usage and cost.
- Every original and rewrite is appended to a local `history.jsonl`, which "restore original", History and Stats read. When the file passes 5 MB it is renamed `history.jsonl.1` and the older files move up one number; at most three older files are kept, so once there are three, each rotation deletes the oldest. Settings can also delete entries older than a number of days (`history_keep_days`; 0 sets no age limit, but rotation still deletes the oldest file). Logs go to `~/Library/Logs/Bitfluent/`.

### 2. Targets
The engine detects the lab and the **surface** (where the prompt is typed) from the app, URL or terminal agent, then the model from the picker label. Without a readable label, it uses the model the terminal agent is configured for (`~/.codex/config.toml`, `~/.claude/settings.json`). A label that names a product mode counts as read: "Auto" in the Gemini app, at gemini.google.com and in Antigravity is a known target (the Gemini app's "Auto"), so the app does not ask; in ChatGPT or the Claude app "Auto" matches no label, so the target is not known. When neither a label nor a configured model is found, the target is not known: the app asks the user (§9, Asking first), and the surface's default, else the lab's, is used without asking only when asking is turned off or no model is offered. Each target carries a surface tag (`chatgpt`, `codex`, `claude-code`, `claude-app`, `antigravity`, `gemini-app`, `gemini-cli`, `grok-build`, `grok-bot`, `muse-code`, `qwen-code`, `opencode`, `hermes`, and `chat` for the web chats of the labs in the xAI row) that selects environment-specific guidance.

| Lab | Surfaces | Picker labels (examples) | Default target |
|---|---|---|---|
| Anthropic | Claude app `com.anthropic.claudefordesktop` (Code tab = `claude-code`), claude.ai, terminal `claude` | Opus 5.6, Sonnet 5.6, Haiku 5.5, Fable 5.2, Mythos 5.2 | The model the registry lists as “Opus”. In Claude Code, a recognized configured model takes precedence over this default. |
| OpenAI | ChatGPT desktop `com.openai.codex` (Work and Codex share the Codex tag), ChatGPT Classic `com.openai.chat`, chatgpt.com, terminal `codex` | GPT-6.3 Astra, GPT-6.2 Astra/Sol, Latest / GPT-6.2 Instant…Extra High, GPT-6.1, GPT-6, 6 Pro, GPT-5.6. “Astra” alone means GPT-6.3 Astra. | Chat uses the pack’s ChatGPT “Latest” alias (currently GPT-6.2 Sol). For the Codex tag, Bitfluent uses the model in `~/.codex/config.toml` if it recognizes the ID. Otherwise it falls back to GPT-6.2 Sol. |
| Google | Gemini app, gemini.google.com, Antigravity `com.google.antigravity`, terminals `agy`, `gemini` | Auto, Helium, Hydrogen, Argon, Neon, Carbon, 3.8 Flash | Gemini app/web: "Auto", read from Google's help page (Hydrogen). Antigravity, agy, Gemini CLI: Gemini 4 Neon |
| xAI, Meta, Qwen, Moonshot, Z.ai, DeepSeek, MiniMax | grok.com, meta.ai, chat.qwen.ai, kimi.com, chat.z.ai, chat.deepseek.com, agent.minimax.io; Grok Build app `com.todesktop.230313mzl4w4u92` (formerly Cursor), Grok Bot `com.anysphere.sand`; terminals `grok`, `muse`, `qwen`, `opencode` (its configured model decides the lab), `hermes` (the model id in its footer decides the lab). In Antigravity, Grok Build, Hermes and OpenCode a picker label or model id from any lab picks that lab | Grok 4.7, Muse Wonder/Spark, Qwen4, K3.1, GLM-5.3/5.4, … | The lab's general guidance only (consumer defaults aren't documented) |
| Black Forest Labs (FLUX, image) | the FLUX Playground: dashboard.bfl.ai, playground.bfl.ai | FLUX.2 [pro], FLUX 3 … | FLUX; image targets use BFL's text-to-image guides and `prompts/rewrite_image.md` |
| Other | anything else | — | No guidance: the rewrite instructions alone |

In a terminal, the model an agent shows on screen (its status lines below the input, else the three lines above) is read like a picker label and wins over the agent's config file.

**Model names.** The engine recognizes the names, API IDs and short names (“Opus 5.6”) listed in the public [model registry](https://github.com/CitizenEldon/prompting-guides/blob/model-list/models.json), in the guidance pack's catalogue and in `targets.py`, so a new model needs no app update. `registry.py` downloads the registry at most once a day to `models-overview.json` in the support folder. Without a usable download it reads the copy shipped in the app. A file with another `meta.schema_version` is ignored. The app adds the same names to the words by which it recognizes a model picker (`Access.pickerWords`). In a label:

1. A name with a version (“GPT-6.2 Astra”) decides first, the longest first.
2. Then the patterns in `targets.py` that matched a version (“GPT-6 Pro”).
3. For a family name alone (“Astra”), the registry decides, then the patterns.

### 3. Guidance
- **Source:** the `prompting-guides` pack (`~/.agents/skills/prompting-guides`), built and kept current by the separate [prompting-guides](https://github.com/CitizenEldon/prompting-guides) tool, or the app's own copy of it (§10). The pack holds the labs' pages verbatim and, under `views/rewrite/`, reading files of the passages that bear on wording a typed request, copied word for word. The engine only reads these files, and re-reads them when the pack's watcher updates them. Nobody summarises or edits the guidance by hand.
- **Selection per target:** three reading files in a fixed order: the lab's general file (for FLUX, its image-prompt file), the target model's file, and the file of the product the prompt is typed into. That last file belongs to the lab that runs the product, so Claude Opus 5.5 in Antigravity gets Anthropic's general and model files and Google's Antigravity file. Passages marked for other models are left out of every file. For a product mode, the pack names a model: ChatGPT's "Latest" gets that model's file; a mode the pack marks as picking the model for each request, such as the Gemini app's "Auto", gets no model file. When the model is not known, no passages are left out. When none of the three files holds a passage for the target, the rewriter gets the rewrite instructions alone, and the rewrite's result and history record say so (`guidance.gap`); when only some do, the rewriter gets those and no gap is recorded. Rewrites fail when there is no pack, when a file the pack lists is missing, or when the pack has no `views/rewrite/` (the app's own pack is then updated at once, §10; a shared pack must be updated by prompting-guides).
- **Prompt layout for caching:** the stable prefix is the rewrite core plus the guidance for the target. The draft and context come after it.

### 4. Rewrite core
The rewriter's instructions are `prompts/rewrite_core.md`, and `prompts/rewrite_image.md` for image targets. The draft is framed in `<draft>` tags and declared to be addressed to the target model: without that framing a small model sometimes answers the draft instead of rewriting it. The rules name the faithfulness errors every model tends to make: verbs strengthened ("I did outreach" became "I ran outreach"), requirements added ("check the resume so the details match"), and reasons dropped. Dictation also holds changes of mind: the rewrite keeps only the user's final version and drops what it replaced, because a prompt that says something and takes it back reads as a contradiction (an early core kept "Include Hydrogen, Neon, and Carbon, though maybe remove Carbon"). Three short worked examples follow the rules, as Google and Anthropic both recommend.

The rewriter returns the rewrite inside `<rewrite>` tags, which the engine removes before the app puts the rewrite in the text box. If the `<rewrite>` tags are missing or empty, the rewrite opens with an answer's opening phrase that the draft does not open with, or its length exceeds (3 × the draft's length) + 600 characters, the user's text stays unchanged and the capsule shows an error.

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

**Model IDs and prices** are in the [model registry](https://github.com/CitizenEldon/prompting-guides/blob/model-list/models.json). Costs use its Standard price in force on the day, for requests in the lowest input-token band. `pricing.py` holds the prices used when the registry has none for a model. Check IDs against each lab's models endpoint.

Claude cache writes cost 1.25× input with the 5-minute TTL and 2× with the 1-hour TTL.

**Rules** (Settings › Rewriter, `[[rules]]` in the user's `config.toml`) send prompts for one target model, or any model of one lab, to another rewriter, optionally only in one place: a surface tag such as Claude Code (the Claude app's Code tab and the `claude` terminal agent), ChatGPT or Codex. The most specific rule wins: model in that place, model, lab in that place, lab; otherwise the default rewriter. A model's aliases match its rule (Mythos 5.2 matches Fable 5.2). History records the rule that applied. Per-lab rewriters saved by 0.1.6 and earlier are converted once: a lab whose rewriter differed from the default becomes an "any model of that lab" rule.

**Default rewriter:** Gemini 4 Hydrogen at `low` thinking, for speed: 2.4–7.4 s per rewrite, where Neon at `low` waits about 15 s before its first token. A rewriter whose provider has no key fails with "no API key loaded for <provider>"; no other rewriter is tried.

**Effort and time limit:** a rewriter saved without an effort level uses the model's default from the pack's effort table, else `medium`. Each attempt is given up after 45 s at `low` or less and after 120 s above that, and is tried once more.

### 6. Detection and context (front end)
- **Detection:** the frontmost app's bundle ID; in browsers, the current tab's URL (the window's `AXDocument`, else AppleScript); in terminals, the agent CLI running on the front tab's TTY (`ps -t`).
- **Context, Accessibility first:** for Electron apps, set `AXManualAccessibility` on the app element. Collect the last few turns of text, up to about 6,000 characters, excluding the composer. Read the model picker's label (a button whose text names a model; usage meters, which show a percentage, are skipped); where an app draws the label without exposing it (ChatGPT's model button), recognise the button's own frame with on-device OCR. When the window of a browser, ChatGPT Classic or an Electron app (Claude, ChatGPT, Antigravity, Grok Build, Grok Bot) exposes fewer than 15 Accessibility elements, OCR the window.
- **ChatGPT's Work and Codex modes** both get the `codex` tag: Work mode is recognised by the composer's "Work with ChatGPT" title, Codex mode by a mode button titled "current mode: codex".
- **Terminals:** a terminal exposes no text box, so a terminal agent's input line is read from the terminal's screen (Ghostty's screen file, Terminal and iTerm2 through AppleScript, other terminals by on-device text recognition). Pasting over a selection doesn't work there: the input is cleared with keystrokes (⌃E to its end, then one Backspace per character plus eight) before the rewrite is pasted.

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
  - 1–10 scores for faithfulness, order and clarity, removal of repetition, specificity from the user's own words, fit with the guidance for a chat message, adding nothing for missing details, and length;
  - an overall score.
- It also returns a ranking.
- Run each judge twice with different orders to check for position bias. Report per-judge results too, so any self-preference shows.

**Report** (`eval/reports/<date>/`, Markdown + HTML)
- Per-candidate scores (mean and by judge), rank, judge agreement, latency p50 and p90, and cost per rewrite.
- Side-by-side examples.
- A recommended default rewriter per target lab, plus a fast alternative.

**Budget:** about $10–15 per full run. The script stops before a call that would pass `--budget` ($20 by default).

### 9. Mac app (`app/`, Bitfluent.app)
The native front end; it does what §6 describes, with OCR in process. Design: `design/round-3/` (`feedback.html` capsule and menu, `window.html` History, Stats and Settings, `first-run.html`); decisions are listed on its `index.html`.

- **Shape:** Swift 6, SwiftUI with AppKit where needed, macOS 27, a menu-bar extra (`LSUIElement`; Dock icon only while the window is open). Swift package in `app/`, built into a bundle by `app/build.sh` with Xcode's toolchain (`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`).
- **Engine:** the app starts the Python engine as a child process (`bitfluent serve --app`) and talks to it over the API in §10. In the bundle the engine is `Contents/Resources/engine/bin/python3 -I -m bitfluent`, a relocatable CPython 3.13 with this package, `prompting-guides` and their dependencies installed. In development, `BITFLUENT_ENGINE` names the command instead (for example a checkout's `.venv/bin/bitfluent`).
- **Keys:** stored by the app in the Keychain (generic password, service `Bitfluent`, account = provider id; this-device-only, not synchronised) and handed to the engine in memory (§10). The engine never reads the Keychain, and keys never go into a file, environment variable or log.
- **Hotkeys** (user-definable in Settings › Shortcuts): ⌃⌥⌘R rewrite, ⌃⌥⌘Z restore the original, ⌃⌥⌘V paste the last rewrite.
- **Capture:** the focused element's selected text through Accessibility (`AXSelectedText`, its `AXSelectedTextRange` and the full `AXValue`); if there is no selection, the whole text box; in a terminal agent, its input line as read from the screen (§6); if Accessibility gives nothing, ⌘C (after ⌘A when nothing is selected) with the pasteboard saved and restored.
- **Detection and context:** as §2 and §6: bundle ID, browser URL (the window's `AXDocument`, else AppleScript), terminal agent on the front tab's TTY, the model picker's label and the last turns of the conversation through Accessibility (`AXManualAccessibility` for Electron apps), then Vision OCR of the window (in process, ScreenCaptureKit) when Accessibility exposes fewer than 15 elements (§6).
- **Asking first:** when `/v1/target` says the target is not known (no readable picker label and no configured model), the capsule asks which model before any call is made. It offers `candidates`, with the model last chosen in that app first, else the default target: Return or the rewrite shortcut accepts the first, number keys pick another, Esc cancels. With one candidate, that model is used without asking. Settings › General can turn asking off; with asking off or no candidates, the default target is used and the finished capsule says "Couldn't read the model. Targeted <model>." with Change; for an app with no known lab it says "Unknown app. Rewritten with general advice.", with Change only when there are candidates.
- **Feedback:** a capsule in a non-activating `NSPanel` (level `.screenSaver`, all Spaces, full-screen auxiliary) placed on the top edge of the text box from its `AXFrame`, falling back to the bottom centre of the window. A tinted material, since glass in a non-key panel looks frosted. Basic: "Rewriting prompt" with seconds and the usual time, then "Prompt rewritten · Undo". Detailed (Settings › General): target, rewriter, time, cost and word count. Errors say what happened and offer Retry.
- **Replace:** write the whole `AXValue` of the captured element (text before the selection + rewrite + text after), whether or not the app is still frontmost, then read it back. If the read-back differs and the box still has focus in the front app with its captured text, select the range (or ⌘A for the whole box) and paste with ⌘V, then read back again. If it still differs, show "Couldn't replace your prompt in <app>" and keep the rewrite for ⌃⌥⌘V. If the user has switched to another app, the read-back waits up to 1.5 s; if the text is still unconfirmed, the capsule hides and the box is read again when the user returns, before either result is shown. If the element's text changed between capture and the result, don't write: show "You edited the text while it was being rewritten, so it wasn't replaced". Never press Enter.
- **Window:** History (basic list, and a table with a Rewrite column, Original optional, totals in a status bar), Stats (Today, 7 Days, 30 Days or All, counted in calendar days ending today, so 7 Days is today and the six days before; computed by the app from every `/v1/history` entry, rotated files included: successful rewrites, total cost including failed rewrites, average time and a cost chart, grouped by target, rewriter or app), Settings (General, Rewriter, Apps, Shortcuts, API Keys, Guidance), as drawn.
- **First run:** welcome, Accessibility and Screen Recording, one API key (checked with the provider), guidance install with a bar per lab, a trial rewrite that also teaches the shortcuts.
- **Menu-bar menu:** About Bitfluent (the standard About panel, with the version and build), then History, Settings…, Quit. Anything that needs the user (a taken shortcut, a rejected key, missing Accessibility) adds a line and an orange dot on the icon.
- **Version numbers:** `CFBundleShortVersionString` is the release, the version in `pyproject.toml`; `CFBundleVersion` is a build number that only goes up, one more for each release build.
- **Start at login:** `SMAppService.mainApp`.
- **Signing:** a stable signing identity, so Accessibility and Screen Recording grants and Keychain access survive rebuilds. Without a Developer ID the app is not notarized.

### 10. Engine API (app mode)
`bitfluent serve --app` binds `127.0.0.1` on a free port and takes its bearer token from `BITFLUENT_TOKEN`. It reads one JSON line of keys from stdin (`{"google": "…", "openai": "…", "anthropic": "…", "custom": "…"}`; a missing or empty value means that provider has no key), prints one JSON line `{"port": N}` to stdout once it is listening, and exits when stdin closes. All endpoints need `Authorization: Bearer <token>` and return JSON with `ok`.

| Method and path | Body or query | Returns |
|---|---|---|
| `GET /v1/health` | | `version`, `providers` (those with a key), `rewriter`, `rules`, `pack` (an object with `pack` = the pack's folder, `pages` and `labs` = counts, `generated_at`; null when no pack is installed) |
| `POST /v1/target` | `surface`, `model_label`, `lab` (as `/v1/rewrite`; a `lab` replaces the lab the engine detects from the surface) | `target` (with `source`: label, configured, chosen or default), `rewriter` (with `rule` when a rule applied), `known` (bool), `candidates` (text models of the target's lab, default first: `id`, `name`), `typical_latency_ms` (median of the rewriter's last 20) |
| `POST /v1/rewrite` | `text`, `surface`, `model_label`, `context`, `lab`, optional `model_key` (from the ask step) and `request_id` (for cancelling) | `rewrite`, `target`, `rewriter`, `guidance` (`sources`, and `gap` when the pack held nothing for the target), `usage`, `cost_usd`, `latency_ms`, `id` (history entry), `words` (`original`, `rewrite`); on failure `error` and `error_kind` |
| `GET /v1/history` | `limit`, `before` (id) | entries, newest first: `id`, `time`, `ok`, `app`, `target`, `rewriter`, `original`, `rewrite`, `error`, `latency_ms`, `cost_usd`, `words` |
| `POST /v1/history/cancel` | `request_id` | flags that rewrite's entry, so History and Stats leave it out |
| `POST /v1/history/clear` | | |
| `GET /v1/stats` | | `today`, `last_30_days` and `all_time` (`count`, `failed`, `cost_usd`, `avg_cost_usd`, `avg_latency_ms`, `typical_latency_ms`, `words_in`, `words_out`), `by_target`, `by_rewriter` and `daily` (the last 30 days) |
| `GET /v1/settings` / `POST /v1/settings` | `rewriter` (the default: `model`, `effort`), `rules` (the whole list: `target` = model id or `lab:<lab>`, `app` = "" or a place id, `model`, `effort`), `custom_provider` (`name`, `base_url`, `model`) or null, `history_keep_days` (0 = no age limit; rotation still applies, §1), `guides_auto_update` | current settings, plus `providers` (those with a key), and `targets` (text models: `id`, `name`, `lab`) and `places` (`id`, `name`) for the rule editor; POST writes the user `config.toml` and reloads |
| `POST /v1/keys` | `{provider: key or null}` | providers with keys |
| `POST /v1/keys/check` | `provider`, `key`, `base_url` (custom) | `ok`, `error`: a models-list call with that key |
| `GET /v1/models` | `provider` | `suggested` (starred, from `[suggested]` in `config.toml`), and from the provider's models list when a key is set: `all` (current text models; for Google and Anthropic every text model), `older` and `dated` (OpenAI only), or `error`. Each model has `id`, `name`, `efforts` and `default_effort`, the levels from the pack's effort table for its API; empty `efforts` = no known levels. The app's Refresh button asks again |
| `POST /v1/models/check` | `model`, `effort` | `ok`, `error`: one tiny call with the request a rewrite makes, to learn whether the model accepts it |
| `POST /v1/guides/install` | | `started`: installs or updates the pack in the background |
| `GET /v1/guides/status` | | `state` (`idle`, `running`, `done`, `failed`), `labs` (`lab`, `name`, `done`, `total`, `failed`, `last_changed`, `pages`), `pages`, `generated_at`, `path`, `managed_by` (`app` or `prompting-guides`), `error` |
| `POST /v1/complete` | `model`, `system`, `user`, `effort`, optional `json_schema`, `cache_key`, `max_output_tokens`, `timeout`, `cache_ttl` | `text`, `model`, `usage`, `latency_ms`, `stop_reason`, `cost_usd`: a plain model call, for the eval's judges and candidates |
| `POST /v1/reload` | | reads the settings and the pack again |

The pack is `~/.agents/skills/prompting-guides` when that folder holds an `index.json` (kept current by its own watcher), otherwise `~/Library/Application Support/Bitfluent/prompting-guides`, which the engine installs on request and, while `guides_auto_update` is true, updates while it runs (hourly signal check, daily full refresh). When that pack has no `views/rewrite/`, the engine updates it at start whatever the setting. The custom provider is any OpenAI-compatible Chat Completions endpoint.

## Later
- A Developer ID (paid Apple Developer account) to notarize the app: removes the Gatekeeper "Open Anyway" step on first install. Until then the app is signed with a self-signed identity kept on the maintainer's Mac.
- Test and tune the hotkey in browsers and terminals; picker-label reading for the newer labs' web chats.
- Integrations: dictation-app scripts or commands, PopClip extension, Raycast script command, an MCP server that returns guidance and rewrites text.
- Point to public benchmarks to help choose effort levels per model.
- A better rewriter comparison: more and longer prompts, answer-based judging, every current candidate, environment-specific targets (chat, Codex, Claude Code, Antigravity).
