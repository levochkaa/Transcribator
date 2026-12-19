import Foundation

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
    case transcribing
    case merging(model: String)
}

public struct Pipeline: Sendable {
    public var config: Config

    public init(config: Config) {
        self.config = config
    }

    public func run(_ audio: URL, progress: @Sendable (Stage) -> Void = { _ in }) async throws -> TranscriptionResult {
        // The API key is only needed when an API model is enabled.
        let usesAPI = config.activeModels.contains { ExtraTranscribers.named($0) == nil }
        let transcriber = usesAPI ? OpenAITranscriber(apiKey: try config.apiKey()) : nil
        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent("transcribator-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: workDir) }

        progress(.preparing)
        let chunks = try await AudioPreparer.prepare(audio, workDir: workDir)

        progress(.transcribing)
        // Without a merge only the first transcript is used, so the other models would be wasted.
        let models = config.merger == .off ? Array(config.activeModels.prefix(1)) : config.activeModels
        let language = config.language
        let hint = config.prompt
        let candidates = await withTaskGroup(of: (Int, Candidate).self) { group in
            for (index, model) in models.enumerated() {
                group.addTask {
                    let start = Date()
                    do {
                        var parts: [String] = []
                        for chunk in chunks {
                            if let extra = ExtraTranscribers.named(model) {
                                parts.append(try await extra.transcribe(file: chunk, language: language, workDir: workDir.appendingPathComponent(model)))
                            } else if let transcriber {
                                parts.append(try await transcriber.transcribe(file: chunk, model: model, language: language, prompt: hint))
                            }
                        }
                        let text = parts.filter { !$0.isEmpty }.joined(separator: "\n")
                        return (index, Candidate(model: model, text: text, seconds: Date().timeIntervalSince(start)))
                    } catch {
                        return (index, Candidate(model: model, error: error.localizedDescription, seconds: Date().timeIntervalSince(start)))
                    }
                }
            }
            var results: [(Int, Candidate)] = []
            for await result in group { results.append(result) }
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
        try Task.checkCancellation()

        let succeeded = candidates.filter { $0.text != nil }
        guard !succeeded.isEmpty else {
            throw TranscribatorError.allModelsFailed(candidates.compactMap { $0.error })
        }
        let result = TranscriptionResult(source: audio.path, text: "", candidates: candidates, createdAt: Date())
        return try await merge(result, progress: progress)
    }

    /// Builds the final text from the candidates. Also used to re-merge a saved result with other settings.
    public func merge(_ result: TranscriptionResult, progress: @Sendable (Stage) -> Void = { _ in }) async throws -> TranscriptionResult {
        var result = result
        // Until the merge succeeds, the first model in the list with a non-empty transcript wins.
        let nonEmpty = result.candidates.filter { !($0.text ?? "").isEmpty }
        result.text = nonEmpty.first?.text ?? ""
        result.mergedBy = nil
        result.mergeError = nil
        result.mergeSeconds = nil
        result.mergeUsage = nil
        guard config.merger != .off, !nonEmpty.isEmpty else { return result }

        progress(.merging(model: config.mergeModel))
        let start = Date()
        do {
            // Empty transcripts stay in: a model that heard nothing is evidence that the others hallucinated.
            let output = try await MergeRunner(config: config).run(result.candidates.filter { $0.text != nil })
            result.text = output.text
            result.mergeUsage = output.usage
            result.mergedBy = config.mergeModel
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            result.mergeError = error.localizedDescription
        }
        result.mergeSeconds = Date().timeIntervalSince(start)
        try Task.checkCancellation()
        return result
    }
}

/// Saved recordings and results in `~/Library/Application Support/Transcribator/history`.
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

    public static func save(_ result: TranscriptionResult, in entry: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try? encoder.encode(result).write(to: entry.appendingPathComponent("result.json"))
        try? Data(result.text.utf8).write(to: entry.appendingPathComponent("text.txt"))
    }

    public static func prune(keeping limit: Int) {
        let fm = FileManager.default
        guard limit > 0, let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        let sorted = entries.filter(\.hasDirectoryPath).sorted { $0.lastPathComponent > $1.lastPathComponent }
        for entry in sorted.dropFirst(limit) { try? fm.removeItem(at: entry) }
    }
}
