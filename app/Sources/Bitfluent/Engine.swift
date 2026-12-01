import Foundation
import Observation

// MARK: - API types (SPEC §10). Keys are snake_case on the wire.

struct Surface: Codable, Equatable {
    var bundleId = ""
    var appName = ""
    var url = ""
    var terminalProcess = ""
    var appMode = ""
}

struct Target: Codable, Equatable {
    var lab = "other"
    var model = ""
    var modelKey: String?
}

struct RewriterChoice: Codable, Equatable {
    var model = ""
    var effort: String?
    var name: String?

    var displayName: String { name ?? ModelNames.pretty(model) }
    var effortOrNil: String? { effort?.isEmpty == false ? effort : nil }

    /// What `/v1/settings` takes. A null effort removes a level the model doesn't have.
    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(model, forKey: .model)
        try c.encode(effortOrNil, forKey: .effort)
    }
}

struct Candidate: Codable, Equatable, Identifiable {
    var id: String
    var name: String
}

struct TargetReply: Codable {
    var target: Target
    var rewriter: RewriterChoice
    var known: Bool?
    var candidates: [Candidate]?
    var typicalLatencyMs: Double?
}

nonisolated struct WordCounts: Codable, Hashable {
    var original: Int
    var rewrite: Int
}

struct RewriteReply: Codable {
    var ok: Bool
    var id: LooseID?
    var rewrite: String?
    var error: String?
    var errorKind: String?  // "no_key", "bad_key" when the engine can tell
    var provider: String?
    var target: Target?
    var rewriter: RewriterChoice?
    var latencyMs: Int?
    var costUsd: Double?
    var words: WordCounts?
}

/// An id the engine may send as a number or a string.
nonisolated struct LooseID: Codable, Hashable {
    var value: String
    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { value = s } else { value = String(try c.decode(Int.self)) }
    }
    func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(value)
    }
}

/// A model the engine may send as a display name or as an object with `name` or `model`.
nonisolated struct LooseName: Codable, Hashable {
    var value: String
    init(from decoder: any Decoder) throws {
        if let s = try? decoder.singleValueContainer().decode(String.self) {
            value = s
        } else {
            let o = try decoder.singleValueContainer().decode([String: LooseScalar].self)
            value = o["name"]?.string ?? ModelNames.pretty(o["model"]?.string ?? "")
        }
    }
    func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(value)
    }
}

nonisolated struct LooseScalar: Codable, Hashable {
    var string: String?
    init(from decoder: any Decoder) throws {
        string = try? decoder.singleValueContainer().decode(String.self)
    }
}

nonisolated struct HistoryEntry: Codable, Identifiable, Hashable {
    var entryID: LooseID
    var time: Date
    var ok: Bool
    var app: String?
    var targetName: LooseName?
    var rewriterName: LooseName?
    var original: String
    var rewrite: String?
    var error: String?
    var latencyMs: Int?
    var costUsd: Double?
    var words: WordCounts?

    var id: String { entryID.value }
    var target: String { targetName?.value ?? "" }
    var rewriter: String { rewriterName?.value ?? "" }

    enum CodingKeys: String, CodingKey {
        case entryID = "id", time, ok, app, targetName = "target", rewriterName = "rewriter"
        case original, rewrite, error, latencyMs, costUsd, words
    }
}

struct HistoryReply: Codable { var entries: [HistoryEntry] }

struct StatsBucket: Codable, Equatable {
    var name: String?  // set in `by_rewriter`: the rewriter's model id
    var count = 0
    var costUsd: Double?
    var avgCostUsd: Double?
    var avgLatencyMs: Double?
}

struct StatsReply: Codable, Equatable {
    var today = StatsBucket()
    var last30Days = StatsBucket()
    var byRewriter: [StatsBucket]?
}

struct Pack: Codable, Equatable {
    var pages: Int?
    var labs: Int?
    var generatedAt: Date?
}

struct Health: Codable, Equatable {
    var version: String?
    var providers: [String]?  // providers with a key
    var backends: [String]?  // the same list under its earlier name
    var pack: Pack?
}

struct CustomProvider: Codable, Equatable {
    var name = ""
    var baseUrl = ""
    var model: String?
}

/// Prompts for one target model (or any model of a lab, "lab:<lab>"), optionally only in one place,
/// go to this rewriter instead of the default.
struct RewriterRule: Codable, Equatable, Identifiable {
    var target: String
    var app = ""  // "" or a place id (a surface tag such as "claude-code")
    var model: String
    var effort: String?

    var id: String { target + "|" + app }
    var choice: RewriterChoice { RewriterChoice(model: model, effort: effort) }
}

/// A model a rule can be for, or a place a rule can be limited to (both from the engine).
struct RuleOption: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var lab: String?
}

struct EngineSettings: Codable, Equatable {
    var rewriter: RewriterChoice?  // the default
    var rules: [RewriterRule] = []
    var targets: [RuleOption]?
    var places: [RuleOption]?
    var customProvider: CustomProvider?
    var historyKeepDays: Int?  // 0 keeps rewrites forever
    var guidesAutoUpdate: Bool?

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(rewriter, forKey: .rewriter)
        try c.encode(rules, forKey: .rules)
        try c.encode(customProvider, forKey: .customProvider)  // null removes the provider
        try c.encodeIfPresent(historyKeepDays, forKey: .historyKeepDays)
        try c.encodeIfPresent(guidesAutoUpdate, forKey: .guidesAutoUpdate)
    }
}

struct KeyCheck: Codable { var ok: Bool; var error: String? }

struct ModelInfo: Codable, Equatable, Identifiable {
    var id: String
    var name: String?
    var efforts: [String]?
    var defaultEffort: String?

    init(id: String) { self.id = id }
    init(from decoder: any Decoder) throws {
        if let s = try? decoder.singleValueContainer().decode(String.self) {
            id = s
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        efforts = try c.decodeIfPresent([String].self, forKey: .efforts)
        defaultEffort = try c.decodeIfPresent(String.self, forKey: .defaultEffort)
    }
    var displayName: String { name.flatMap { $0 == id ? nil : $0 } ?? ModelNames.pretty(id) }
}

struct ModelsReply: Codable, Equatable {
    var suggested: [ModelInfo] = []
    var all: [ModelInfo] = []
    var older: [ModelInfo]?  // undated models more than a generation behind (OpenAI)
    var dated: [ModelInfo]?  // dated snapshots, e.g. GPT-4.1 (2025-04-14)
    var error: String?  // the provider refused the models-list call made with the stored key
}

struct GuideLab: Codable, Equatable, Identifiable {
    var lab: String
    var name: String?
    var done = 0
    var total = 0
    var failed: Int?
    var lastChanged: String?  // ISO date and time, or empty
    var pages: [GuidePage]?

    struct GuidePage: Codable, Equatable, Hashable { var title: String; var url: String }
    var id: String { lab }
    var changed: Date? { lastChanged.flatMap { ISO8601DateFormatter().date(from: $0) ?? ISO8601DateFormatter().date(from: $0 + "Z") } }
    /// "Anthropic (Claude)" → "Anthropic".
    var shortName: String { name?.components(separatedBy: " (").first ?? Providers.name(lab) }
}

struct GuidesStatus: Codable, Equatable {
    var state = "idle"
    var labs: [GuideLab]?
    var pages: Int?
    var generatedAt: Date?
    var managedBy: String?  // "prompting-guides": a shared pack with its own updater
    var error: String?
}

struct EngineError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

nonisolated enum ModelNames {
    /// "gemini-4-neon" → "Gemini 4 Neon", "gpt-6.1-terra" → "GPT-6.1 Terra", "claude-opus-5-5" → "Claude Opus 5.5".
    static func pretty(_ id: String) -> String {
        var parts = id.split(separator: "/").last.map(String.init)?.split(separator: "-").map(String.init) ?? []
        guard !parts.isEmpty else { return id }
        if parts[0].lowercased() == "gpt", parts.count > 1 {
            parts.replaceSubrange(0...1, with: ["GPT-" + parts[1]])
        }
        if parts[0] == "claude", parts.count >= 4, Int(parts[2]) != nil, Int(parts[3]) != nil {
            parts.replaceSubrange(2...3, with: [parts[2] + "." + parts[3]])
        }
        return parts.map { $0.first?.isLowercase == true ? $0.prefix(1).uppercased() + $0.dropFirst() : $0 }
            .joined(separator: " ")
    }
}

// MARK: - Supervisor and client

/// Starts the Python engine as a child process (`bitfluent serve --app`), hands it the API keys on
/// stdin, restarts it if it dies and talks to it over the loopback API.
@Observable
final class Engine {
    private(set) var port: Int?
    private(set) var failure: String?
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
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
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
        try await post("/v1/rewrite", request, timeout: 90)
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

    var providersWithKeys: Set<String> { Set(health?.providers ?? health?.backends ?? []) }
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
