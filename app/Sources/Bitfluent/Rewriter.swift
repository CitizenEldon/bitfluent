import AppKit
import ApplicationServices
import Carbon.HIToolbox

extension String {
    var isBlank: Bool { !contains { !$0.isWhitespace } }
    /// Runs of whitespace, line breaks included, as single spaces.
    var squeezed: String { split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    var sentence: String { hasSuffix(".") || hasSuffix("!") || hasSuffix("?") ? self : self + "." }
    /// For comparing a text box's contents with what was written to it.
    var settled: String {
        replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum Preferences {
    static var askFirst: Bool {
        UserDefaults.standard.object(forKey: "askBeforeRewriting") as? Bool ?? true
    }
    static var detailedCapsule: Bool { UserDefaults.standard.bool(forKey: "detailedCapsule") }
}

/// The text captured when the shortcut was pressed, and where it came from.
struct Capture {
    var app: NSRunningApplication
    var appName: String
    var element: AX?
    var window: AX?
    var text = ""
    /// The text box's whole text and the part being rewritten, when the box can be written through Accessibility.
    var box: (value: String, range: NSRange)?
    var isTerminal = false
    /// A terminal agent's input line as read from the screen; it's replaced by keystrokes.
    var terminalInput: String?
    /// The terminal's screen, when it was read.
    var screen: String?
}

/// The first-run "Try it" page: a text box inside Bitfluent with a target the user picked.
struct TryIt {
    var text: () -> String
    var setText: (String) -> Void
    var lab: () -> String
    var modelKey: () -> String?
    var frame: () -> CGRect?
    var finished: () -> Void
}

/// Runs the three shortcuts: rewrite, put the original back, paste the last rewrite. Never presses Return.
final class Rewriter {
    let engine: Engine
    let capsule = CapsulePanel()
    var tryIt: TryIt?
    var busyChanged: (Bool) -> Void = { _ in }
    var openPane: (Pane) -> Void = { _ in }
    var keyRejected: (String) -> Void = { _ in }

    private var busy = false { didSet { busyChanged(busy) } }
    private var pendingChoice: CheckedContinuation<Candidate?, Never>?
    private var firstChoice: Candidate?
    private var last: Finished?
    private var readPicker = false  // the model came from the app's picker or the agent's settings, not a guess

    private struct Finished {
        var capture: Capture?  // nil for the Try it page
        var original: String
        var rewrite: String
        var written: String?  // the box's whole text after the rewrite went in
        var request: Engine.RewriteRequest
        var candidates: [Candidate] = []
    }

    private struct Place {
        var anchor: CGRect?
        var window: CGRect?
    }

    private enum Guess { case unreadable, unknownApp }

    init(engine: Engine) { self.engine = engine }

    // MARK: Shortcuts

    /// `force` (development previews) runs the Try it page even when Bitfluent isn't the active app.
    func rewrite(force: Bool = false) {
        if pendingChoice != nil { return choose(firstChoice) }  // the rewrite shortcut accepts the first model
        guard !busy else { return }
        if engine.waitingForKeys {
            return show(.init(icon: .warning, text: "Waiting for Keychain access. Answer the macOS prompt, then try again."),
                        at: place(for: nil), for: 4)
        }
        if let tryIt, NSApp.isActive || force {
            return run { await self.rewriteTryIt(tryIt) }
        }
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else {
            let shortcut = HotkeyAction.rewrite.shortcut
            let hint = "Click in the app with your prompt, then press \(shortcut.display) (\(shortcut.spoken))"
            return show(.init(icon: .warning, text: hint), at: place(for: nil), for: 3)
        }

        guard AXIsProcessTrusted() else {
            let action = CapsuleContent.Action(title: "Open Settings") { Permissions.openAccessibilitySettings() }
            return show(.init(icon: .warning, text: "Bitfluent needs Accessibility access", actions: [action]), at: Place(), for: 6)
        }
        run { await self.rewrite(in: app) }
    }

    func restore() {
        guard !busy else { return }
        run { await self.putOriginalBack() }
    }

    func pasteLast() {
        guard !busy, let last else { return NSSound.beep() }
        run {
            await Clipboard.paste(last.rewrite)
            await self.logReadBack("paste last", expected: last.rewrite)
        }
    }

    /// Logs whether the front text box or terminal input now holds `expected` (lengths and yes/no, not the text),
    /// so a test can check undo and paste from the log alone.
    private func logReadBack(_ action: String, expected: String) async {
        try? await Task.sleep(for: .milliseconds(300))
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        var seen: String?
        if SurfaceDetector.terminals[app.bundleIdentifier ?? ""] != nil {
            seen = await TerminalInput.screen(of: app).flatMap(TerminalInput.input(in:))
        } else {
            seen = Access.focusedElement(of: app)?.value
        }
        let (have, want) = ((seen ?? "").squeezed, expected.squeezed)
        let verdict = seen == nil ? "unreadable" : have == want ? "exactly" : have.contains(want) ? "contains it" : "no"
        Log.app.info("\(action, privacy: .public) read back: \(have.count) chars, expected \(want.count); holds the expected text: \(verdict, privacy: .public)")
    }

    private var current: Task<Void, Never>?
    private var requestID = ""

    /// Stops the rewrite in progress: the request is dropped and the text stays as it is.
    private func cancelRewrite() {
        guard busy else { return }
        if pendingChoice != nil { return choose(nil) }  // Esc while asking: just stop asking
        current?.cancel()
        let id = requestID
        Task { await engine.cancelRewrite(requestID: id) }  // its history row is flagged, left out of History and Stats
        Log.app.info("rewrite cancelled")
        show(.init(icon: .restored, text: "Stopped. Your text is unchanged."), at: capsulePlace ?? Place(), for: 1.5)
    }
    private var capsulePlace: Place?

    private func run(_ work: @escaping () async -> Void) {
        returnCheck?.cancel()
        busy = true
        current = Task {
            await work()
            busy = false
        }
    }

    // MARK: Capture

    private func capture(_ app: NSRunningApplication) async -> Capture? {
        Access.enableElectron(app)
        let bundleID = app.bundleIdentifier ?? ""
        var element = Access.focusedElement(of: app)
        if Access.electronApps.contains(bundleID), element == nil || !Access.textRoles.contains(element?.role ?? "") {
            try? await Task.sleep(for: .milliseconds(400))  // Electron builds its tree when first asked
            element = Access.focusedElement(of: app)
        }
        var capture = Capture(
            app: app, appName: AppCatalog.displayName(bundleID: bundleID, fallback: app.localizedName ?? "the app"),
            element: element, window: Access.focusedWindow(of: app), isTerminal: SurfaceDetector.terminals[bundleID] != nil)
        if capture.isTerminal, let screen = await TerminalInput.screen(of: app), let input = TerminalInput.input(in: screen),
            !input.isBlank
        {
            capture.text = input
            capture.terminalInput = input
            capture.screen = screen
            return capture
        }
        let selected = element?.string(kAXSelectedTextAttribute) ?? ""
        var value = element?.value
        if value == element?.string(kAXPlaceholderValueAttribute) { value = nil }
        let writable = !capture.isTerminal && element?.canSet(kAXValueAttribute) == true
            && element?.string(kAXSubroleAttribute) != (kAXSecureTextFieldSubrole as String)

        if !selected.isBlank {
            capture.text = selected
            if writable, let value {
                let whole = value as NSString
                if let range = element?.selectedRange, NSMaxRange(range) <= whole.length, whole.substring(with: range) == selected {
                    capture.box = (value, range)
                } else {
                    let first = whole.range(of: selected)
                    if first.location != NSNotFound, whole.range(of: selected, options: .backwards) == first {
                        capture.box = (value, first)
                    }
                }
            }
        } else if writable, let value, !value.isBlank {
            capture.text = value
            capture.box = (value, NSRange(location: 0, length: (value as NSString).length))
        } else if let copied = await Clipboard.copySelection(), !copied.isBlank {
            capture.text = copied
        } else if element == nil, Access.chatApps.contains(bundleID) {
            // A chat window with no Accessibility tree (ChatGPT's Codex windows) and nothing selected:
            // the cursor is in the message box, so take its whole text; the rewrite is pasted over it.
            await Keys.waitForModifiersReleased()
            Keys.press(kVK_ANSI_A, .maskCommand)
            try? await Task.sleep(for: .milliseconds(80))
            guard let copied = await Clipboard.copySelection(), !copied.isBlank else { return nil }
            capture.text = copied
        } else {
            return nil
        }
        return capture
    }

    private func place(for capture: Capture?) -> Place {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else {
            return Place(anchor: tryIt?.frame(), window: NSApp.keyWindow?.frame)
        }
        let same = app.processIdentifier == capture?.app.processIdentifier
        let element = same ? capture?.element : Access.focusedElement(of: app)
        let window = same ? capture?.window : Access.focusedWindow(of: app)
        return Place(anchor: element.flatMap { Access.textRoles.contains($0.role) ? $0.frame : nil }, window: window?.frame)
    }

    private func show(_ content: CapsuleContent, at place: Place, for seconds: Double? = nil) {
        capsule.show(content, anchor: place.anchor, window: place.window, hideAfter: seconds)
    }

    /// Esc stops the rewrite, only while it runs (like the model question's keys).
    private func holdEscToCancel() {
        Hotkeys.shared.set("busy", [(Shortcut(kVK_Escape, 0), { [weak self] in self?.cancelRewrite() })])
    }

    // MARK: Rewrite

    private func rewrite(in app: NSRunningApplication) async {
        holdEscToCancel()
        defer { Hotkeys.shared.clear("busy") }
        requestID = ""  // until this rewrite's request exists, Esc has no history row to flag
        capsulePlace = nil
        guard let capture = await capture(app) else {
            if Task.isCancelled { return }
            return show(.init(icon: .warning, text: "Select some text first"), at: place(for: nil), for: 2.5)
        }
        let started = Date()
        let spot = place(for: capture)
        show(busyContent(started: started), at: spot)
        capsulePlace = spot

        let bundleID = app.bundleIdentifier ?? ""
        var surface = await SurfaceDetector.detect(bundleID: bundleID, name: capture.appName, pid: app.processIdentifier, window: capture.window, composer: capture.element)
        var context = Access.Context()
        var scanned: OCR.Scan?
        if !capture.isTerminal {
            let (window, element) = (capture.window, capture.element)
            context = await Task.detached { Access.readContext(window: window, composer: element) }.value
            if context.nodes < 15, Access.chatApps.contains(bundleID) || SurfaceDetector.browsers[bundleID] != nil {
                // No Accessibility tree (Electron windows sometimes have none): read the window itself.
                let scan = await OCR.scan(pid: app.processIdentifier)
                context.text = scan.text
                if context.label == nil { context.label = scan.label }
                if bundleID == "com.openai.codex", surface.appMode.isEmpty, scan.codex { surface.appMode = "codex" }
                scanned = scan
            }
        }
        var label = await context.pickerLabel(pid: app.processIdentifier)
        if label.isEmpty, capture.isTerminal, let screen = capture.screen, let input = capture.terminalInput {
            label = TerminalInput.modelLabel(in: screen, input: input) ?? ""  // the agent's own status line beats its config
        }
        Log.app.info("""
            capture in \(bundleID, privacy: .public): box \(capture.element?.role ?? "none", privacy: .public), \
            \(capture.text.count) chars, \(capture.box == nil ? "copied" : "read", privacy: .public); tree \(context.nodes) nodes\
            \(scanned == nil ? "" : ", window read by OCR", privacy: .public); label \(label.isEmpty ? "none" : label, privacy: .public); \
            mode \(surface.appMode.isEmpty ? "none" : surface.appMode, privacy: .public)
            """)
        var request = Engine.RewriteRequest(text: capture.text, surface: surface, modelLabel: label, context: context.text)
        requestID = UUID().uuidString
        request.requestId = requestID

        let reply: TargetReply
        if Task.isCancelled { return }
        do {
            reply = try await engine.target(request)
        } catch {
            if Task.isCancelled { return }
            return fail(error.localizedDescription, kind: nil, provider: nil, at: spot) { self.rewrite() }
        }
        var targetName = reply.target.model
        var guess: Guess?
        var candidates = reply.candidates ?? []
        let appKey = AppCatalog.key(for: surface)
        if reply.known == false {
            if let remembered = UserDefaults.standard.string(forKey: "lastChoice." + appKey),
                let index = candidates.firstIndex(where: { $0.id == remembered })
            {
                candidates.insert(candidates.remove(at: index), at: 0)
            }
            if candidates.count == 1 {  // one model to offer: use it without asking
                request.modelKey = candidates[0].id
                targetName = candidates[0].name
            } else if Preferences.askFirst, !candidates.isEmpty {
                if Task.isCancelled { return }  // Esc pressed while the target was being looked up
                guard let choice = await ask(candidates, at: spot) else {
                    return show(.init(icon: .restored, text: "Stopped. Your text is unchanged."), at: spot, for: 1.5)
                }
                request.modelKey = choice.id
                targetName = choice.name
                UserDefaults.standard.set(choice.id, forKey: "lastChoice." + appKey)
            } else if reply.target.lab == "other" {
                guess = .unknownApp
            } else {
                guess = .unreadable
            }
        }
        readPicker = reply.known == true
        if Task.isCancelled { return }
        await perform(
            capture, request, targetName: targetName, rewriter: reply.rewriter, usual: reply.typicalLatencyMs.map { $0 / 1000 },
            guess: guess, candidates: candidates)
    }

    private func perform(
        _ capture: Capture, _ request: Engine.RewriteRequest, targetName: String, rewriter: RewriterChoice, usual: Double?,
        guess: Guess?, candidates: [Candidate]
    ) async {
        let started = Date()
        show(busyContent(started: started, target: targetName, rewriter: rewriter, usual: usual), at: place(for: capture))
        let retry = {
            self.run {
                await self.perform(capture, request, targetName: targetName, rewriter: rewriter, usual: usual, guess: guess, candidates: candidates)
            }
        }
        let reply: RewriteReply
        capsulePlace = place(for: capture)
        do {
            reply = try await engine.rewrite(request)
        } catch {
            if Task.isCancelled { return }
            return fail(error.localizedDescription, kind: nil, provider: nil, at: place(for: capture), retry: retry)
        }
        if Task.isCancelled { return }  // stopped from the capsule: leave the text alone
        guard reply.ok, let rewrite = reply.rewrite else {
            return fail(reply.error ?? "The rewrite failed", kind: reply.errorKind, provider: reply.provider, at: place(for: capture), retry: retry)
        }
        var finished = Finished(capture: capture, original: capture.text, rewrite: rewrite, request: request, candidates: candidates)
        let moved = NSWorkspace.shared.frontmostApplication?.processIdentifier != capture.app.processIdentifier
            || !(capture.element?.matches(Access.focusedElement(of: capture.app)) ?? true)
        let spot = place(for: capture)
        let undo = CapsuleContent.Action(title: "Undo") { self.restore() }
        Task { await engine.refresh() }

        // Where the box can be written through Accessibility, replace the text in place.
        if let box = capture.box, let element = capture.element {
            guard element.value?.settled == box.value.settled else {
                last = finished
                return showEdited(rewrite, at: spot)
            }
            let outcome = await Replace.write(rewrite, over: box.range, of: box.value, in: element, app: capture.app)
            AppCatalog.shared.record(surface: request.surface, appName: capture.appName, readsPicker: readPicker, outcome: outcome)
            let written = (box.value as NSString).replacingCharacters(in: box.range, with: rewrite)
            guard outcome != .failed else {
                last = finished
                // The user switched away: a background app may not show the new text until it's in
                // front again, so check when they come back instead of reporting a failure now.
                if NSWorkspace.shared.frontmostApplication?.processIdentifier != capture.app.processIdentifier {
                    return checkOnReturn(finished, written: written, element: element)
                }
                return couldNotReplace(finished, at: spot)
            }
            finished.written = written
        } else if moved {
            last = finished
            return couldNotReplace(finished, at: spot)
        } else if capture.isTerminal, let input = capture.terminalInput {
            last = finished
            if let screen = await TerminalInput.screen(of: capture.app), TerminalInput.input(in: screen)?.settled != input.settled {
                return showEdited(rewrite, at: spot)
            }
            await TerminalInput.replace(length: input.count, with: rewrite)
            let shown = await TerminalInput.shows(rewrite, in: capture.app)
            AppCatalog.shared.record(surface: request.surface, appName: capture.appName, readsPicker: readPicker, outcome: shown == false ? .failed : .pasted)
            if shown == false { return couldNotReplace(finished, at: spot) }
        } else if capture.isTerminal {
            last = finished
            guard !capture.text.contains("\n") else {
                Clipboard.copy(rewrite)
                let name = SurfaceDetector.agentNames[request.surface.terminalProcess] ?? capture.appName
                return show(.init(icon: .copied, text: "Copied for \(name). Clear the line, then paste."), at: spot, for: 6)
            }
            // A selection can't be pasted over in a terminal agent: clear the input line first.
            await Keys.waitForModifiersReleased()
            Keys.press(kVK_ANSI_E, .maskControl)
            Keys.press(kVK_ANSI_U, .maskControl)
            await Clipboard.paste(rewrite)
            AppCatalog.shared.record(surface: request.surface, appName: capture.appName, readsPicker: readPicker, outcome: .pasted)
        } else {
            await Clipboard.paste(rewrite)
            AppCatalog.shared.record(surface: request.surface, appName: capture.appName, readsPicker: readPicker, outcome: .pasted)
        }
        last = finished

        var content = CapsuleContent(icon: .done, text: "Prompt rewritten", actions: [undo])
        let change = CapsuleContent.Action(title: "Change") { self.run { await self.change(finished, rewriter: rewriter, usual: usual) } }
        switch guess {
        case .unreadable:
            content = .init(icon: .question, text: "Couldn't read the model. Targeted \(targetName).", actions: [change, undo])
        case .unknownApp:
            content = .init(icon: .question, text: "Unknown app. Rewritten with general advice.", actions: candidates.isEmpty ? [undo] : [change, undo])
        case nil:
            if moved { content.text += " in \(capture.appName)" } else if Preferences.detailedCapsule { content.text += " for \(targetName)" }
        }
        if Preferences.detailedCapsule { content.detail = detail(reply, rewriter: rewriter, started: started) }
        show(content, at: spot, for: guess == nil ? 5 : 8)
    }

    private func busyContent(started: Date, target: String? = nil, rewriter: RewriterChoice? = nil, usual: Double? = nil) -> CapsuleContent {
        var content = CapsuleContent(icon: .busy, text: "Rewriting prompt", started: started)
        content.usual = usual
        content.onCancel = { [weak self] in self?.cancelRewrite() }
        if Preferences.detailedCapsule, let target, let rewriter {
            content.text += " for \(target)"
            content.detail = "Rewriter: \(rewriter.displayName)" + (rewriter.effortOrNil.map { ", \(Effort.name($0).lowercased()) effort" } ?? "")
        }
        return content
    }

    private func detail(_ reply: RewriteReply, rewriter: RewriterChoice, started: Date) -> String {
        var parts = [(reply.rewriter ?? rewriter).displayName]
        parts.append(Format.seconds(reply.latencyMs.map(Double.init) ?? Date().timeIntervalSince(started) * 1000))
        if let cost = reply.costUsd { parts.append(Format.dollars(cost)) }
        if let words = reply.words { parts.append("\(words.original) → \(words.rewrite) words") }
        return parts.joined(separator: " · ")
    }

    private func fail(_ message: String, kind: String?, provider: String?, at spot: Place, retry: @escaping () -> Void) {
        if kind == "no_key" || kind == "bad_key" {
            let name = provider.map { Providers.name($0, custom: engine.settings.customProvider?.name) }
            if kind == "bad_key", let provider { keyRejected(provider) }
            let message = kind == "no_key" ? "No \(name.map { $0 + " " } ?? "")API key" : "\(name ?? "The provider") rejected the API key"
            let open = CapsuleContent.Action(title: "Open Settings") {
                self.capsule.hide()
                self.openPane(.keys)
            }
            return show(.init(icon: .error, text: message, actions: [open]), at: spot, for: 10)
        }
        let again = CapsuleContent.Action(title: "Retry") { retry() }
        let short: String = switch kind {
        case "timeout": "The rewriter took too long."
        case "rate_limit": "The rewriter is busy or out of credit."
        case "connection": "Couldn't reach the rewriter."
        case "refused": "The rewriter declined this text."
        case "rejected", "other": "The rewrite failed."
        default: message.count <= 90 ? message.sentence : "The rewrite failed."
        }
        show(.init(icon: .error, text: "\(short) Your text is unchanged.", actions: [again]), at: spot, for: 10)
    }

    /// The text changed while it was being rewritten: leave it, and offer the rewrite to copy.
    private func showEdited(_ rewrite: String, at spot: Place) {
        let copy = CapsuleContent.Action(title: "Copy Rewrite") {
            Clipboard.copy(rewrite)
            self.capsule.hide()
        }
        let text = "You edited the text while it was being rewritten, so it wasn't replaced"
        show(.init(icon: .warning, text: text, actions: [copy]), at: spot, for: 10)
    }

    private var returnCheck: Task<Void, Never>?

    /// Waits until the user is back in the app, then reports what the box holds: the rewrite (done,
    /// with Undo) or not (the usual "couldn't replace" offer). A new rewrite drops the wait.
    private func checkOnReturn(_ finished: Finished, written: String, element: AX) {
        guard let capture = finished.capture else { return }
        Log.app.info("replace: unconfirmed while \(capture.appName, privacy: .public) is in the background; checking when it's in front")
        capsule.hide()  // the rewrite is over: no "Rewriting prompt" while waiting
        returnCheck?.cancel()
        returnCheck = Task { [weak self] in
            let pid = capture.app.processIdentifier
            // Polled, so a new rewrite can cancel the wait; gives up after an hour.
            for _ in 0..<7200 where NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
                try? await Task.sleep(for: .milliseconds(500))
                if Task.isCancelled { return }
            }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            var arrived = false
            for _ in 0..<10 where !Task.isCancelled && !arrived {
                try? await Task.sleep(for: .milliseconds(150))
                let now = element.value?.settled
                arrived = now == written.settled || now?.contains(finished.rewrite.settled) == true
            }
            guard let self, !Task.isCancelled else { return }
            Log.app.info("replace: on return the box holds the rewrite: \(arrived ? "yes" : "no", privacy: .public)")
            AppCatalog.shared.record(surface: finished.request.surface, appName: capture.appName, readsPicker: self.readPicker,
                                     outcome: arrived ? .replaced : .failed)
            guard arrived else { return self.couldNotReplace(finished, at: self.place(for: capture)) }
            var done = finished
            done.written = written
            self.last = done
            let undo = CapsuleContent.Action(title: "Undo") { self.restore() }
            self.show(.init(icon: .done, text: "Prompt rewritten", actions: [undo]), at: self.place(for: capture), for: 5)
        }
    }

    private func couldNotReplace(_ finished: Finished, at spot: Place) {
        guard let capture = finished.capture else { return }
        let back = CapsuleContent.Action(title: "Go Back and Replace") {
            self.run {
                self.capsule.hide()
                capture.app.activate()
                try? await Task.sleep(for: .milliseconds(350))
                if let element = capture.element {
                    element.set(kAXFocusedAttribute, kCFBooleanTrue)
                    if let box = capture.box, element.value?.settled == box.value.settled { element.select(box.range) }
                }
                await Clipboard.paste(finished.rewrite)
            }
        }
        show(.init(icon: .warning, text: "Couldn't replace your prompt in \(capture.appName)", actions: [back]), at: spot, for: 12)
    }

    // MARK: Asking which model

    /// Shows the candidates and waits for a click, Return (the first), a number key, or Esc.
    private func ask(_ candidates: [Candidate], at spot: Place) async -> Candidate? {
        let direct = Array(candidates.prefix(candidates.count <= 3 ? 3 : 2))
        let more = candidates.dropFirst(direct.count).map { candidate in
            CapsuleContent.Action(title: candidate.name) { self.choose(candidate) }
        }
        var choices = direct.map { candidate in CapsuleContent.Choice(title: candidate.name) { self.choose(candidate) } }
        let openMore = { self.capsule.popUp(more) }
        if !more.isEmpty { choices.append(.init(title: "Other", menu: more, run: openMore)) }
        show(.init(icon: .question, text: "Which model is this for?", choices: choices), at: spot)

        firstChoice = direct.first
        var keys: [(Shortcut, () -> Void)] = [
            (Shortcut(kVK_Return, 0), { self.choose(direct.first) }),
            (Shortcut(kVK_Escape, 0), { self.choose(nil) }),
        ]
        let digits = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3]
        for (index, candidate) in direct.enumerated() { keys.append((Shortcut(digits[index], 0), { self.choose(candidate) })) }
        if !more.isEmpty { keys.append((Shortcut(digits[direct.count], 0), openMore)) }
        // Esc can be registered once only: the question takes it from the rewrite's cancel key and gives it back.
        let holdsEsc = Hotkeys.shared.isSet("busy")
        if holdsEsc { Hotkeys.shared.clear("busy") }
        defer { if holdsEsc { holdEscToCancel() } }
        Hotkeys.shared.set("ask", keys)  // caught only while the capsule is asking

        let timeout = Task {
            try? await Task.sleep(for: .seconds(30))
            if !Task.isCancelled { self.choose(nil) }
        }
        let choice = await withCheckedContinuation { pendingChoice = $0 }
        timeout.cancel()
        return choice
    }

    private func choose(_ candidate: Candidate?) {
        guard let waiting = pendingChoice else { return }
        pendingChoice = nil
        Hotkeys.shared.clear("ask")
        Log.app.info("model question: \(candidate?.name ?? "dismissed", privacy: .public)")
        waiting.resume(returning: candidate)
    }

    /// "Change": put the original back, ask which model, and rewrite again for it.
    private func change(_ finished: Finished, rewriter: RewriterChoice, usual: Double?) async {
        guard let capture = finished.capture, await putBack(finished) else { return }
        guard let choice = await ask(finished.candidates, at: place(for: capture)) else { return capsule.hide() }
        var request = finished.request
        request.modelKey = choice.id
        UserDefaults.standard.set(choice.id, forKey: "lastChoice." + AppCatalog.key(for: request.surface))
        await perform(capture, request, targetName: choice.name, rewriter: rewriter, usual: usual, guess: nil, candidates: finished.candidates)
    }

    // MARK: Putting the original back

    private func putOriginalBack() async {
        if let last {
            if await putBack(last) {
                show(.init(icon: .restored, text: "Original restored"), at: place(for: last.capture), for: 2.5)
                await logReadBack("undo", expected: last.original)
            }
            return
        }
        guard let entry = try? await engine.history(limit: 1).first else { return NSSound.beep() }
        await pasteOver(entry.original)
        show(.init(icon: .restored, text: "Original restored"), at: place(for: nil), for: 2.5)
    }

    private func putBack(_ finished: Finished) async -> Bool {
        guard let capture = finished.capture else {
            tryIt?.setText(finished.original)
            return true
        }
        if let box = capture.box, let element = capture.element, let written = finished.written, element.value?.settled == written.settled {
            let rewritten = NSRange(location: box.range.location, length: (finished.rewrite as NSString).length)
            let original = (box.value as NSString).substring(with: box.range)
            if await Replace.write(original, over: rewritten, of: written, in: element, app: capture.app) != .failed { return true }
        }
        if capture.isTerminal, capture.terminalInput != nil,
            NSWorkspace.shared.frontmostApplication?.processIdentifier == capture.app.processIdentifier
        {
            let screen = await TerminalInput.screen(of: capture.app)
            let current = screen.flatMap(TerminalInput.input(in:)) ?? finished.rewrite
            await TerminalInput.replace(length: max(current.count, finished.rewrite.count), with: finished.original)
            return true
        }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        if capture.isTerminal || SurfaceDetector.terminals[front] != nil {
            Clipboard.copy(finished.original)
            show(.init(icon: .copied, text: "Original copied. Clear the line, then paste."), at: place(for: capture), for: 5)
            return false
        }
        await pasteOver(finished.original)
        return true
    }

    /// Replaces the front text box's contents: select all, then paste.
    private func pasteOver(_ text: String) async {
        await Keys.waitForModifiersReleased()
        Keys.press(kVK_ANSI_A, .maskCommand)
        await Clipboard.paste(text)
    }

    // MARK: First run

    private func rewriteTryIt(_ page: TryIt) async {
        let original = page.text()
        guard !original.isBlank else { return }
        let request = Engine.RewriteRequest(text: original, surface: Surface(), modelLabel: "", context: "", lab: page.lab(), modelKey: page.modelKey())
        let started = Date()
        let spot = { Place(anchor: page.frame(), window: nil) }
        show(busyContent(started: started), at: spot())
        do {
            let reply = try await engine.rewrite(request)
            guard reply.ok, let rewrite = reply.rewrite else {
                return fail(reply.error ?? "The rewrite failed", kind: reply.errorKind, provider: reply.provider, at: spot()) { self.rewrite() }
            }
            guard page.text() == original else { return capsule.hide() }
            page.setText(rewrite)
            last = Finished(capture: nil, original: original, rewrite: rewrite, request: request)
            let undo = CapsuleContent.Action(title: "Undo") { self.restore() }
            show(.init(icon: .done, text: "Prompt rewritten", actions: [undo]), at: spot(), for: 5)
            page.finished()
            await engine.refresh()
        } catch {
            fail(error.localizedDescription, kind: nil, provider: nil, at: spot()) { self.rewrite() }
        }
    }
}

enum Permissions {
    static func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    static func openScreenRecordingSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }
}

enum Effort {
    /// The level a rewrite uses: the saved one if the model has it, else the model's default.
    static func shown(_ saved: String?, of info: ModelInfo?) -> String {
        let levels = info?.efforts ?? []
        if let saved, levels.contains(saved) { return saved }
        return info?.defaultEffort.flatMap { levels.contains($0) ? $0 : nil } ?? levels.first ?? ""
    }

    static func name(_ id: String) -> String {
        switch id {
        case "xhigh": "Extra High"
        case "none": "None"
        default: id.prefix(1).uppercased() + id.dropFirst()
        }
    }
}

nonisolated enum Format {
    static func seconds(_ ms: Double) -> String { String(format: "%.1fs", ms / 1000) }
    static func dollars(_ value: Double) -> String { String(format: "$%.2f", value) }
    static func cents(_ value: Double) -> String { String(format: "%.1f¢", value * 100) }
    static func rewrites(_ count: Int) -> String { count == 1 ? "1 rewrite" : "\(count) rewrites" }
}
