import AppKit
import Carbon.HIToolbox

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
        Keys.press(kVK_ANSI_C, .maskCommand)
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
        Keys.press(kVK_ANSI_V, .maskCommand)
        try? await Task.sleep(for: .milliseconds(350))
        saved.restore()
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
        func arrived() -> Bool {
            guard let now = element.value?.settled else { return false }
            return now == written.settled || (!text.isEmpty && now != whole.settled && now.contains(text.settled))
        }
        element.set(kAXValueAttribute, written as CFString)
        try? await Task.sleep(for: .milliseconds(120))
        if arrived() { return .replaced }

        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
            element.matches(Access.focusedElement(of: app)), element.value?.settled == whole.settled
        else {
            // An app in the background (the user switched away) can apply the value a moment late:
            // Chromium-based apps such as Claude and ChatGPT throttle hidden windows. Wait for it
            // before calling it a failure.
            for _ in 0..<15 {
                try? await Task.sleep(for: .milliseconds(100))
                if arrived() { return .replaced }
            }
            return .failed
        }
        await Keys.waitForModifiersReleased()
        if !element.select(range) || element.selectedRange != range {
            guard range.length == (whole as NSString).length else { return .failed }
            Keys.press(kVK_ANSI_A, .maskCommand)  // the whole box
            try? await Task.sleep(for: .milliseconds(60))
        }
        if text.isEmpty {
            Keys.press(kVK_Delete)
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
