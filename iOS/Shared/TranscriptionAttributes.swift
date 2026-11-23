import ActivityKit
import Foundation

struct TranscriptionAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        enum Phase: String, Codable, Hashable {
            case recording, transcribing, done, empty, failed
        }

        var phase: Phase
        var startedAt: Date
        var duration: TimeInterval = 0
        /// Text preview when done, error message when failed.
        var text: String?
        /// Recent microphone levels while recording, 0…1, oldest first, one per 0.25 s.
        var levels: [Double] = []
    }
}

extension TranscriptionAttributes.ContentState {
    /// Level bars in the Live Activity.
    static let levelCount = 20

    /// Activity content is limited to 4 KB, so long transcripts are cut.
    static func preview(_ text: String) -> String {
        text.count > 280 ? String(text.prefix(280)) + "…" : text
    }
}
