import AVFoundation
import Foundation
import Testing
@testable import TranscribatorCore

/// The app's side of the CLI, against the real CLI and models. Skipped without TRANSCRIBATOR_TEST_AUDIO.
struct CLITests {
    static let audio = ProcessInfo.processInfo.environment["TRANSCRIBATOR_TEST_AUDIO"].map(URL.init(fileURLWithPath:))

    @Test(.enabled(if: audio != nil))
    func transcribeReportsStagesAndSavesTheEntry() async throws {
        let entry = FileManager.default.temporaryDirectory.appendingPathComponent("transcribator-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: entry) }
        let stages = StageLog()
        let result = try await CLI.transcribe(Self.audio!, entry: entry) { stages.append($0) }
        #expect(!result.text.isEmpty)
        #expect(!result.candidates.isEmpty)
        #expect(stages.names.contains("transcribing"))
        #expect(FileManager.default.fileExists(atPath: entry.appendingPathComponent("result.json").path))
    }

    @Test(.enabled(if: audio != nil))
    func liveStreamsPCMAndReturnsTheText() async throws {
        let entry = FileManager.default.temporaryDirectory.appendingPathComponent("transcribator-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: entry) }
        let deltas = StageLog()
        let live = try LiveCLI(entry: entry) { deltas.append(.merging(model: $0)) }
        // The same conversion path as the microphone, at real-time speed.
        let input = try LiveAudioInput(inputFormat: try AVAudioFile(forReading: Self.audio!).processingFormat, savingTo: nil) { live.append($0) }
        try await input.stream(Self.audio!)
        input.close()
        let text = try await live.finish()
        #expect(!text.isEmpty)
        #expect(!deltas.names.isEmpty)
    }

    @Test func aFailingRunThrowsTheCLIsMessage() async throws {
        await #expect(throws: TranscribatorError.self) {
            _ = try await CLI.transcribe(URL(fileURLWithPath: "/nonexistent.ogg"), entry: FileManager.default.temporaryDirectory) { _ in }
        }
    }
}

final class StageLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stages: [Stage] = []
    func append(_ stage: Stage) { lock.withLock { stages.append(stage) } }
    var names: [String] {
        lock.withLock {
            stages.map {
                switch $0 {
                case .preparing: "preparing"
                case .transcribing: "transcribing"
                case .merging: "merging"
                }
            }
        }
    }
}
