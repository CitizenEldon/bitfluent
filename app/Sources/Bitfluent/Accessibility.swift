import AppKit
import ApplicationServices
import Synchronization

/// An Accessibility element. Reads return nil when the attribute is missing or the app doesn't answer.
nonisolated struct AX: @unchecked Sendable, Equatable {
    let element: AXUIElement

    static func app(_ pid: pid_t) -> AX {
        let app = AX(element: AXUIElementCreateApplication(pid))
        AXUIElementSetMessagingTimeout(app.element, 1)
        return app
    }

    static func == (a: AX, b: AX) -> Bool { CFEqual(a.element, b.element) }

    private func raw(_ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    func string(_ name: String) -> String? { raw(name) as? String }
    func element(_ name: String) -> AX? {
        guard let v = raw(name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return AX(element: v as! AXUIElement)
    }

    var role: String { string(kAXRoleAttribute) ?? "" }
    var isSelected: Bool { (raw(kAXSelectedAttribute) as? Bool) == true || (raw(kAXValueAttribute) as? Int) == 1 }
    var value: String? { string(kAXValueAttribute) }
    var children: [AX] { (raw(kAXChildrenAttribute) as? [AXUIElement] ?? []).map(AX.init) }

    /// Selected range in UTF-16 units.
    var selectedRange: NSRange? {
        guard let v = raw(kAXSelectedTextRangeAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(v as! AXValue, .cfRange, &range) else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    /// Frame in display coordinates (origin at the top left of the main display), as screen capture takes it.
    var displayFrame: CGRect? {
        guard let v = raw("AXFrame"), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(v as! AXValue, .cgRect, &rect), rect.width > 0, rect.height > 0 else { return nil }
        return rect
    }

    /// Frame in AppKit screen coordinates (origin at the bottom left of the main display).
    var frame: CGRect? {
        guard let rect = displayFrame else { return nil }
        let top = CGDisplayBounds(CGMainDisplayID()).height
        return CGRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
    }

    func canSet(_ name: String) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }

    @discardableResult
    func set(_ name: String, _ value: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(element, name as CFString, value) == .success
    }

    @discardableResult
    func select(_ range: NSRange) -> Bool {
        var r = CFRange(location: range.location, length: range.length)
        guard let v = AXValueCreate(.cfRange, &r) else { return false }
        return set(kAXSelectedTextRangeAttribute, v)
    }

    /// Same element, or one with the same role in the same place (Electron hands out new references).
    func matches(_ other: AX?) -> Bool {
        guard let other else { return false }
        return self == other || (role == other.role && frame != nil && frame == other.frame)
    }
}

nonisolated enum Access {
    static let electronApps: Set = [
        "com.anthropic.claudefordesktop", "com.openai.codex", "com.google.antigravity",
        "com.todesktop.230313mzl4w4u92", "com.anysphere.sand",  // Grok Build (formerly Cursor), Grok Bot
    ]
    static let textRoles: Set = ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"]
    static let chatApps: Set = electronApps.union(["com.openai.chat"])

    /// Electron apps build their Accessibility tree only when asked.
    static func enableElectron(_ app: NSRunningApplication) {
        guard AXIsProcessTrusted(), let id = app.bundleIdentifier, electronApps.contains(id) else { return }
        AX.app(app.processIdentifier).set("AXManualAccessibility", kCFBooleanTrue)
    }

    static func focusedElement(of app: NSRunningApplication) -> AX? {
        AX.app(app.processIdentifier).element(kAXFocusedUIElementAttribute)
            ?? AX(element: AXUIElementCreateSystemWide()).element(kAXFocusedUIElementAttribute)
    }

    static func focusedWindow(of app: NSRunningApplication) -> AX? {
        let element = AX.app(app.processIdentifier)
        return element.element(kAXFocusedWindowAttribute) ?? element.element(kAXMainWindowAttribute)
    }

    // Words that appear in model pickers (SPEC §2), matched as whole words. The names in the model
    // registry's list are added to these.
    private static let builtInWords =
        #"Opus|Sonnet|Haiku|Fable|Mythos|GPT-6[.\d]*|Luna|Terra|Sol|Astra|Instant|Extra High|Latest|Helium|Hydrogen|Argon|Neon|Carbon|Flash|FLUX[.\d]*|Kontext|Klein|Grok[ -]?\d[\d.]*|Wonder|Spark|Qwen\d*[ \w]*|Kimi[ \w.]*|GLM-[\d.]+"#

    /// The built-in words and the registry's names, read again when the engine has downloaded a new list.
    static var pickerWords: NSRegularExpression {
        let support = URL.applicationSupportDirectory.appending(path: "Bitfluent/models-overview.json")
        let shipped = Bundle.main.resourceURL?.appending(path: "engine/share/bitfluent/models-overview.json")
        return pickerCache.withLock { cache in
            for file in [support, shipped].compactMap(\.self) {
                guard let date = try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
                else { continue }
                if let cache, cache.file == file, cache.date == date { return cache.words }
                guard let names = registryNames(file), let words = wordPattern(names) else { continue }
                cache = PickerCache(file: file, date: date, words: words)
                return words
            }
            return wordPattern([])!
        }
    }

    private struct PickerCache {
        let file: URL, date: Date, words: NSRegularExpression
    }
    private static let pickerCache = Mutex<PickerCache?>(nil)

    private static func wordPattern(_ names: [String]) -> NSRegularExpression? {
        let longestFirst = names.sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern)
        return try? NSRegularExpression(pattern: #"\b("# + (longestFirst + [builtInWords]).joined(separator: "|") + #")\b"#)
    }

    /// Every model's name, API id and short names; nil when the file isn't a list this version can read.
    private static func registryNames(_ file: URL) -> [String]? {
        struct Registry: Decodable {
            struct Meta: Decodable { let schema_version: Int }
            struct Model: Decodable { let name: String, api_id: String, aliases: [String] }
            let meta: Meta, models: [Model]
        }
        guard let data = try? Data(contentsOf: file), let list = try? JSONDecoder().decode(Registry.self, from: data),
            list.meta.schema_version == 5
        else { return nil }
        return list.models.flatMap { [$0.name, $0.api_id] + $0.aliases }
    }

    /// A model picker's label, or nil. Usage meters also name the model ("Usage: Weekly · Fable: 51%,
    /// Resets Mon 12:00 PM" next to Claude Code's message box) but show a percentage; pickers never do.
    static func pickerLabel(_ text: String?) -> String? {
        guard let text, !text.isEmpty, text.utf16.count <= 60, !text.contains("%"), !text.hasPrefix("Usage"),
            pickerWords.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
        else { return nil }
        return text
    }

    struct Context: Sendable {
        var text = ""
        var nodes = 0
        var label: String?
        /// A model pop-up button whose text Accessibility doesn't expose (ChatGPT): read it from the screen.
        var pickerFrame: CGRect?
    }

    /// Walks the window from the end (latest messages first), collecting text outside the composer
    /// and the model picker's label if one is visible.
    static func readContext(window: AX?, composer: AX?, maxChars: Int = 6000, budget: Double = 0.8) -> Context {
        guard let window else { return Context() }
        var chunks: [String] = []
        var total = 0, nodes = 0
        var label: String?
        var pickerFrame: CGRect?
        let deadline = Date().addingTimeInterval(budget)
        let skipped: Set = ["AXScrollBar", "AXMenuBar", "AXToolbar"]
        let buttons: Set = ["AXButton", "AXPopUpButton", "AXMenuButton", "AXComboBox"]  // Grok Build's model menu is a combo box

        func visit(_ el: AX, _ depth: Int) {
            guard nodes < 6000, total < maxChars, Date() < deadline else { return }
            nodes += 1
            if let composer, el == composer { return }
            let role = el.role
            if skipped.contains(role) { return }
            if buttons.contains(role) {
                if label == nil {
                    label = pickerLabel(el.string(kAXTitleAttribute)) ?? pickerLabel(el.string(kAXDescriptionAttribute))
                        ?? pickerLabel(el.value)
                    if label == nil {
                        for child in el.children where label == nil {
                            label = pickerLabel(child.value) ?? pickerLabel(child.string(kAXTitleAttribute))
                        }
                    }
                }
                if label == nil, pickerFrame == nil, role != "AXButton",
                    [el.string(kAXTitleAttribute), el.string(kAXDescriptionAttribute)].contains(where: { $0?.localizedCaseInsensitiveContains("model") == true })
                {
                    pickerFrame = el.displayFrame
                }
                return  // button text isn't conversation
            }
            if role == "AXStaticText" || role == "AXHeading" {
                let text = el.value ?? el.string(kAXTitleAttribute) ?? el.string(kAXDescriptionAttribute)
                if let text, text.contains(where: { !$0.isWhitespace }) {
                    chunks.append(text)
                    total += text.count + 1
                }
                if role == "AXStaticText" { return }
            }
            guard depth <= 60 else { return }
            for child in el.children.reversed() {
                visit(child, depth + 1)
                if total >= maxChars { return }
            }
        }

        visit(window, 0)
        let text = chunks.reversed().joined(separator: "\n")  // collected newest first
        return Context(text: String(text.suffix(maxChars)), nodes: nodes, label: label, pickerFrame: label == nil ? pickerFrame : nil)
    }

    /// Words on Claude Code's permission-mode menu, which sits next to its message box.
    private static let claudeCodeWords = ["permissions", "accept edits", "auto-accept", "plan mode", "bypass", "ask before"]

    /// Is the chat app in its coding-agent mode? (ChatGPT's Work or Codex mode, Claude's Code tab.)
    static func appMode(window: AX?, composer: AX?, bundleID: String) -> String {
        if bundleID == "com.openai.codex", let composer,
            [composer.string(kAXTitleAttribute), composer.string(kAXDescriptionAttribute)].contains(where: { $0?.contains("Work with ChatGPT") == true })
        {
            return "codex"
        }
        var seen: [String] = []
        func modeOf(_ el: AX) -> String? {
            let role = el.role
            let title = (el.string(kAXTitleAttribute) ?? el.string(kAXDescriptionAttribute) ?? "").lowercased()
            if bundleID == "com.openai.codex", role == "AXPopUpButton", title.contains("current mode: codex") { return "codex" }
            guard bundleID == "com.anthropic.claudefordesktop" else { return nil }
            if ["AXPopUpButton", "AXMenuButton", "AXButton"].contains(role) {
                if !title.isEmpty, seen.count < 12 { seen.append(String(title.prefix(30))) }
                if claudeCodeWords.contains(where: title.contains) { return "code" }
            }
            if ["AXRadioButton", "AXTab"].contains(role), title == "code", el.isSelected { return "code" }
            return nil
        }
        // Near the message box first: its controls are where the mode shows, and a long
        // conversation above it would use up a search from the top of the window.
        var node = composer
        for _ in 0..<6 {
            guard let current = node else { break }
            if let mode = search(current, limit: 400, modeOf) {
                Log.app.info("app mode \(mode, privacy: .public) (near the message box)")
                return mode
            }
            node = current.element(kAXParentAttribute)
        }
        guard let window else { return "" }
        let mode = search(window, limit: 3000, modeOf) ?? ""
        if bundleID == "com.anthropic.claudefordesktop" {
            Log.app.info("claude mode \(mode.isEmpty ? "chat" : mode, privacy: .public); buttons near the box: \(seen.joined(separator: " | "), privacy: .public)")
        }
        return mode
    }

    private static func search(_ root: AX, limit: Int, _ match: (AX) -> String?) -> String? {
        var count = 0
        let deadline = Date().addingTimeInterval(0.5)
        var found: String?
        func visit(_ el: AX, _ depth: Int) {
            guard found == nil, count < limit, depth <= 40, Date() < deadline else { return }
            count += 1
            if let mode = match(el) { found = mode; return }
            for child in el.children { visit(child, depth + 1) }
        }
        visit(root, 0)
        return found
    }

    /// The first text field whose value looks like an address (Firefox has no scriptable URL).
    static func addressBarValue(window: AX?) -> String? {
        guard let window else { return nil }
        var found: String?
        var count = 0
        func visit(_ el: AX, _ depth: Int) {
            guard found == nil, count <= 400, depth <= 12 else { return }
            count += 1
            let role = el.role
            if role == "AXTextField" || role == "AXComboBox", let v = el.value,
                v.range(of: #"^\S+\.[A-Za-z]{2,}"#, options: .regularExpression) != nil
            {
                found = v
                return
            }
            for child in el.children { visit(child, depth + 1) }
        }
        visit(window, 0)
        return found
    }
}

extension Access.Context {
    /// The model picker's label: from Accessibility, or read from the screen when the button hides its text.
    func pickerLabel(pid: pid_t) async -> String {
        if let label { return label }
        guard let pickerFrame else { return "" }
        let seen = await OCR.text(in: pickerFrame, pid: pid)
        return seen.count <= 60 ? seen : ""
    }
}
