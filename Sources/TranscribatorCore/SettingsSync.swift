import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Transcription settings shared through the server by the Mac, the iPhone app, and the Shortcut.
/// The rest of `Config` stays local.
public struct SharedSettings: Codable, Equatable, Sendable {
    public var models: [String]
    public var language: String?
    public var prompt: String?
    public var context: String?
    public var mergeInstructions: String?
    public var merger: Merger
    public var codexModel: String
    public var codexEffort: String
    public var claudeModel: String
    public var claudeEffort: String

    enum CodingKeys: String, CodingKey, CaseIterable {
        case models, language, prompt, context, mergeInstructions, merger, codexModel, codexEffort, claudeModel, claudeEffort
    }

    init(_ config: Config) {
        models = config.models
        language = config.language.nonEmpty
        prompt = config.prompt.nonEmpty
        context = config.context.nonEmpty
        mergeInstructions = config.mergeInstructions.nonEmpty
        merger = config.merger
        codexModel = config.codexModel
        codexEffort = config.codexEffort
        claudeModel = config.claudeModel
        claudeEffort = config.claudeEffort
    }

    /// Missing keys get the defaults, and empty strings count as unset, so clients that omit or blank a key agree.
    public init(from decoder: Decoder) throws {
        self.init(Config())
        let c = try decoder.container(keyedBy: CodingKeys.self)
        models = try c.decodeIfPresent([String].self, forKey: .models) ?? models
        language = try c.decodeIfPresent(String.self, forKey: .language).nonEmpty
        prompt = try c.decodeIfPresent(String.self, forKey: .prompt).nonEmpty
        context = try c.decodeIfPresent(String.self, forKey: .context).nonEmpty
        mergeInstructions = try c.decodeIfPresent(String.self, forKey: .mergeInstructions).nonEmpty
        merger = try c.decodeIfPresent(Merger.self, forKey: .merger) ?? merger
        codexModel = try c.decodeIfPresent(String.self, forKey: .codexModel) ?? codexModel
        codexEffort = try c.decodeIfPresent(String.self, forKey: .codexEffort) ?? codexEffort
        claudeModel = try c.decodeIfPresent(String.self, forKey: .claudeModel) ?? claudeModel
        claudeEffort = try c.decodeIfPresent(String.self, forKey: .claudeEffort) ?? claudeEffort
    }

    /// Unset strings are sent as `null`, which clears them on the server.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(models, forKey: .models)
        try c.encode(language, forKey: .language)
        try c.encode(prompt, forKey: .prompt)
        try c.encode(context, forKey: .context)
        try c.encode(mergeInstructions, forKey: .mergeInstructions)
        try c.encode(merger, forKey: .merger)
        try c.encode(codexModel, forKey: .codexModel)
        try c.encode(codexEffort, forKey: .codexEffort)
        try c.encode(claudeModel, forKey: .claudeModel)
        try c.encode(claudeEffort, forKey: .claudeEffort)
    }

    /// One entry per key, so comparing and merging cannot miss a key.
    private struct Field {
        let name: String
        let equal: (SharedSettings, SharedSettings) -> Bool
        let copy: (inout SharedSettings, SharedSettings) -> Void

        init<T: Equatable>(_ key: CodingKeys, _ path: WritableKeyPath<SharedSettings, T>) {
            name = key.rawValue
            equal = { $0[keyPath: path] == $1[keyPath: path] }
            copy = { $0[keyPath: path] = $1[keyPath: path] }
        }
    }

    private static var fields: [Field] {
        [
            Field(.models, \.models), Field(.language, \.language), Field(.prompt, \.prompt), Field(.context, \.context),
            Field(.mergeInstructions, \.mergeInstructions), Field(.merger, \.merger), Field(.codexModel, \.codexModel),
            Field(.codexEffort, \.codexEffort), Field(.claudeModel, \.claudeModel), Field(.claudeEffort, \.claudeEffort),
        ]
    }

    /// Names of the keys whose values differ.
    public func differences(from other: SharedSettings) -> [String] {
        Self.fields.filter { !$0.equal(self, other) }.map(\.name)
    }

    /// Per-key three-way merge: a key changed only locally since `base` keeps the local value, every other key
    /// takes the remote one.
    static func merge(local: SharedSettings, remote: SharedSettings, base: SharedSettings) -> SharedSettings {
        var result = remote
        for field in fields where !field.equal(local, base) && field.equal(remote, base) {
            field.copy(&result, local)
        }
        return result
    }
}

extension Config {
    public var shared: SharedSettings {
        get { SharedSettings(self) }
        set {
            models = newValue.models
            language = newValue.language
            prompt = newValue.prompt
            context = newValue.context
            mergeInstructions = newValue.mergeInstructions
            merger = newValue.merger
            codexModel = newValue.codexModel
            codexEffort = newValue.codexEffort
            claudeModel = newValue.claudeModel
            claudeEffort = newValue.claudeEffort
        }
    }

    /// `<syncURL>/settings`, or `nil` when sync is off.
    var syncEndpoint: URL? {
        guard let syncURL = syncURL.nonEmpty, syncToken.nonEmpty != nil, let url = URL(string: syncURL) else { return nil }
        return url.appendingPathComponent("settings")
    }

    public var syncEnabled: Bool { syncEndpoint != nil }
}

/// Syncs `SharedSettings` between `config.json` and the server's `/settings`.
public enum SettingsSync {
    public struct Report: Sendable {
        /// Keys whose local values changed to the server's.
        public var pulled: [String]
        /// Keys sent to the server.
        public var pushed: [String]
        public var settings: SharedSettings
    }

    static let timeout: TimeInterval = 5

    /// Last synced settings, the base of the three-way merge. Lives next to `config.json`.
    public static var stateURL: URL {
        Config.fileURL.deletingLastPathComponent().appendingPathComponent("sync-state.json")
    }

    private struct State: Codable {
        var settings: SharedSettings
        var syncedAt: Date
    }

    public static var lastSynced: Date? { loadState()?.syncedAt }

    /// Runs one sync. Returns `nil` when `syncURL` or `syncToken` is not set.
    public static func run() async throws -> Report? {
        let initial = try Config.load()
        guard let endpoint = initial.syncEndpoint, let token = initial.syncToken else { return nil }
        let remote = try await request(endpoint, token: token)

        // Reload right before merging, so a menu change made during the request is not lost.
        var config = try Config.load()
        let local = config.shared
        // Without a snapshot, as on the first sync, the server wins.
        let merged = loadState().map { SharedSettings.merge(local: local, remote: remote, base: $0.settings) } ?? remote
        if merged != local {
            config.shared = merged
            try config.save()
        }

        var settings = remote
        let pushed = merged.differences(from: remote)
        if !pushed.isEmpty {
            settings = try await request(endpoint, token: token, put: merged, keys: pushed)
            // The server may normalize what it stores; keep the same values locally so the next sync is a no-op.
            var config = try Config.load()
            if config.shared != settings, config.shared == merged {
                config.shared = settings
                try config.save()
            }
        }
        saveState(State(settings: settings, syncedAt: Date()))
        return Report(pulled: merged.differences(from: local), pushed: pushed, settings: settings)
    }

    /// GETs the server's settings, or PUTs `keys` of `settings`. Sending only the changed keys keeps a change
    /// another client made in the meantime.
    private static func request(_ url: URL, token: String, put settings: SharedSettings? = nil, keys: [String] = []) async throws -> SharedSettings {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let settings {
            request.httpMethod = "PUT"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let all = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any] ?? [:]
            request.httpBody = try JSONSerialization.data(withJSONObject: all.filter { keys.contains($0.key) })
        }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw TranscribatorError.sync("\(url.host ?? url.absoluteString): \(error.localizedDescription)")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200:
            struct Response: Decodable { let settings: SharedSettings }
            do {
                return try JSONDecoder().decode(Response.self, from: data).settings
            } catch {
                throw TranscribatorError.sync("Unexpected response from \(url.absoluteString): \(error)")
            }
        case 401:
            throw TranscribatorError.sync("The server rejected syncToken.")
        default:
            let message = String(decoding: data.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw TranscribatorError.sync("HTTP \(status) from \(url.absoluteString): \(message)")
        }
    }

    private static func loadState() -> State? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: stateURL)).flatMap { try? decoder.decode(State.self, from: $0) }
    }

    private static func saveState(_ state: State) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try? encoder.encode(state).write(to: stateURL, options: .atomic)
    }
}

extension Optional where Wrapped == String {
    var nonEmpty: String? {
        guard let self, !self.isEmpty else { return nil }
        return self
    }
}
