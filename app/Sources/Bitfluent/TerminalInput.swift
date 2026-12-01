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

    /// The model the agent shows on screen: the status lines below its input (where Codex, agy, OpenCode
    /// and Hermes show it), else the few lines just above. Returns the matching part of the line, which the
    /// engine maps to a model the way it maps picker labels; nil when no line names a model.
    static func modelLabel(in screen: String, input: String) -> String? {
        var lines = screen.replacingOccurrences(of: "\u{00A0}", with: " ").components(separatedBy: "\n")
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        let squeeze = { (s: String) in s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let head = String(squeeze(input).prefix(16)), tail = String(squeeze(input).suffix(16))
        let lowest = max(0, lines.count - 60)
        let start = (lowest..<lines.count).last { !head.isEmpty && squeeze(lines[$0]).contains(head) }
        let end = start.flatMap { s in (s..<lines.count).last { squeeze(lines[$0]).contains(tail) } } ?? start
        let below = end.map { Array(lines[($0 + 1)...]) } ?? Array(lines.suffix(12))
        let above = start.map { Array(lines[max(0, $0 - 3)..<$0].reversed()) } ?? []
        // An agent's own "mode · model" line just under its input (OpenCode: "Build · Big Pickle OpenCode"),
        // used when no known model is on screen: the engine rewrites for an unknown model with general guidance.
        var modeLine: String?
        for line in below.prefix(3) where modeLine == nil {
            let text = line.trimmingCharacters(in: CharacterSet(charactersIn: " │┃|\t─━"))
            if text.contains("·"), text.count <= 60 { modeLine = text }
        }
        for line in below + above {
            let text = line.trimmingCharacters(in: CharacterSet(charactersIn: " │┃|\t─━"))
            let range = NSRange(text.startIndex..., in: text)
            guard let match = modelPattern.firstMatch(in: text, range: range) ?? Access.pickerWords.firstMatch(in: text, range: range),
                let found = Range(match.range, in: text)
            else { continue }
            let from = text.index(found.lowerBound, offsetBy: -min(30, text.distance(from: text.startIndex, to: found.lowerBound)))
            let to = text.index(found.upperBound, offsetBy: min(30, text.distance(from: found.upperBound, to: text.endIndex)))
            let label = tidy(String(text[from..<to]))
            Log.app.info("terminal model: \(label, privacy: .public)")
            return label
        }
        Log.app.info("terminal model: \(modeLine.map { "unknown, \($0)" } ?? "none on screen", privacy: .public)")
        return modeLine.map(tidy)
    }

    /// A status line without its box-drawing and bar characters ("─╯", "[░░░░]").
    private static func tidy(_ line: String) -> String {
        let kept = String(String.UnicodeScalarView(line.unicodeScalars.filter { !(0x2500...0x259F).contains($0.value) }))
        let words = kept.replacingOccurrences(of: "[]", with: "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.trimmingCharacters(in: CharacterSet(charactersIn: " ·-|"))
    }

    /// Model ids as agents print them ("claude-opus-5-5", "gpt-6.2-sol", "grok-4.7").
    private static let modelPattern = try! NSRegularExpression(
        pattern: #"\b(claude-[a-z]+-\d+(-\d+)?|gpt-\d[\w.-]*|gemini-[\w.-]+|grok-[\w.-]+|muse-[\w.-]+|qwen[\w.-]+|kimi-[\w.-]+|glm-[\w.-]+|deepseek-[\w.-]+)\b"#,
        options: .caseInsensitive)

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
