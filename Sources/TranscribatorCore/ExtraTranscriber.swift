import Foundation

/// A transcription model that is not an OpenAI API model and needs no API key.
///
/// The repository has none. Files in a local `Sources/TranscribatorCore/Private/` folder, which git ignores,
/// can add some with an `@objc(TranscribatorExtraModels)` class that conforms to `ExtraTranscriberProvider`.
/// It is looked up at runtime, so the build works the same with and without the folder.
protocol ExtraTranscriber: Sendable {
    var model: String { get }
    /// Title of the model's toggle in the menu bar app. The model name when `nil`.
    var title: String? { get }
    func transcribe(file: URL, language: String?, workDir: URL) async throws -> String
}

protocol ExtraTranscriberProvider: NSObject {
    static var transcribers: [any ExtraTranscriber] { get }
}

enum ExtraTranscribers {
    /// Without the Objective-C runtime (Linux) the class has no `@objc` name, only its module-qualified one.
    #if canImport(ObjectiveC)
    private static let className = "TranscribatorExtraModels"
    #else
    private static let className = "TranscribatorCore.TranscribatorExtraModels"
    #endif

    static let all: [any ExtraTranscriber] =
        (NSClassFromString(className) as? any ExtraTranscriberProvider.Type)?.transcribers ?? []

    static func named(_ model: String) -> (any ExtraTranscriber)? {
        all.first { $0.model == model }
    }
}
