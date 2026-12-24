import Foundation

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

    var displayName: String { ModelNames.pretty(model) }
    var effortOrNil: String? { effort?.isEmpty == false ? effort : nil }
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

nonisolated struct HistoryEntry: Codable, Identifiable, Hashable {
    struct Model: Codable, Hashable { var model: String? }

    var id: String
    var time: Date
    var ok: Bool
    var app: String?
    var targetModel: Model?
    var rewriterModel: Model?
    var original: String
    var rewrite: String?
    var error: String?
    var latencyMs: Int?
    var costUsd: Double?
    var words: WordCounts?

    var target: String { ModelNames.pretty(targetModel?.model ?? "") }
    var rewriter: String { ModelNames.pretty(rewriterModel?.model ?? "") }

    enum CodingKeys: String, CodingKey {
        case id, time, ok, app, targetModel = "target", rewriterModel = "rewriter"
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
    var providers: [String]?  // providers with a key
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
    var lastChanged: String?  // ISO date and time, or empty
    var pages: [GuidePage]?

    struct GuidePage: Codable, Equatable, Hashable { var title: String; var url: String }
    var id: String { lab }
    var changed: Date? { lastChanged.flatMap(Self.iso.date) }
    private static let iso = ISO8601DateFormatter()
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
        if parts[0].wholeMatch(of: /o\d+/) != nil { return parts.joined(separator: "-") }  // OpenAI's "o3-pro"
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
