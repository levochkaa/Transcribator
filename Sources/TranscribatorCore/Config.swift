import Foundation

/// Model that turns the raw transcripts into the final text.
public enum Merger: String, Codable, Sendable, CaseIterable {
    /// `codex exec`, billed to the ChatGPT subscription.
    case codex
    /// `claude -p`, billed to the Claude subscription.
    case claude
    /// Use the first model's transcript as is.
    case off
}

public enum Mode: String, Codable, Sendable, CaseIterable {
    /// Record, then transcribe with every enabled model and post-process.
    case batch
    /// Stream to a live model and type the text while speaking.
    case live
}

public struct Config: Codable, Sendable {
    public var mode: Mode
    /// `.env` file with `OPENAI_API_KEY`, read by the CLI when the variable is not set in the environment.
    public var envFile: String?
    /// Enabled transcription models, queried in parallel. The first one is the fallback when the merge fails.
    public var models: [String]
    /// ISO-639-1 language hint, e.g. `ru`. `nil` lets the models detect it.
    public var language: String?
    /// Hint sent to the transcription models. Vocabulary here can bias them toward wrong words; prefer `context`.
    public var prompt: String?
    /// Vocabulary and context for the merge model only, e.g. names and terms the speaker uses.
    public var context: String?
    public var liveModel: String
    /// `minimal`, `low`, `medium`, `high`, or `xhigh`. Higher waits for more audio before emitting text.
    public var liveDelay: String?
    public var liveLanguages: [String]?
    public var merger: Merger
    public var codexModel: String
    public var codexEffort: String
    public var claudeModel: String
    public var claudeEffort: String
    /// Extra instructions appended to the merge prompt.
    public var mergeInstructions: String?
    public var codexPath: String?
    public var claudePath: String?
    /// Global hotkey for the menu bar app, e.g. `opt+space`, `opt+cmd+d`.
    public var hotkey: String
    public var pasteResult: Bool
    public var historyLimit: Int
    /// Transcribator server, e.g. `https://transcribe.example.com`. With `syncToken`, `SharedSettings` sync with it.
    public var syncURL: String?
    public var syncToken: String?

    public static let defaultModels = ["gpt-transcribe", "gpt-4o-transcribe", "whisper-1"]
    /// Models offered as toggles in the menu bar app, in the order they are queried, from `transcribator models`.
    /// Retired models are left out from their removal date.
    public static var knownModels: [String] {
        CLI.models.map(\.id).filter { !isRetired($0) }
    }

    /// Models OpenAI removes from the API, with the removal date. From that date they are skipped even when enabled,
    /// so the config needs no edit. TODO: delete these models from the code after 2027-02-26.
    public static let retiredModels: [String: Date] = {
        let removal = ISO8601DateFormatter().date(from: "2027-02-26T00:00:00Z")!
        return ["gpt-4o-transcribe": removal, "gpt-4o-mini-transcribe": removal, "whisper-1": removal]
    }()
    /// Used when every enabled model is retired.
    public static let fallbackModel = "gpt-transcribe"

    public static func isRetired(_ model: String, at date: Date = Date()) -> Bool {
        retiredModels[model].map { date >= $0 } ?? false
    }

    /// Enabled models that are not retired, or `fallbackModel` when none remain. Everything that queries models uses this.
    public var activeModels: [String] {
        let active = models.filter { !Self.isRetired($0) }
        return active.isEmpty ? [Self.fallbackModel] : active
    }

    /// Title of a model's toggle in the menu bar app.
    public static func title(of model: String) -> String {
        CLI.models.first { $0.id == model }?.title ?? model
    }

    /// Sync with the server is on when both `syncURL` and `syncToken` are set.
    public var syncEnabled: Bool {
        !(syncURL ?? "").isEmpty && !(syncToken ?? "").isEmpty
    }

    public init() {
        mode = .batch
        liveModel = "gpt-live-transcribe"
        liveDelay = "high"
        models = Self.defaultModels
        merger = .codex
        codexModel = "gpt-6-luna"
        codexEffort = "medium"
        claudeModel = "claude-haiku-5-5"
        claudeEffort = "low"
        hotkey = "opt+space"
        pasteResult = true
        historyLimit = 200
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        envFile = try c.decodeIfPresent(String.self, forKey: .envFile)
        mode = try c.decodeIfPresent(Mode.self, forKey: .mode) ?? mode
        liveModel = try c.decodeIfPresent(String.self, forKey: .liveModel) ?? liveModel
        liveDelay = try c.decodeIfPresent(String.self, forKey: .liveDelay) ?? liveDelay
        liveLanguages = try c.decodeIfPresent([String].self, forKey: .liveLanguages)
        models = try c.decodeIfPresent([String].self, forKey: .models) ?? models
        language = try c.decodeIfPresent(String.self, forKey: .language)
        prompt = try c.decodeIfPresent(String.self, forKey: .prompt)
        context = try c.decodeIfPresent(String.self, forKey: .context)
        merger = try c.decodeIfPresent(Merger.self, forKey: .merger) ?? merger
        codexModel = try c.decodeIfPresent(String.self, forKey: .codexModel) ?? codexModel
        codexEffort = try c.decodeIfPresent(String.self, forKey: .codexEffort) ?? codexEffort
        claudeModel = try c.decodeIfPresent(String.self, forKey: .claudeModel) ?? claudeModel
        claudeEffort = try c.decodeIfPresent(String.self, forKey: .claudeEffort) ?? claudeEffort
        mergeInstructions = try c.decodeIfPresent(String.self, forKey: .mergeInstructions)
        codexPath = try c.decodeIfPresent(String.self, forKey: .codexPath)
        claudePath = try c.decodeIfPresent(String.self, forKey: .claudePath)
        hotkey = try c.decodeIfPresent(String.self, forKey: .hotkey) ?? hotkey
        pasteResult = try c.decodeIfPresent(Bool.self, forKey: .pasteResult) ?? pasteResult
        historyLimit = try c.decodeIfPresent(Int.self, forKey: .historyLimit) ?? historyLimit
        syncURL = try c.decodeIfPresent(String.self, forKey: .syncURL)
        syncToken = try c.decodeIfPresent(String.self, forKey: .syncToken)
    }

    public static var fileURL: URL {
        if let path = ProcessInfo.processInfo.environment["TRANSCRIBATOR_CONFIG"] {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/transcribator/config.json")
    }

    public static func load() throws -> Config {
        let url = fileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return Config() }
        do {
            return try JSONDecoder().decode(Config.self, from: Data(contentsOf: url))
        } catch {
            throw TranscribatorError.config("Cannot read \(url.path): \(error)")
        }
    }

    public func save() throws {
        let url = Self.fileURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: url, options: .atomic)
        // The file can hold syncToken.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Model and effort of the selected merger.
    public var mergeModel: String { merger == .claude ? claudeModel : codexModel }
    public var mergeEffort: String { merger == .claude ? claudeEffort : codexEffort }

    public mutating func setMergeModel(_ model: String) {
        if merger == .claude { claudeModel = model } else { codexModel = model }
    }

    public mutating func setMergeEffort(_ effort: String) {
        if merger == .claude { claudeEffort = effort } else { codexEffort = effort }
    }

    /// Enables or disables a transcription model, keeping `knownModels` order. The last model cannot be disabled.
    /// Retired models drop out of the list here.
    public mutating func setModel(_ model: String, enabled: Bool) {
        let current = activeModels
        var set = Set(current)
        if enabled { set.insert(model) } else if set.count > 1 { set.remove(model) }
        let known = Self.knownModels.filter(set.contains)
        models = known + current.filter { set.contains($0) && !Self.knownModels.contains($0) }
    }
}

public enum TranscribatorError: LocalizedError {
    case config(String)
    case audio(String)
    /// The CLI failed; the message is its error output.
    case cli(String)

    public var errorDescription: String? {
        switch self {
        case .config(let message), .audio(let message), .cli(let message): return message
        }
    }
}

enum Tools {
    static let searchPaths: [String] = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
    }()

    /// GUI apps get a minimal PATH, so child processes get the usual tool locations prepended.
    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        let current = env["PATH"].map { $0.split(separator: ":").map(String.init) } ?? []
        env["PATH"] = (searchPaths + current.filter { !searchPaths.contains($0) }).joined(separator: ":")
        return env
    }

    static func find(_ name: String) -> String? {
        let fm = FileManager.default
        let pathDirs = ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":").map(String.init) ?? []
        for dir in pathDirs + searchPaths {
            let candidate = "\(dir)/\(name)"
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }
}
