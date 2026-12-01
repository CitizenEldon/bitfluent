import AppKit
import Carbon.HIToolbox

/// The input line of a terminal coding agent (Claude Code, Codex, agy, grok, ...): read from the
/// terminal's screen text, and replaced by keystrokes, because a terminal exposes no text box.
///
/// Reading: Ghostty writes its screen to a file on request (AppleScript `write_screen_file`);
/// Terminal and iTerm2 return their contents through AppleScript; other terminals are read with
/// on-device text recognition. The input is the lowest line that starts with a prompt marker
/// (❯ › > »), with its wrapped continuation lines, or else the text between the input box's rules.
///
/// Replacing: move to the end of the input, delete it with Backspace (a few extra presses on an
/// empty line do nothing), then paste. Limits: the cursor must be on the input's last line, and
/// wrapped lines are joined with a space, so a deliberate line break in a draft becomes a space.
enum TerminalInput {
    private static let markers: Set<Character> = ["❯", "›", ">", "»", "❱"]
    private static let ruleCharacters = Set("─━═╌╍┄┈╴╶-_╭╮╰╯┌┐└┘▔▁")

    /// The terminal's visible text, or nil if it can't be read.
    static func screen(of app: NSRunningApplication) async -> String? {
        switch app.bundleIdentifier ?? "" {
        case "com.mitchellh.ghostty":
            let saved = SavedPasteboard()
            let before = NSPasteboard.general.changeCount
            _ = await SurfaceDetector.applescript(
                "tell application id \"com.mitchellh.ghostty\" to perform action \"write_screen_file:copy\" on focused terminal of selected tab of front window")
            var path: String?
            for _ in 0..<40 where path == nil {
                if NSPasteboard.general.changeCount != before { path = NSPasteboard.general.string(forType: .string) }
                else { try? await Task.sleep(for: .milliseconds(25)) }
            }
            saved.restore()
            guard let path, let text = try? String(contentsOfFile: path.trimmingCharacters(in: .whitespacesAndNewlines), encoding: .utf8)
            else { return nil }
            try? FileManager.default.removeItem(atPath: path.trimmingCharacters(in: .whitespacesAndNewlines))
            return text
        case "com.apple.Terminal":
            return await SurfaceDetector.applescript("tell application \"Terminal\" to return contents of selected tab of front window")
        case "com.googlecode.iterm2":
            return await SurfaceDetector.applescript("tell application \"iTerm2\" to return contents of current session of current window")
        default:
            let text = await OCR.windowText(pid: app.processIdentifier, maxChars: 20_000, excludeBottom: 0)
            return text.isEmpty ? nil : text
        }
    }

    /// The agent's current input, from the screen text.
    static func input(in screen: String) -> String? {
        var lines = screen.replacingOccurrences(of: "\u{00A0}", with: " ").components(separatedBy: "\n")
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        func inner(_ line: String) -> String { line.trimmingCharacters(in: CharacterSet(charactersIn: " │┃|\t")) }
        func isRule(_ line: String) -> Bool {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard let first = t.first else { return false }
            return "╭╰┌└".contains(first) || t.allSatisfy { ruleCharacters.contains($0) }
        }
        // Lowest prompt line first: the input sits at the bottom, below the conversation.
        for i in stride(from: lines.count - 1, through: max(0, lines.count - 60), by: -1) {
            let line = inner(lines[i])
            guard let first = line.first, markers.contains(first) else { continue }
            var parts = [String(line.dropFirst()).trimmingCharacters(in: .whitespaces)]
            var j = i + 1
            while j < lines.count, !isRule(lines[j]) {
                let next = inner(lines[j])
                if next.isEmpty { break }
                parts.append(next)
                j += 1
            }
            let text = parts.joined(separator: " ").trimmingCharacters(in: .whitespaces)
            Log.app.info("terminal input: prompt marker \(String(first), privacy: .public), \(text.count) chars")
            return text.isEmpty ? nil : text
        }
        // A box marked by a heavy left bar (OpenCode): the lowest run of "┃" lines with text.
        if let last = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("┃") && !inner($0).isEmpty }),
            last >= lines.count - 25
        {
            var first = last
            while first > 0, lines[first - 1].trimmingCharacters(in: .whitespaces).hasPrefix("┃") { first -= 1 }
            let block = lines[first...last].map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " ┃│")) }.filter { !$0.isEmpty }
            // The box's last line is often a status line (model, mode); the input is above it.
            let text = (block.count > 1 ? block.dropLast() : block[...]).joined(separator: " ")
            if !text.isEmpty {
                Log.app.info("terminal input: bar box, \(text.count) chars")
                return text
            }
        }
        // No marker: the text between the last two rules (an input box drawn with lines).
        let rules = lines.indices.filter { isRule(lines[$0]) }
        if rules.count >= 2 {
            let (top, bottom) = (rules[rules.count - 2], rules[rules.count - 1])
            let text = lines[(top + 1)..<bottom].map(inner).filter { !$0.isEmpty }.joined(separator: " ")
            if !text.isEmpty {
                Log.app.info("terminal input: between rules, \(text.count) chars")
                return text
            }
        }
        let shapes = lines.suffix(8).map { String($0.trimmingCharacters(in: .whitespaces).prefix(2)) }.joined(separator: " | ")
        Log.app.info("terminal input: not found; bottom lines start with: \(shapes, privacy: .public)")
        return nil
    }

    /// The last model id ("claude-opus-5-5", "gpt-6.2-sol") in the screen's bottom lines, for agents
    /// that show their model in a footer.
    static func modelID(in screen: String) -> String? {
        let bottom = screen.split(separator: "\n").suffix(12).joined(separator: "\n")
        let pattern = try! NSRegularExpression(
            pattern: #"\b(claude-[a-z]+-\d+(-\d+)?|gpt-\d[\w.-]*|gemini-[\w.-]+|grok-[\w.-]+|qwen[\w.-]+|kimi-[\w.-]+|glm-[\w.-]+|deepseek-[\w.-]+)\b"#,
            options: .caseInsensitive)
        let range = NSRange(bottom.startIndex..., in: bottom)
        guard let match = pattern.matches(in: bottom, range: range).last, let found = Range(match.range, in: bottom) else { return nil }
        Log.app.info("terminal model id: \(bottom[found], privacy: .public)")
        return String(bottom[found])
    }

    /// Deletes the current input (`length` characters, the cursor at its end) and types `text`.
    static func replace(length: Int, with text: String) async {
        await Keys.waitForModifiersReleased()
        Keys.press(kVK_ANSI_E, .maskControl)  // end of the line
        for n in 0..<(length + 8) {
            Keys.press(kVK_Delete)
            if n % 40 == 39 { try? await Task.sleep(for: .milliseconds(15)) }  // let the agent keep up
        }
        try? await Task.sleep(for: .milliseconds(60))
        await Clipboard.paste(text)
    }

    /// Whether the agent's input now starts like `text` (nil when the screen can't be read).
    static func shows(_ text: String, in app: NSRunningApplication) async -> Bool? {
        try? await Task.sleep(for: .milliseconds(250))
        guard let screen = await screen(of: app) else { return nil }
        let squeeze = { (s: String) in s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let want = String(squeeze(text).prefix(24))
        return squeeze(input(in: screen) ?? "").hasPrefix(want) || squeeze(screen).contains(want)
    }
}
