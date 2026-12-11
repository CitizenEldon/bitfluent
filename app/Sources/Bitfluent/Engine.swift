import Foundation
import Observation

// MARK: - Supervisor and client

/// Starts the Python engine as a child process (`bitfluent serve --app`), hands it the API keys on
/// stdin, restarts it if it dies and talks to it over the loopback API.
@Observable
final class Engine {
    private(set) var port: Int?
    private(set) var failure: String?
    /// What's known about each saved key: checked when it's added, on request in Settings, and
    /// marked not accepted when a rewrite is refused for it. Unknown until one of those happens.
    var keyChecks: [String: KeyCheck] = [:]
    /// True while the keys are being read: macOS may be showing a Keychain prompt.
    private(set) var waitingForKeys = false
    private(set) var health: Health?
    private(set) var stats = StatsReply()
    private(set) var settings = EngineSettings()

    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var stdin: FileHandle?
    @ObservationIgnored private var token = ""
    @ObservationIgnored private var stopping = false
    @ObservationIgnored private var restartDelay = 1.0
    @ObservationIgnored private var waiters: [CheckedContinuation<Void, Never>] = []

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            if let seconds = try? c.decode(Double.self) { return Date(timeIntervalSince1970: seconds) }
            let s = try c.decode(String.self)
            let full = ISO8601DateFormatter()
            full.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = ISO8601DateFormatter().date(from: s) ?? full.date(from: s) { return d }
            let day = DateFormatter()
            day.locale = Locale(identifier: "en_US_POSIX")
            for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd"] {
                day.dateFormat = format
                if let d = day.date(from: s) { return d }
            }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "unreadable date \(s)")
        }
        return d
    }()

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        return e
    }()

    func start() {
        stopping = false
        launch()
    }

    func stop() {
        stopping = true
        try? stdin?.close()  // the engine exits when its stdin closes
        process?.terminate()
    }

    private func command() -> (URL, [String])? {
        if let dev = ProcessInfo.processInfo.environment["BITFLUENT_ENGINE"], !dev.isEmpty {
            return (URL(fileURLWithPath: (dev as NSString).expandingTildeInPath), ["serve", "--app"])
        }
        guard let python = Bundle.main.resourceURL?.appendingPathComponent("engine/bin/python3"),
            FileManager.default.isExecutableFile(atPath: python.path)
        else { return nil }
        return (python, ["-I", "-m", "bitfluent", "serve", "--app"])
    }

    private func launch() {
        guard let (executable, arguments) = command() else {
            failure = "The rewriting engine is missing from this copy of Bitfluent."
            return
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        precondition(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess)
        token = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")

        let p = Process()
        p.executableURL = executable
        p.arguments = arguments
        p.environment = ProcessInfo.processInfo.environment.merging(["BITFLUENT_TOKEN": token]) { $1 }
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice

        let line = LineBuffer()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            guard let first = line.append(data) else { return }
            let port = (try? JSONSerialization.jsonObject(with: first) as? [String: Any])?["port"] as? Int
            Task { @MainActor in self.listening(on: port, process: p) }
        }
        p.terminationHandler = { _ in Task { @MainActor in self.exited(p) } }
        do {
            try p.run()
        } catch {
            failure = "The rewriting engine couldn't start: \(error.localizedDescription)"
            scheduleRestart()
            return
        }
        process = p
        stdin = input.fileHandleForWriting
        // Off the main thread: a Keychain prompt blocks the read until it's answered, and the app
        // (hotkeys, windows) must keep working meanwhile.
        waitingForKeys = true
        let handle = input.fileHandleForWriting
        Task.detached {
            let keys = (try? JSONSerialization.data(withJSONObject: Keychain.all())) ?? Data("{}".utf8)
            try? handle.write(contentsOf: keys + Data("\n".utf8))
            await MainActor.run { self.waitingForKeys = false }
            try? await Task.sleep(for: .milliseconds(500))  // let the engine take the keys line
            await self.refresh()  // the first status was read before the engine had its keys
        }
    }

    private func listening(on port: Int?, process p: Process) {
        guard p === process, let port else { return }
        self.port = port
        failure = nil
        restartDelay = 1
        waiters.forEach { $0.resume() }
        waiters = []
        Task { await refresh() }
    }

    private func exited(_ p: Process) {
        guard p === process else { return }
        process = nil
        stdin = nil
        port = nil
        if !stopping {
            failure = "The rewriting engine stopped. Restarting…"
            scheduleRestart()
        }
    }

    private func scheduleRestart() {
        let delay = restartDelay
        restartDelay = min(restartDelay * 2, 30)
        Task {
            try? await Task.sleep(for: .seconds(delay))
            if !self.stopping, self.process == nil { self.launch() }
        }
    }

    /// Waits up to `seconds` for the engine to be listening.
    private func ready(within seconds: Double = 15) async throws -> Int {
        if let port { return port }
        guard process != nil else { throw EngineError(message: failure ?? "The rewriting engine isn't running.") }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(seconds))
            self.waiters.forEach { $0.resume() }
            self.waiters = []
        }
        await withCheckedContinuation { waiters.append($0) }
        timeout.cancel()
        guard let port else { throw EngineError(message: failure ?? "The rewriting engine didn't start.") }
        return port
    }

    // MARK: Requests

    private func send<T: Decodable>(_ method: String, _ path: String, body: Data? = nil, timeout: Double = 30) async throws -> T {
        let port = try await ready()
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw EngineError(message: "No answer after \(Int(timeout))s.")
        } catch {
            throw EngineError(message: "The rewriting engine isn't answering.")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw EngineError(message: message ?? "The rewriting engine returned an error (\(status)).")
        }
        do {
            return try Self.decoder.decode(T.self, from: data)
        } catch {
            if let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                reply["ok"] as? Bool == false, let message = reply["error"] as? String
            {
                throw EngineError(message: message)
            }
            throw EngineError(message: "The rewriting engine sent an answer Bitfluent couldn't read.")
        }
    }

    private func get<T: Decodable>(_ path: String) async throws -> T { try await send("GET", path) }

    private func post<T: Decodable>(_ path: String, _ body: some Encodable, timeout: Double = 30) async throws -> T {
        try await send("POST", path, body: try Self.encoder.encode(body), timeout: timeout)
    }

    private struct Ok: Codable { var ok: Bool? }
    private struct Nothing: Codable {}

    struct RewriteRequest: Codable {
        var text: String
        var surface: Surface
        var modelLabel: String
        var context: String
        var lab = ""
        var modelKey: String?
        var requestId: String?
    }

    func cancelRewrite(requestID: String) async {
        struct Body: Codable { var requestId: String }
        let _: Ok? = try? await post("/v1/history/cancel", Body(requestId: requestID))
    }

    func target(_ request: RewriteRequest) async throws -> TargetReply {
        var r = request
        r.text = ""  // the target depends only on where the prompt is typed
        r.context = ""
        return try await post("/v1/target", r)
    }

    func rewrite(_ request: RewriteRequest) async throws -> RewriteReply {
        try await post("/v1/rewrite", request, timeout: 250)  // longer than the engine's two attempts of 120 s
    }

    func history(limit: Int = 200, before: String? = nil) async throws -> [HistoryEntry] {
        let query = "limit=\(limit)" + (before.map { "&before=\($0)" } ?? "")
        return (try await get("/v1/history?\(query)") as HistoryReply).entries
    }

    func clearHistory() async throws {
        let _: Ok = try await post("/v1/history/clear", Nothing())
        await refresh()
    }

    func save(_ new: EngineSettings) async throws {
        settings = try await post("/v1/settings", new)
    }

    /// Stores a key in the Keychain and hands it to the running engine. `nil` removes it.
    func setKey(_ key: String?, provider: String) async throws {
        try Keychain.set(key, provider: provider)
        keyChecks[provider] = nil
        let _: Ok = try await post("/v1/keys", [provider: key])
        await refresh()
    }

    /// One tiny call with the exact request a rewrite makes: does this model take it?
    func checkModel(_ model: String, effort: String?) async -> KeyCheck {
        struct Body: Codable { var model: String; var effort: String? }
        do {
            return try await post("/v1/models/check", Body(model: model, effort: effort))
        } catch {
            return KeyCheck(ok: false, error: error.localizedDescription)
        }
    }

    func checkKey(provider: String, key: String, baseURL: String? = nil) async -> KeyCheck {
        struct Body: Codable { var provider: String; var key: String; var baseUrl: String? }
        do {
            return try await post("/v1/keys/check", Body(provider: provider, key: key, baseUrl: baseURL))
        } catch {
            return KeyCheck(ok: false, error: error.localizedDescription)
        }
    }

    func models(provider: String) async throws -> ModelsReply {
        try await get("/v1/models?provider=\(provider)")
    }

    func installGuides() async throws {
        let _: Ok = try await post("/v1/guides/install", Nothing())
    }

    func guidesStatus() async throws -> GuidesStatus { try await get("/v1/guides/status") }

    /// Reloads what the menu, capsule and window show: health, stats and settings.
    func refresh() async {
        if let h: Health = try? await get("/v1/health") { health = h }
        if let s: StatsReply = try? await get("/v1/stats") { stats = s }
        if let s: EngineSettings = try? await get("/v1/settings") { settings = s }
    }

    var providersWithKeys: Set<String> { Set(health?.providers ?? []) }
}

/// Collects bytes until the first newline. Used from the pipe's background queue.
private nonisolated final class LineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var done = false

    func append(_ chunk: Data) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard !done else { return nil }
        data.append(chunk)
        guard let newline = data.firstIndex(of: 0x0A) else { return nil }
        done = true
        return data[..<newline]
    }
}
