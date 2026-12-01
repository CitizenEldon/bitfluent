import AppKit

/// Works out where the prompt is being typed: chat app and mode, browser URL, or terminal agent (SPEC §2).
nonisolated enum SurfaceDetector {
    enum Browser { case safari, chromium, firefox }
    enum Terminal { case terminal, iterm, other }

    static let browsers: [String: Browser] = [
        "com.apple.Safari": .safari,
        "com.google.Chrome": .chromium,
        "com.brave.Browser": .chromium,
        "com.microsoft.edgemac": .chromium,
        "com.vivaldi.Vivaldi": .chromium,
        "company.thebrowser.Browser": .chromium,  // Arc
        "org.mozilla.firefox": .firefox,
    ]
    static let terminals: [String: Terminal] = [
        "com.apple.Terminal": .terminal,
        "com.googlecode.iterm2": .iterm,
        "com.mitchellh.ghostty": .other,
        "dev.warp.Warp-Stable": .other,
        "net.kovidgoyal.kitty": .other,
        "com.github.wez.wezterm": .other,
    ]
    static let agents: Set = ["claude", "codex", "agy", "gemini", "grok", "muse"]

    static func detect(bundleID: String, name: String, pid: pid_t, window: AX?, composer: AX?) async -> Surface {
        var surface = Surface(bundleId: bundleID, appName: name)
        if Access.chatApps.contains(bundleID) {
            surface.appMode = Access.appMode(window: window, composer: composer, bundleID: bundleID)
        } else if let browser = browsers[bundleID] {
            surface.url = await url(browser, bundleID: bundleID, window: window) ?? ""
        } else if let terminal = terminals[bundleID] {
            surface.terminalProcess = await agent(terminal, pid: pid, window: window) ?? ""
        }
        return surface
    }

    /// Runs a tool and returns its output, or nil if it fails or takes longer than `timeout`.
    static func run(_ tool: String, _ arguments: [String], timeout: Double = 2) async -> String? {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if process.isRunning { process.terminate() } }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }.value
    }

    private static func applescript(_ source: String) async -> String? {
        await run("/usr/bin/osascript", ["-e", source])
    }

    private static func url(_ browser: Browser, bundleID: String, window: AX?) async -> String? {
        // Safari and Chromium browsers expose the page's address on the window; no permission needed.
        if let document = window?.string(kAXDocumentAttribute), document.hasPrefix("http") { return document }
        switch browser {
        case .safari:
            return await applescript("tell application id \"\(bundleID)\" to return URL of front document")
        case .chromium:
            return await applescript("tell application id \"\(bundleID)\" to return URL of active tab of front window")
        case .firefox:
            if let address = Access.addressBarValue(window: window) { return address }
            let title = (window?.string(kAXTitleAttribute) ?? "").lowercased()
            if title.contains("claude") { return "https://claude.ai/" }
            if title.contains("chatgpt") { return "https://chatgpt.com/" }
            if title.contains("gemini") { return "https://gemini.google.com/" }
            return nil
        }
    }

    private static func agent(onTTY tty: String?) async -> String? {
        guard let tty, !tty.isEmpty else { return nil }
        let out = await run("/bin/ps", ["-t", tty.replacingOccurrences(of: "/dev/", with: ""), "-o", "comm="])
        return (out ?? "").split(separator: "\n").lazy
            .compactMap { $0.split(separator: "/").last.map { $0.trimmingCharacters(in: .whitespaces) } }
            .first(where: agents.contains)
    }

    private static func agent(_ terminal: Terminal, pid: pid_t, window: AX?) async -> String? {
        var tty: String?
        switch terminal {
        case .terminal: tty = await applescript("tell application \"Terminal\" to return tty of selected tab of front window")
        case .iterm: tty = await applescript("tell application \"iTerm2\" to return tty of current session of current window")
        case .other: break
        }
        if let found = await agent(onTTY: tty) { return found }
        // No per-tab TTY (Ghostty and others): look at the window title, then at the app's children.
        let title = (window?.string(kAXTitleAttribute) ?? "").lowercased()
        if let named = agents.sorted().first(where: title.contains) { return named }
        var children: [String: [String]] = [:]
        var names: [String: String] = [:]
        for line in (await run("/bin/ps", ["-A", "-o", "ppid=,pid=,comm="]) ?? "").split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3 else { continue }
            children[String(fields[0]), default: []].append(String(fields[1]))
            names[String(fields[1])] = fields[2].split(separator: "/").last.map { $0.trimmingCharacters(in: .whitespaces) }
        }
        var seen: Set<String> = []
        func walk(_ pid: String, _ depth: Int) {
            guard depth <= 6 else { return }
            for child in children[pid] ?? [] {
                if let name = names[child], agents.contains(name) { seen.insert(name) }
                walk(child, depth + 1)
            }
        }
        walk(String(pid), 0)
        return seen.count == 1 ? seen.first : nil
    }
}
