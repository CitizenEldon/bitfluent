import AppKit

/// Works out where the prompt is being typed: chat app and mode, browser URL, or terminal agent (SPEC §2).
nonisolated enum SurfaceDetector {
    enum Browser { case safari, chromium, firefox }
    enum Terminal { case terminal, iterm, ghostty, other }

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
        "com.mitchellh.ghostty": .ghostty,
        "dev.warp.Warp-Stable": .other,
        "net.kovidgoyal.kitty": .other,
        "com.github.wez.wezterm": .other,
    ]
    /// Terminal coding agents by process name, with the names shown for them.
    static let agentNames = [
        "claude": "Claude Code", "codex": "Codex", "agy": "Antigravity CLI", "gemini": "Gemini CLI", "grok": "Grok Build",
        "muse": "Muse Code", "opencode": "OpenCode", "qwen": "Qwen Code", "hermes": "Hermes",
    ]
    static let agents = Set(agentNames.keys)

    /// The agent a process command line runs: its program's name, or for a script run by an
    /// interpreter (`node /opt/homebrew/bin/qwen`), the script's name.
    static func agentName(_ commandLine: Substring) -> String? {
        let words = commandLine.split(separator: " ").prefix(2).map { String($0.split(separator: "/").last ?? "") }
        guard let program = words.first else { return nil }
        if agents.contains(program) { return program }
        if ["node", "bun", "python3", "python", "deno"].contains(program), words.count > 1, agents.contains(words[1]) { return words[1] }
        if program == "ssh" {  // an agent run on another machine (the hermes wrapper execs ssh … /path/to/hermes)
            return commandLine.split(separator: " ").lazy.map { String($0.split(separator: "/").last ?? "") }.last(where: agents.contains)
        }
        return nil
    }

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

    static func applescript(_ source: String) async -> String? {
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
        let out = await run("/bin/ps", ["-t", tty.replacingOccurrences(of: "/dev/", with: ""), "-o", "args="])
        return (out ?? "").split(separator: "\n").lazy.compactMap { agentName($0.drop { $0 == " " }) }.first
    }

    private static func agent(_ terminal: Terminal, pid: pid_t, window: AX?) async -> String? {
        var tty: String?
        switch terminal {
        case .terminal: tty = await applescript("tell application \"Terminal\" to return tty of selected tab of front window")
        case .iterm: tty = await applescript("tell application \"iTerm2\" to return tty of current session of current window")
        case .ghostty: tty = await applescript("tell application id \"com.mitchellh.ghostty\" to return tty of focused terminal of selected tab of front window")
        case .other: break
        }
        if let found = await agent(onTTY: tty) { return found }
        // No per-tab TTY (older Ghostty and others): look at the window title, then at the app's children.
        let title = (window?.string(kAXTitleAttribute) ?? "").lowercased()
        if let named = agents.sorted().first(where: title.contains) { return named }
        var children: [String: [String]] = [:]
        var names: [String: String] = [:]
        for line in (await run("/bin/ps", ["-A", "-o", "ppid=,pid=,args="]) ?? "").split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3 else { continue }
            children[String(fields[0]), default: []].append(String(fields[1]))
            names[String(fields[1])] = agentName(fields[2])
        }
        var seen: Set<String> = []
        func walk(_ pid: String, _ depth: Int) {
            guard depth <= 6 else { return }
            for child in children[pid] ?? [] {
                if let name = names[child] { seen.insert(name) }
                walk(child, depth + 1)
            }
        }
        walk(String(pid), 0)
        return seen.count == 1 ? seen.first : nil
    }
}
