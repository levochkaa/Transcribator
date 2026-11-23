import AppIntents

// Buttons in the Live Activity. The system runs LiveActivityIntent.perform() in the app process,
// so the widget extension compiles these types without the controller.

struct StopRecordingIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Остановить запись"
    static let isDiscoverable = false

    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await TranscriptionController.shared.stop()
        #endif
        return .result()
    }
}

struct CancelRecordingIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Отменить запись"
    static let isDiscoverable = false

    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await TranscriptionController.shared.cancel()
        #endif
        return .result()
    }
}

struct RetryTranscriptionIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Повторить распознавание"
    static let isDiscoverable = false

    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await TranscriptionController.shared.retryLastFailure()
        #endif
        return .result()
    }
}
