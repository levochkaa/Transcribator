import AppIntents

/// The Action Button entry point: the first press starts recording, the next one stops it and copies the text.
/// AudioRecordingIntent alone can't start a Live Activity from the background ("Target is not foreground"),
/// and iOS kills an AudioRecordingIntent that records without one, so it is also a LiveActivityIntent.
struct ToggleRecordingIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Транскрибировать"
    static let description = IntentDescription("Начинает запись. Повторный запуск останавливает её, распознаёт речь и копирует текст.")
    static let supportedModes: IntentModes = .background

    func perform() async throws -> some IntentResult {
        try await TranscriptionController.shared.toggle()
        return .result()
    }
}

struct TranscribatorShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ToggleRecordingIntent(),
            phrases: [
                "Транскрибировать в \(.applicationName)",
                "Диктовка в \(.applicationName)",
            ],
            shortTitle: "Транскрибировать",
            systemImageName: "waveform"
        )
    }
}
