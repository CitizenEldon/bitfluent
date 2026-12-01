import AppKit
import Carbon.HIToolbox
import SwiftUI

/// A key with modifiers, stored as Carbon values.
struct Shortcut: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt32

    init(_ keyCode: Int, _ modifiers: Int = controlKey | optionKey | cmdKey) {
        self.keyCode = UInt32(keyCode)
        self.modifiers = UInt32(modifiers)
    }

    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection([.control, .option, .shift, .command])
        guard !flags.intersection([.control, .option, .command]).isEmpty else { return nil }
        var m = 0
        if flags.contains(.control) { m |= controlKey }
        if flags.contains(.option) { m |= optionKey }
        if flags.contains(.shift) { m |= shiftKey }
        if flags.contains(.command) { m |= cmdKey }
        self.init(Int(event.keyCode), m)
    }

    var display: String {
        var s = ""
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        return s + Self.keyName(keyCode)
    }

    private static let named: [Int: String] = [
        kVK_Return: "↩", kVK_Tab: "⇥", kVK_Space: "Space", kVK_Delete: "⌫", kVK_Escape: "⎋",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]

    /// The character the key produces on the current keyboard layout, without modifiers.
    static func keyName(_ keyCode: UInt32) -> String {
        if let name = named[Int(keyCode)] { return name }
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
            let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return "?" }
        let layout = unsafeBitCast(raw, to: CFData.self) as Data
        var dead: UInt32 = 0
        var length = 0
        var chars = [UniChar](repeating: 0, count: 4)
        let status = layout.withUnsafeBytes { bytes in
            UCKeyTranslate(
                bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress, UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0,
                UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, chars.count, &length, &chars)
        }
        guard status == noErr, length > 0 else { return "?" }
        return String(utf16CodeUnits: chars, count: length).uppercased()
    }
}

enum HotkeyAction: String, CaseIterable {
    case rewrite, restore, pasteLast

    var title: String {
        switch self {
        case .rewrite: "Rewrite the selected text"
        case .restore: "Put the original back"
        case .pasteLast: "Paste the last rewrite"
        }
    }

    var defaultShortcut: Shortcut {
        switch self {
        case .rewrite: Shortcut(kVK_ANSI_R)
        case .restore: Shortcut(kVK_ANSI_Z)
        case .pasteLast: Shortcut(kVK_ANSI_V)
        }
    }

    var shortcut: Shortcut {
        get {
            guard let data = UserDefaults.standard.data(forKey: "shortcut." + rawValue),
                let s = try? JSONDecoder().decode(Shortcut.self, from: data)
            else { return defaultShortcut }
            return s
        }
        nonmutating set {
            UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "shortcut." + rawValue)
        }
    }
}

/// Global hotkeys through Carbon's `RegisterEventHotKey`, which needs no permission.
final class Hotkeys {
    static let shared = Hotkeys()

    private var handlers: [UInt32: () -> Void] = [:]
    private var refs: [String: [EventHotKeyRef]] = [:]
    private var nextID: UInt32 = 1

    private init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ in
                var id = EventHotKeyID()
                GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                    MemoryLayout<EventHotKeyID>.size, nil, &id)
                let number = id.id
                MainActor.assumeIsolated { Hotkeys.shared.fire(number, via: "hotkey") }
                return noErr
            }, 1, &spec, nil, nil)
    }

    /// One press can arrive twice (the event tap and the Carbon hotkey): handle it once.
    private var lastFired: [UInt32: Date] = [:]

    fileprivate func fire(_ id: UInt32, via source: String) {
        Log.app.info("shortcut \(id) pressed (\(source, privacy: .public))")
        if let last = lastFired[id], Date().timeIntervalSince(last) < 0.4 { return }
        lastFired[id] = Date()
        handlers[id]?()
    }

    // MARK: Event tap
    //
    // Carbon hotkeys are matched by the system, which some input paths bypass (remote-control and
    // screen-sharing apps that inject keys). An active event tap sees every key press, catches the
    // app's own shortcuts and keeps them from reaching the app in front. Needs Accessibility.
    private var tap: CFMachPort?
    private var tapped: [(shortcut: Shortcut, id: UInt32)] = []
    private var tappedAsk: [(shortcut: Shortcut, id: UInt32)] = []  // Return, Esc, 1-3 while the capsule asks

    func startTap() {
        guard tap == nil, AXIsProcessTrusted() else { return }
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                eventsOfInterest: mask, callback: { _, type, event, _ in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                MainActor.assumeIsolated { if let tap = Hotkeys.shared.tap { CGEvent.tapEnable(tap: tap, enable: true) } }
                return Unmanaged.passUnretained(event)
            }
            let consumed = MainActor.assumeIsolated { Hotkeys.shared.handleTapped(event) }
            return consumed ? nil : Unmanaged.passUnretained(event)
        }, userInfo: nil)
        guard let tap, let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            Log.app.error("event tap unavailable")
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        Log.app.info("event tap on")
    }

    private func handleTapped(_ event: CGEvent) -> Bool {
        let flags = event.flags
        var m: UInt32 = 0
        if flags.contains(.maskControl) { m |= UInt32(controlKey) }
        if flags.contains(.maskAlternate) { m |= UInt32(optionKey) }
        if flags.contains(.maskShift) { m |= UInt32(shiftKey) }
        if flags.contains(.maskCommand) { m |= UInt32(cmdKey) }
        let code = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
        if let match = tappedAsk.first(where: { $0.shortcut == Shortcut(Int(code), Int(m)) }) {
            fire(match.id, via: "event tap")
            return true
        }
        let strong = [controlKey, optionKey, cmdKey].filter { m & UInt32($0) != 0 }.count
        guard strong >= 2 else { return false }  // ordinary typing is never looked at or logged
        let sender = event.getIntegerValueField(.eventSourceUnixProcessID)
        let pressed = Shortcut(Int(code), Int(m))
        Log.app.info("keys \(pressed.display, privacy: .public) (code \(code), from pid \(sender))")
        guard let match = tapped.first(where: { $0.shortcut == pressed }) else { return false }
        fire(match.id, via: "event tap")
        return true
    }

    /// Shortcuts of the "actions" group that macOS refused to register (another app holds them).
    private(set) var failed: [Shortcut] = []

    /// Registers `shortcuts` as one named group, replacing the group's earlier keys.
    func set(_ group: String, _ shortcuts: [(Shortcut, () -> Void)]) {
        for ref in refs[group] ?? [] { UnregisterEventHotKey(ref) }
        var failures: [Shortcut] = []
        var newTapped: [(shortcut: Shortcut, id: UInt32)] = []
        refs[group] = shortcuts.compactMap { shortcut, handler in
            let id = nextID
            nextID += 1
            var ref: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(signature: OSType(0x4246_4C54), id: id)  // "BFLT"
            handlers[id] = handler
            if group == "actions" || group == "ask" { newTapped.append((shortcut, id)) }
            let status = RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
            guard status == noErr, let ref else {
                Log.app.error("couldn't register \(shortcut.display, privacy: .public) for \(group, privacy: .public): \(status)")
                failures.append(shortcut)
                return nil
            }
            return ref
        }
        if group == "ask" { tappedAsk = newTapped }
        if group == "actions" {
            tapped = newTapped
            startTap()
            failed = tap == nil ? failures : []  // with the tap on, a shortcut held elsewhere still works
            if failures.isEmpty, !shortcuts.isEmpty { Log.app.info("shortcuts registered") }
            NotificationCenter.default.post(name: .hotkeysRegistered, object: nil)
        }
    }

    func clear(_ group: String) { set(group, []) }
}

/// A button that shows a shortcut and records a new one when clicked.
struct ShortcutRecorder: View {
    let action: HotkeyAction
    var onChange: () -> Void
    @State private var recording = false
    @State private var monitor: Any?
    @State private var resign: Any?
    @State private var shown: Shortcut

    init(action: HotkeyAction, onChange: @escaping () -> Void) {
        self.action = action
        self.onChange = onChange
        _shown = State(initialValue: action.shortcut)
    }

    var body: some View {
        Button(action: toggle) {
            Text(recording ? "Type a shortcut" : shown.display)
                .kerning(recording ? 0 : 1)
                .foregroundStyle(recording ? .secondary : .primary)
                .frame(minWidth: 96)
        }
        .onDisappear(perform: stop)
        .onReceive(NotificationCenter.default.publisher(for: .shortcutsChanged)) { _ in shown = action.shortcut }
    }

    private func toggle() {
        if recording { return stop() }
        recording = true
        Hotkeys.shared.clear("actions")  // so an existing shortcut can be typed again
        // Leaving Bitfluent mid-recording must not leave the shortcuts unregistered.
        resign = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { stop() }
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == UInt16(kVK_Escape) {
                stop()
            } else if let shortcut = Shortcut(event: event) {
                action.shortcut = shortcut
                shown = shortcut
                stop()
            } else {
                NSSound.beep()
            }
            return nil
        }
    }

    private func stop() {
        guard recording else { return }
        recording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let resign { NotificationCenter.default.removeObserver(resign) }
        resign = nil
        onChange()
    }
}

extension Notification.Name {
    static let shortcutsChanged = Notification.Name("shortcutsChanged")
    static let hotkeysRegistered = Notification.Name("hotkeysRegistered")
}

import os

enum Log {
    static let app = Logger(subsystem: "io.github.citizeneldon.Bitfluent", category: "app")
}
