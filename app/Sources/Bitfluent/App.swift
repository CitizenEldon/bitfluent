import AppKit
import ApplicationServices
import Observation
import SwiftUI

@main
enum Main {
    static func main() {
        let arguments = CommandLine.arguments
        if let flag = arguments.firstIndex(of: "--render-icon"), arguments.count > flag + 1 {
            do { try Mark.writeIconset(to: URL(fileURLWithPath: arguments[flag + 1])) } catch { exit(1) }
            exit(0)
        }
        // Diagnostics: the model label the reader takes from an app's front window (reads only).
        // open -n -W --stdout /path/out.txt -a Bitfluent --args --read-picker com.anthropic.claudefordesktop
        if let flag = arguments.firstIndex(of: "--read-picker"), arguments.count > flag + 1,
            let target = NSRunningApplication.runningApplications(withBundleIdentifier: arguments[flag + 1]).first {
            Access.enableElectron(target)
            let window = Access.focusedWindow(of: target)
            let composer = AX.app(target.processIdentifier).element(kAXFocusedUIElementAttribute)
            let context = Access.readContext(window: window, composer: composer)
            print("window: \(window?.string(kAXTitleAttribute) ?? "none")")
            print("label: \(context.label ?? "none")")
            print("pickerFrame: \(context.pickerFrame.map { "\($0)" } ?? "none")")
            exit(0)
        }
        if let flag = arguments.firstIndex(of: "--picker-label"), arguments.count > flag + 1 {
            print("label: \(Access.pickerLabel(arguments[flag + 1]) ?? "none (rejected)")")
            exit(0)
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

/// What the window shows and which pane is selected. Shared with the menu and the capsule.
@Observable
final class WindowModel {
    var pane: Pane = .history {
        didSet { if pane.isSetting { UserDefaults.standard.set(pane.rawValue, forKey: "lastSettingsPane") } }
    }
    var addKeyFor: String?  // opens the add-key sheet in API Keys
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    let engine = Engine()
    let windowModel = WindowModel()
    private(set) lazy var rewriter = Rewriter(engine: engine)

    private var statusItem: NSStatusItem!
    private let alertDot = CALayer()
    private var pulse: Timer?
    private var mainWindow: NSWindow?
    private var firstRunWindow: NSWindow?
    private var rejectedProvider: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = mainMenu()
        setUpStatusItem()
        engine.start()

        rewriter.busyChanged = { [weak self] in self?.setBusy($0) }
        rewriter.openPane = { [weak self] in self?.show($0) }
        rewriter.keyRejected = { [weak self] provider in
            self?.rejectedProvider = provider
            self?.updateAlertDot()
        }
        registerShortcuts()
        NotificationCenter.default.addObserver(forName: .shortcutsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.registerShortcuts() }
        }
        NotificationCenter.default.addObserver(forName: .hotkeysRegistered, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateAlertDot() }
        }
        updateAlertDot()

        // Electron apps build their Accessibility tree only when asked: ask as they launch or come forward.
        for app in NSWorkspace.shared.runningApplications { Access.enableElectron(app) }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didActivateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { note in
                if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { Access.enableElectron(app) }
            }
        }
        watchEngine()
        #if DEBUG
        if preview() { return }
        #endif
        if !UserDefaults.standard.bool(forKey: "firstRunDone") { showFirstRun() }
    }

    #if DEBUG
    /// Development only: BITFLUENT_PREVIEW=pane:keys | firstrun:2 | capsule:ask opens one state to look at.
    private func preview() -> Bool {
        let environment = ProcessInfo.processInfo.environment
        if environment["BITFLUENT_APPEARANCE"] == "dark" { NSApp.appearance = NSAppearance(named: .darkAqua) }
        guard let parts = environment["BITFLUENT_PREVIEW"]?.split(separator: ":").map(String.init), parts.count == 2 else { return false }
        switch parts[0] {
        case "pane":
            if parts[1] == "table" || parts[1] == "list" { UserDefaults.standard.set(parts[1] == "table", forKey: "historyAsTable") }
            show(Pane(rawValue: parts[1]) ?? .history)
        case "sheet":
            show(.keys)
            windowModel.addKeyFor = parts[1]
        case "firstrun":
            firstRunStart = Int(parts[1]) ?? 0
            showFirstRun()
        case "tryit":  // opens the Try it page and presses the rewrite shortcut for you
            firstRunStart = 4
            showFirstRun()
            Task {
                try? await Task.sleep(for: .seconds(2))
                rewriter.rewrite(force: true)
            }
        case "capsule":
            let frame = NSScreen.main?.visibleFrame ?? .zero
            let anchor = CGRect(x: frame.midX - 300, y: frame.minY + 60, width: 600, height: 80)
            let act = { (title: String) in CapsuleContent.Action(title: title) {} }
            let contents: [String: CapsuleContent] = [
                "busy": .init(icon: .busy, text: "Rewriting prompt", started: Date().addingTimeInterval(-3), usual: 6),
                "done": .init(icon: .done, text: "Prompt rewritten", actions: [act("Undo")]),
                "ask": .init(icon: .question, text: "Which model is this for?", choices: [
                    .init(title: "GPT-6.2 Sol"), .init(title: "GPT-6 Pro"), .init(title: "Other", menu: [act("GPT-6.1 Terra")]),
                ]),
                "error": .init(icon: .error, text: "No answer after 90s. Your text is unchanged.", actions: [act("Retry")]),
                "detailed-busy": .init(icon: .busy, text: "Rewriting prompt for Claude Opus 5.5", detail: "Rewriter: Gemini 4 Neon, low effort", started: Date().addingTimeInterval(-3), usual: 6),
                "detailed-done": .init(icon: .done, text: "Prompt rewritten for Claude Opus 5.5", detail: "Gemini 4 Neon · 6.2s · $0.04 · 61 → 51 words", actions: [act("Undo")]),
                "guess": .init(icon: .question, text: "Couldn't read the model. Targeted GPT-6.2 Sol.", actions: [act("Change"), act("Undo")]),
                "edited": .init(icon: .warning, text: "You edited the text while it was being rewritten, so it wasn't replaced", actions: [act("Copy Rewrite")]),
                "restored": .init(icon: .restored, text: "Original restored"),
                "copied": .init(icon: .copied, text: "Copied for Claude Code. Clear the line, then paste."),
            ]
            rewriter.capsule.show(contents[parts[1]] ?? contents["busy"]!, anchor: anchor)
            if parts[1].contains("busy") { setBusy(true) }
        default: return false
        }
        // BITFLUENT_SNAPSHOT=/path.png draws the window to a file after a few seconds, then quits.
        if let path = environment["BITFLUENT_SNAPSHOT"] {
            Task {
                try? await Task.sleep(for: .seconds(6))
                if let view = (NSApp.windows.first { $0.contentView != nil && $0.frame.width > 300 })?.contentView,
                    let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
                exit(0)
            }
        }
        return true
    }
    #endif
    private var firstRunStart = 0

    func applicationWillTerminate(_ notification: Notification) { engine.stop() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { show(windowModel.pane) }
        return true
    }

    private func registerShortcuts() {
        Hotkeys.shared.set("actions", [
            (HotkeyAction.rewrite.shortcut, { [rewriter] in rewriter.rewrite() }),
            (HotkeyAction.restore.shortcut, { [rewriter] in rewriter.restore() }),
            (HotkeyAction.pasteLast.shortcut, { [rewriter] in rewriter.pasteLast() }),
        ])
    }

    // MARK: Menu bar

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = Mark.menuBarImage()
        statusItem.button?.setAccessibilityLabel("Bitfluent")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        alertDot.backgroundColor = NSColor.systemOrange.cgColor
        alertDot.cornerRadius = 3
        alertDot.isHidden = true
        statusItem.button?.wantsLayer = true
        statusItem.button?.layer?.addSublayer(alertDot)
    }

    /// What needs the user, if anything: one line and the action that deals with it.
    private var attention: (message: String, action: String?, run: () -> Void)? {
        if let taken = Hotkeys.shared.failed.first {
            return ("\(taken.display) is taken by another app", "Choose Another Shortcut…", { [weak self] in self?.show(.shortcuts) })
        }
        if let failure = engine.failure, engine.port == nil { return (failure, nil, {}) }
        if let rejectedProvider {
            return ("\(Providers.name(rejectedProvider)) rejected the API key", "Open API Keys…", { [weak self] in self?.show(.keys) })
        }
        if engine.health != nil, engine.providersWithKeys.isEmpty {
            return ("No API key yet", "Open API Keys…", { [weak self] in self?.show(.keys) })
        }
        if !AXIsProcessTrusted() {
            return ("Bitfluent needs Accessibility access", "Open Privacy Settings…", { Permissions.openAccessibilitySettings() })
        }
        return nil
    }

    private func updateAlertDot() {
        guard let button = statusItem.button else { return }
        let glyph = CGRect(x: button.bounds.midX - 9, y: button.bounds.midY - 9, width: 18, height: 18)
        alertDot.frame = CGRect(x: glyph.maxX - 3, y: button.isFlipped ? glyph.minY - 1 : glyph.maxY - 5, width: 6, height: 6)
        alertDot.isHidden = attention == nil
    }

    /// Keeps the alert dot current as the engine's state changes.
    private func watchEngine() {
        withObservationTracking {
            _ = (engine.failure, engine.port, engine.health)
        } onChange: { [weak self] in
            Task { @MainActor in
                if self?.engine.providersWithKeys.isEmpty == false { self?.rejectedProvider = nil }
                self?.watchEngine()
            }
        }
        updateAlertDot()
    }

    private func setBusy(_ busy: Bool) {
        pulse?.invalidate()
        pulse = nil
        statusItem.button?.image = Mark.menuBarImage()
        guard busy, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let started = Date()
        pulse = Timer.scheduledTimer(withTimeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                let phase = Date().timeIntervalSince(started) / 1.1 * .pi
                self?.statusItem.button?.image = Mark.menuBarImage(waveAlpha: 0.675 + 0.325 * cos(phase))
            }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        updateAlertDot()
        menu.removeAllItems()
        menu.addItem(item("About Bitfluent") {
            NSApp.activate(ignoringOtherApps: true)
            NSApp.orderFrontStandardAboutPanel(nil)
        })
        menu.addItem(.separator())
        if let attention {
            let line = NSMenuItem(title: attention.message, action: nil, keyEquivalent: "")
            line.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(paletteColors: [.systemOrange]))
            line.isEnabled = false
            menu.addItem(line)
            if let title = attention.action { menu.addItem(item(title, attention.run)) }
            menu.addItem(.separator())
        }
        menu.addItem(item("History") { [weak self] in self?.show(.history) })
        menu.addItem(item("Settings…", key: ",") { [weak self] in self?.showSettings() })
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Bitfluent", action: #selector(NSApplication.terminate), keyEquivalent: "q"))
    }

    private func item(_ title: String, key: String = "", _ run: @escaping () -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(MenuAction.fire), keyEquivalent: key)
        let target = MenuAction(run)
        item.target = target
        item.representedObject = target  // keeps the target alive
        return item
    }

    private func mainMenu() -> NSMenu {
        let main = NSMenu()
        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            let holder = NSMenuItem()
            holder.submenu = menu
            main.addItem(holder)
            if title == "Window" { NSApp.windowsMenu = menu }
        }
        submenu("Bitfluent", [
            NSMenuItem(title: "About Bitfluent", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""),
            .separator(),
            item("Settings…", key: ",") { [weak self] in self?.showSettings() },
            .separator(),
            NSMenuItem(title: "Hide Bitfluent", action: #selector(NSApplication.hide), keyEquivalent: "h"),
            NSMenuItem(title: "Quit Bitfluent", action: #selector(NSApplication.terminate), keyEquivalent: "q"),
        ])
        submenu("Edit", [
            NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"),
            NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z"),
            .separator(),
            NSMenuItem(title: "Cut", action: #selector(NSText.cut), keyEquivalent: "x"),
            NSMenuItem(title: "Copy", action: #selector(NSText.copy), keyEquivalent: "c"),
            NSMenuItem(title: "Paste", action: #selector(NSText.paste), keyEquivalent: "v"),
            NSMenuItem(title: "Select All", action: #selector(NSText.selectAll), keyEquivalent: "a"),
        ])
        submenu("Window", [
            NSMenuItem(title: "Close", action: #selector(NSWindow.performClose), keyEquivalent: "w"),
            NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize), keyEquivalent: "m"),
        ])
        return main
    }

    // MARK: Windows

    func showSettings() {
        let last = UserDefaults.standard.string(forKey: "lastSettingsPane").flatMap(Pane.init) ?? .general
        show(last)
    }

    func show(_ pane: Pane) {
        windowModel.pane = pane
        if mainWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            let content = NSHostingController(rootView: MainView(model: windowModel, engine: engine))
            content.sizingOptions = []
            window.contentViewController = content
            window.setContentSize(NSSize(width: 1000, height: 640))
            window.contentMinSize = NSSize(width: 860, height: 520)
            window.toolbarStyle = .unified
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            window.setFrameAutosaveName("Main")
            mainWindow = window
        }
        present(mainWindow)
    }

    func showFirstRun() {
        if firstRunWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 600, height: 480),
                styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isOpaque = true
            window.backgroundColor = .windowBackgroundColor
            window.title = "Welcome to Bitfluent"
            let content = NSHostingController(
                rootView: FirstRunView(engine: engine, rewriter: rewriter, start: firstRunStart) { [weak self] in
                    UserDefaults.standard.set(true, forKey: "firstRunDone")
                    self?.firstRunWindow?.close()
                })
            content.sizingOptions = []
            window.contentViewController = content
            window.setContentSize(NSSize(width: 600, height: 480))
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            firstRunWindow = window
        }
        present(firstRunWindow)
    }

    /// A Dock-less app's windows open behind other apps: take a Dock icon while one is open.
    private func present(_ window: NSWindow?) {
        NSApp.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? NSWindow
        if closing === firstRunWindow {
            firstRunWindow = nil
            rewriter.tryIt = nil
        }
        let others = [mainWindow, firstRunWindow].compactMap { $0 }.filter { $0 !== closing && $0.isVisible }
        if others.isEmpty { NSApp.setActivationPolicy(.accessory) }
    }
}

enum Pane: String, CaseIterable, Identifiable {
    case history, stats, general, rewriter, apps, shortcuts, keys, guidance

    var id: String { rawValue }
    var isSetting: Bool { self != .history && self != .stats }

    var title: String {
        switch self {
        case .keys: "API Keys"
        default: rawValue.prefix(1).uppercased() + rawValue.dropFirst()
        }
    }

    var symbol: String {
        switch self {
        case .history: "clock.arrow.circlepath"
        case .stats: "chart.bar"
        case .general: "gearshape"
        case .rewriter: "pencil.line"
        case .apps: "app.badge.checkmark"
        case .shortcuts: "keyboard"
        case .keys: "key"
        case .guidance: "books.vertical"
        }
    }
}
