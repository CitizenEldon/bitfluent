import AppKit
import Observation

enum Providers {
    static let builtIn = ["google", "openai", "anthropic"]

    static func name(_ id: String, custom: String? = nil) -> String {
        switch id {
        case "google": "Google"
        case "openai": "OpenAI"
        case "anthropic": "Anthropic"
        case "xai": "xAI"
        case "zai": "Z.ai"
        case "deepseek": "DeepSeek"
        case "minimax": "MiniMax"
        case "custom": custom ?? "Custom"
        default: id.prefix(1).uppercased() + id.dropFirst()
        }
    }

    /// "an Anthropic", "a Google".
    static func withArticle(_ name: String) -> String {
        ("AEIOU".contains(name.prefix(1)) ? "an " : "a ") + name
    }

    static func keyPage(_ id: String) -> URL? {
        switch id {
        case "google": URL(string: "https://aistudio.google.com/apikey")
        case "openai": URL(string: "https://platform.openai.com/api-keys")
        case "anthropic": URL(string: "https://platform.claude.com/settings/keys")
        default: nil
        }
    }

    static func advice(_ id: String) -> String {
        switch id {
        case "google": "Use a Google project with billing on. On the free tier, Google may use your prompts to improve its products."
        case "openai": "Create the key in a project of its own and give that project a monthly budget."
        default: "Create the key in a workspace of its own and give that workspace a monthly spend limit."
        }
    }
}

/// An app, terminal agent or web chat in Settings › Apps.
struct AppEntry: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case app, terminal, web }

    var id: String  // bundle id, "terminal:<agent>" or "web:<host>"
    var name: String
    var kind: Kind
    var builtIn = false
    var readsPicker: Bool?
    var outcome: Replace.Outcome?  // how the rewrite last went in; nil until one has
    var tested: Date?

    var summary: String? {
        guard let readsPicker, let outcome else { return nil }
        let model = readsPicker ? "Reads the model picker." : "Asks which model."
        if kind == .terminal { return "\(model) Pastes over a one-line prompt and copies a longer one." }
        switch outcome {
        case .replaced: return "\(model) Replaces your text in place."
        case .pasted: return "\(model) Pastes the rewrite over your text."
        case .failed: return "\(model) Couldn't replace your text. Paste the rewrite with \(HotkeyAction.pasteLast.shortcut.display)."
        }
    }
}

/// The Apps list: what ships as tested, updated with what happened on this Mac (kept in UserDefaults).
@Observable
final class AppCatalog {
    static let shared = AppCatalog()
    static let agentNames = [
        "claude": "Claude Code", "codex": "Codex", "agy": "Antigravity CLI", "gemini": "Gemini CLI", "grok": "Grok Build",
        "muse": "Muse Code", "opencode": "OpenCode", "qwen": "Qwen Code", "hermes": "Hermes",
    ]

    private static let shipped = [
        AppEntry(id: "com.anthropic.claudefordesktop", name: "Claude", kind: .app, builtIn: true, readsPicker: true, outcome: .replaced),
        AppEntry(id: "com.openai.codex", name: "ChatGPT", kind: .app, builtIn: true, readsPicker: true, outcome: .replaced),
        AppEntry(id: "com.google.antigravity", name: "Antigravity", kind: .app),
        AppEntry(id: "com.todesktop.230313mzl4w4u92", name: "Grok Build", kind: .app),
        AppEntry(id: "com.anysphere.sand", name: "Grok Bot", kind: .app),
        AppEntry(id: "terminal:claude", name: "Claude Code", kind: .terminal),
        AppEntry(id: "terminal:codex", name: "Codex", kind: .terminal),
        AppEntry(id: "web:gemini.google.com", name: "gemini.google.com", kind: .web),
        AppEntry(id: "web:grok.com", name: "grok.com", kind: .web),
    ]

    private(set) var entries: [AppEntry] = []

    private init() {
        let stored = UserDefaults.standard.data(forKey: "apps").flatMap { try? JSONDecoder().decode([AppEntry].self, from: $0) } ?? []
        entries = Self.shipped.map { shipped in
            guard var seen = stored.first(where: { $0.id == shipped.id }), seen.outcome != nil else { return shipped }
            seen.builtIn = shipped.builtIn
            seen.name = shipped.name
            return seen
        }
        entries += stored.filter { entry in !Self.shipped.contains { $0.id == entry.id } }
    }

    static func key(for surface: Surface) -> String {
        if !surface.terminalProcess.isEmpty { return "terminal:" + surface.terminalProcess }
        if let host = URLComponents(string: surface.url.contains("://") ? surface.url : "https://" + surface.url)?.host, !surface.url.isEmpty {
            return "web:" + (host.hasPrefix("www.") ? String(host.dropFirst(4)) : host)
        }
        return surface.bundleId
    }

    static func displayName(bundleID: String, fallback: String) -> String {
        shipped.first { $0.id == bundleID }?.name ?? (bundleID == "com.openai.chat" ? "ChatGPT" : fallback)
    }

    /// Records what just happened in the place `surface` describes: whether the model was read
    /// and how the text went in. The latest result replaces the one before, built-in rows included.
    @discardableResult
    func record(surface: Surface, appName: String, readsPicker: Bool, outcome: Replace.Outcome) -> AppEntry? {
        let id = Self.key(for: surface)
        guard !id.isEmpty else { return nil }
        let kind: AppEntry.Kind = id.hasPrefix("terminal:") ? .terminal : id.hasPrefix("web:") ? .web : .app
        let name = kind == .terminal ? Self.agentNames[surface.terminalProcess] ?? surface.terminalProcess
            : kind == .web ? String(id.dropFirst(4)) : appName
        var entry = AppEntry(id: id, name: name, kind: kind, readsPicker: readsPicker, outcome: outcome, tested: Date())
        if let index = entries.firstIndex(where: { $0.id == id }) {
            entry.builtIn = entries[index].builtIn
            entry.name = entries[index].name
            entries[index] = entry
        } else {
            entries.append(entry)
        }
        UserDefaults.standard.set(try? JSONEncoder().encode(entries.filter { $0.tested != nil }), forKey: "apps")
        return entry
    }
}

/// Settings › Apps › Test: waits for the user to click into the app's text box, then checks what
/// Bitfluent can read there and whether it can replace the text. Nothing is sent to a model.
@Observable
final class AppTester {
    private(set) var waitingFor: String?
    var report: String?  // the outcome, shown when Bitfluent comes back
    private var task: Task<Void, Never>?

    func start(_ entry: AppEntry?, engine: Engine) {
        let name = entry?.name ?? "the app you want to test"
        waitingFor = name
        if let entry, entry.kind == .app {
            if let running = NSRunningApplication.runningApplications(withBundleIdentifier: entry.id).first {
                running.activate()
            } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: entry.id) {
                NSWorkspace.shared.openApplication(at: url, configuration: .init())
            }
        }
        task = Task {
            var result: AppEntry?
            for _ in 0..<120 where result == nil {
                try? await Task.sleep(for: .milliseconds(500))
                if Task.isCancelled { return }
                result = await check(expecting: entry?.id, engine: engine)
            }
            waitingFor = nil
            report = result.map { "\($0.name): \($0.summary ?? "")" } ?? "No text box in \(name) came into focus, so nothing was tested."
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first { $0.isVisible && $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
        }
    }

    func cancel() {
        task?.cancel()
        waitingFor = nil
    }

    private func check(expecting id: String?, engine: Engine) async -> AppEntry? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else { return nil }
        Access.enableElectron(app)
        let bundleID = app.bundleIdentifier ?? ""
        let isTerminal = SurfaceDetector.terminals[bundleID] != nil
        guard let element = Access.focusedElement(of: app),
            isTerminal || ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"].contains(element.role)
        else { return nil }
        let window = Access.focusedWindow(of: app)
        let name = AppCatalog.displayName(bundleID: bundleID, fallback: app.localizedName ?? bundleID)
        let surface = await SurfaceDetector.detect(bundleID: bundleID, name: name, pid: app.processIdentifier, window: window, composer: element)
        if let id, AppCatalog.key(for: surface) != id { return nil }

        let context = isTerminal ? Access.Context() : await Task.detached { Access.readContext(window: window, composer: element) }.value
        let request = Engine.RewriteRequest(text: "", surface: surface, modelLabel: await context.pickerLabel(pid: app.processIdentifier), context: "")
        let known = (try? await engine.target(request))?.known == true

        var outcome = Replace.Outcome.pasted  // terminals: nothing to write through Accessibility
        if !isTerminal {
            // Write a test line over whatever is in the box, check it arrived, then put the box back.
            let original = element.value ?? ""
            let probe = "Bitfluent test"
            let all = { (text: String) in NSRange(location: 0, length: (text as NSString).length) }
            outcome = element.canSet(kAXValueAttribute) || !original.isEmpty
                ? await Replace.write(probe, over: all(original), of: original, in: element, app: app) : .failed
            if outcome != .failed { _ = await Replace.write(original, over: all(probe), of: probe, in: element, app: app) }
        }
        return AppCatalog.shared.record(surface: surface, appName: name, readsPicker: known, outcome: outcome)
    }
}
