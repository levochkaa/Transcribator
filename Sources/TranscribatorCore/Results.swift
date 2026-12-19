import Foundation

/// The CLI's results, decoded from `transcribator --json`.
public struct Candidate: Codable, Sendable {
    public var model: String
    public var text: String?
    public var error: String?
    public var seconds: Double

    public init(model: String, text: String? = nil, error: String? = nil, seconds: Double) {
        self.model = model
        self.text = text
        self.error = error
        self.seconds = seconds
    }
}

public struct MergeUsage: Codable, Sendable {
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var outputTokens: Int
    public var costUSD: Double?
}

public struct TranscriptionResult: Codable, Sendable {
    public var source: String
    public var text: String
    public var candidates: [Candidate]
    /// Model that produced `text` from the candidates. `nil` when the first candidate was used as is.
    public var mergedBy: String?
    public var mergeError: String?
    public var mergeSeconds: Double?
    public var mergeUsage: MergeUsage?
    public var createdAt: Date

    public init(source: String, text: String, candidates: [Candidate], createdAt: Date) {
        self.source = source
        self.text = text
        self.candidates = candidates
        self.createdAt = createdAt
    }
}

public enum Stage: Sendable {
    case preparing
    case transcribing(models: Int)
    case merging(model: String)
}

/// Saved recordings and results in `~/Library/Application Support/Transcribator/history`. The CLI writes
/// `result.json` and `text.txt` into the entry the app creates and prunes old entries.
public enum History {
    public static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Transcribator/history")
    }

    public static func newEntry() throws -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let url = directory.appendingPathComponent(formatter.string(from: Date()) + "-" + UUID().uuidString.prefix(4))
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
