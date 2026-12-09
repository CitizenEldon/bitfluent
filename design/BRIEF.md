# Bitfluent: desktop app design brief (round 1)

## Goal

Design the macOS app for **Bitfluent**. Round 1 produces three contrasting design directions, each shown on the same key screens, so that the owner can pick one. Round 2 then designs every screen in the picked direction.

## The product

Bitfluent rewrites a prompt in place, just before it is sent to an AI model.

1. You dictate or type a rough prompt into an app, such as the ChatGPT, Claude or Gemini apps, Codex, Claude Code in a terminal, or a web chat.
2. You press a hotkey (⌃⌥⌘R today).
3. Bitfluent reads the text and works out which lab and model it's going to, from the app, the model picker's label and the terminal agent's configuration.
4. A fast rewriter model rewrites the prompt. Its instructions include, word for word, the passages of that lab's official prompting guidance that bear on wording a request. The passages come from a companion library called prompting-guides.
5. Bitfluent puts the rewrite in place of the text, 5–15 seconds after the hotkey.
6. ⌃⌥⌘Z restores the original. ⌃⌥⌘V pastes the last rewrite again.

The rewrite keeps the user's meaning, facts and constraints and adds nothing they didn't ask for. Bitfluent is a quiet utility: most of the time the user sees only the rewritten text.

Read `SPEC.md` ("What it does" and §9, "Mac app") and `README.md` in this repository for the full behaviour. §9 holds the requirements this design must meet.

## Decisions already made (don't reopen)

- **Form:** a menu-bar app (menu bar extra, no Dock icon by default). The menu-bar menu opens one standard window for **history** and **settings**.
- **Look:** native macOS 27 with Liquid Glass. Follow Apple's current Human Interface Guidelines. Within that, the three directions should differ clearly. For example, they could differ in how much the rewrite is shown in place versus in a panel, in information density, in how history is organised, and in how much personality the HUD has. Each must still feel like something Apple could ship.
- **Name:** Bitfluent. Design its menu-bar glyph and an app-icon concept per direction; rough is fine.

## Round 1 deliverable: three directions × key screens

For each direction, show:

1. **Rewriting feedback in place:** the HUD or pill shown while rewriting and on finishing. Show the in-progress, done (with undo available) and error states, and the question asked before rewriting when Bitfluent can't read the model, with its best guess first. Show it over a realistic ChatGPT or Claude window.
2. **Menu-bar menu:** status, last rewrite, the target it detected, quick actions and the way into the window.
3. **History and settings window:**
   - History: original vs rewrite, target, time, cost.
   - Settings: targets and labs, the default rewriter model and effort, rules that assign another rewriter to a target model or lab, the list of tested apps, shortcuts, start at login, API keys stored in the Keychain, and guidance library status.
   - Show the main History view and at least two Settings panes.
4. **First run:**
   - Welcome.
   - Granting Accessibility, plus the optional Screen Recording, which lets Bitfluent read a window by on-device text recognition (OCR) when the app exposes no text.
   - Adding at least one API key.
   - Installing the guidance library.
   - A first test rewrite.

Give each direction a name and a one-paragraph rationale that states its main strength and its main cost. End with one comparison page and your recommendation.

**Format:**
- High-fidelity mockups as HTML/CSS. Draw them at real macOS sizes, in light and dark mode, and use SF Pro and SF Symbols where possible.
- Put them in `design/round-1/` as one page per direction plus an `index.html` comparison page.
- For each screen, note the SwiftUI or AppKit components that would build it (`MenuBarExtra`, `Settings` scene, `NSPanel`, `glassEffect` and so on). The mockups must be buildable natively.
- Open the comparison page in Firefox for the owner (`open -a Firefox design/round-1/index.html`) and keep a local server running if you need one.

## References (read before designing)

- `design/reference/apple-hig/`: 46 pages of Apple's Human Interface Guidelines, converted from Apple's site on 2026-11-30. Start with `designing-for-macos`, `the-menu-bar` (Menu bar extras), `materials` (Liquid Glass), `windows`, `panels`, `settings`, `onboarding`, `privacy`, `keyboards`, `notifications`, `feedback`, `typography`, `color`, `sf-symbols`, `app-icons`, `layout` and `accessibility`.
- `design/reference/xcode/`: Xcode 27.2's own guidance on implementing Liquid Glass in SwiftUI and AppKit, and the new SwiftUI toolbar features.
- `design/reference/curated.md`: independent sources (Mac utility design, permission onboarding, HUD panels, WWDC sessions).
- Installed skills to use:
  - `impeccable` (design and critique; covers native platforms);
  - `interface-design` (product UI craft, settings, states);
  - `ui-ux-pro-max` (has a SwiftUI stack);
  - `emil-design-eng` (motion and polish);
  - `copy-editing` and `writing-guidelines` for UI text.
  
  Web-only skills don't apply to a native design.

## Constraints

- Public repository: mockups must not show real personal data, real dictations, 1Password item names or the owner's local paths. Use invented but realistic prompts.
- Don't commit. The owner commits when they ask.
- `design/reference/` is Git-ignored (Apple's text). Keep it that way.
- No unsolicited warnings, disclaimers, legends or small print in the mockups. Show only what helps the user act.

## What done looks like

`design/round-1/` contains three directions covering all four key screens, in light and dark, plus the comparison page with your recommendation. You have looked at every page yourself at real size in Firefox. Your final message summarises the three directions in a few lines each and asks the owner to pick one, or to combine parts of them.
