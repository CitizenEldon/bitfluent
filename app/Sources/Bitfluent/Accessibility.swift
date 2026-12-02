import AppKit
import ApplicationServices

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
    var pid: pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return pid
    }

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

    // Words that appear in model pickers (SPEC §2), matched as whole words.
    static let pickerWords = try! NSRegularExpression(
        pattern: #"\b(Opus|Sonnet|Haiku|Fable|Mythos|GPT-6[.\d]*|Luna|Terra|Sol|Astra|Instant|Extra High|Latest|Hydrogen|Argon|Neon|Carbon|Flash|FLUX[.\d]*|Kontext|Klein|Grok[ -]?\d[\d.]*|Wonder|Spark|Qwen\d*[ \w]*|Kimi[ \w.]*|GLM-[\d.]+)\b"#)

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

    /// Is the chat app in its coding-agent mode? (ChatGPT's Work or Codex mode, Claude's Code tab.)
    /// Words on Claude Code's permission-mode menu, which sits next to its message box.
    private static let claudeCodeWords = ["permissions", "accept edits", "auto-accept", "plan mode", "bypass", "ask before"]

    /// Is the chat app in its coding-agent mode? (ChatGPT's Codex mode, Claude's Code tab.)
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

// MARK: - Keys and the pasteboard

enum Keys {
    /// Posts a key press to the front app.
    static func press(_ key: Int, _ flags: CGEventFlags = []) {
        let source = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(key), keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
        }
    }

    /// A hotkey fires while its modifiers are still held; a synthetic ⌘C or ⌘V sent then would carry them.
    static func waitForModifiersReleased() async {
        let held: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand, .maskShift]
        for _ in 0..<75 where !CGEventSource.flagsState(.combinedSessionState).intersection(held).isEmpty {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

struct SavedPasteboard {
    private let items: [[NSPasteboard.PasteboardType: Data]]

    init() {
        items = (NSPasteboard.general.pasteboardItems ?? []).map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { type in item.data(forType: type).map { (type, $0) } })
        }
    }

    func restore() {
        let board = NSPasteboard.general
        board.clearContents()
        board.writeObjects(
            items.map { saved in
                let item = NSPasteboardItem()
                for (type, data) in saved { item.setData(data, forType: type) }
                return item
            })
    }
}

enum Clipboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Copies the front app's selection with ⌘C and puts the user's pasteboard back.
    static func copySelection() async -> String? {
        await Keys.waitForModifiersReleased()
        let saved = SavedPasteboard()
        let before = NSPasteboard.general.changeCount
        Keys.press(8, .maskCommand)  // C
        for _ in 0..<30 {
            try? await Task.sleep(for: .milliseconds(10))
            if NSPasteboard.general.changeCount != before {
                let text = NSPasteboard.general.string(forType: .string)
                saved.restore()
                return text
            }
        }
        return nil
    }

    /// Pastes `text` into the front app with ⌘V and puts the user's pasteboard back.
    static func paste(_ text: String) async {
        await Keys.waitForModifiersReleased()
        let saved = SavedPasteboard()
        copy(text)
        try? await Task.sleep(for: .milliseconds(30))
        Keys.press(9, .maskCommand)  // V
        try? await Task.sleep(for: .milliseconds(350))
        saved.restore()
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

/// Puts text into another app's text box and checks that it arrived.
enum Replace {
    enum Outcome: String, Codable { case replaced, pasted, failed }

    /// Replaces `range` of the box's `whole` text with `text`. Sets the box's value through
    /// Accessibility; if the app ignores that and the box still has focus in the front app, selects
    /// the range and pastes instead. The user's pasteboard is saved and restored.
    static func write(_ text: String, over range: NSRange, of whole: String, in element: AX, app: NSRunningApplication) async -> Outcome {
        let written = (whole as NSString).replacingCharacters(in: range, with: text)
        element.set(kAXValueAttribute, written as CFString)
        try? await Task.sleep(for: .milliseconds(120))
        if element.value?.settled == written.settled { return .replaced }

        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
            element.matches(Access.focusedElement(of: app)), element.value?.settled == whole.settled
        else { return .failed }
        await Keys.waitForModifiersReleased()
        if !element.select(range) || element.selectedRange != range {
            guard range.length == (whole as NSString).length else { return .failed }
            Keys.press(0, .maskCommand)  // A: the whole box
            try? await Task.sleep(for: .milliseconds(60))
        }
        if text.isEmpty {
            Keys.press(51)  // Delete
            try? await Task.sleep(for: .milliseconds(150))
        } else {
            await Clipboard.paste(text)
        }
        // Some apps (Antigravity) update the value a moment after a paste, or normalise it.
        for _ in 0..<10 {
            if let now = element.value?.settled, now == written.settled || (!text.isEmpty && now.contains(text.settled)) {
                return .pasted
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        // Antigravity never updates the value it reports after an edit, so an unchanged value means
        // "can't tell", not "failed": the paste is a real keystroke into the focused box.
        if element.value?.settled == whole.settled { return .pasted }
        return .failed
    }
}
