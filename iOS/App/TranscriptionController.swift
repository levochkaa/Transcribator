import ActivityKit
import AVFoundation
import Observation
import os
import UIKit

/// Records, uploads, copies the result, and mirrors the state into the Live Activity.
@MainActor
@Observable
final class TranscriptionController {
    typealias ContentState = TranscriptionAttributes.ContentState

    enum State: Equatable {
        case idle
        case recording(since: Date)
        case transcribing
    }

    enum Failure: LocalizedError {
        case noMicrophone
        case noLiveActivity(String)

        var errorDescription: String? {
            switch self {
            case .noMicrophone: "Нет доступа к микрофону. Откройте Transcribator и разрешите запись."
            case .noLiveActivity(let reason): "Не удалось показать Live Activity, без неё iOS не даёт записывать в фоне: \(reason)"
            }
        }
    }

    static let shared = TranscriptionController()

    private(set) var state: State = .idle
    private let recorder = Recorder()
    private let history = HistoryStore.shared
    private var recordingID: UUID?
    private var meterTask: Task<Void, Never>?
    /// The recording's recent microphone levels, kept after it stops for the transcribing and empty views.
    private var levels: [Double] = []
    /// Activity isn't Sendable, so only its ID lives on the main actor.
    private var activityID: String?
    private let log = Logger(subsystem: "com.levochkaa.Transcribator.iOS", category: "controller")

    private init() {}

    func toggle() async throws {
        switch state {
        case .idle: try await start()
        case .recording: await stop()
        case .transcribing: break
        }
    }

    func start() async throws {
        guard state == .idle else { return }
        _ = try AppSettings.client()
        guard AVAudioApplication.shared.recordPermission == .granted else { throw Failure.noMicrophone }
        await endActivities()

        // AudioRecordingIntent requires a Live Activity for the whole recording, or iOS kills the app.
        // In the foreground the app can record without one, e.g. when Live Activities are off.
        let now = Date.now
        if let reason = startActivity(ContentState(phase: .recording, startedAt: now)),
           UIApplication.shared.applicationState != .active {
            throw Failure.noLiveActivity(reason)
        }

        let id = UUID()
        do {
            try recorder.start(to: history.audioURL(for: id))
        } catch {
            await endActivities()
            throw error
        }
        recordingID = id
        levels = []
        state = .recording(since: now)
        meterTask = Task { await meter(since: now) }
    }

    /// Stops recording and transcribes in the background, so the intent that called it returns at once.
    func stop() async {
        guard case .recording(let since) = state, let id = recordingID else { return }
        stopMeter()
        let duration = recorder.stop()
        recordingID = nil
        let entry = HistoryEntry(id: id, date: since, duration: duration)
        history.upsert(entry)
        state = .transcribing
        // Keeps the process alive after the intent returns, until the upload finishes.
        let task = UIApplication.shared.beginBackgroundTask(withName: "stop")
        Task { [levels] in
            await transcribe(entry, levels: levels)
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    func cancel() async {
        if case .recording = state, let id = recordingID {
            stopMeter()
            _ = recorder.stop()
            recordingID = nil
            history.delete([id])
            state = .idle
        }
        await endActivities()
    }

    func retryLastFailure() async {
        guard let entry = history.entries.first, entry.error != nil else {
            await endActivities()
            return
        }
        await retry(entry)
    }

    func retry(_ entry: HistoryEntry) async {
        guard state == .idle else { return }
        state = .transcribing
        await transcribe(entry)
    }

    /// Ends activities left from an earlier process, e.g. after a crash.
    func endStaleActivities() async {
        guard state == .idle else { return }
        await endActivities()
    }

    #if DEBUG
    /// `transcribator://debug/transcribe?file=<name in Documents>` runs a file through the same path as a recording.
    func debugTranscribe(fileNamed name: String) async {
        guard state == .idle else { return }
        let entry = HistoryEntry(date: .now, duration: 0)
        do {
            try FileManager.default.copyItem(at: URL.documentsDirectory.appending(path: name), to: history.audioURL(for: entry.id))
        } catch {
            log.error("debug copy failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        history.upsert(entry)
        state = .transcribing
        await transcribe(entry)
    }
    #endif

    // MARK: - Transcription

    /// `levels` are the recording's last microphone levels, empty on a retry.
    private func transcribe(_ entry: HistoryEntry, levels: [Double] = []) async {
        let task = UIApplication.shared.beginBackgroundTask(withName: "transcribe")
        defer { UIApplication.shared.endBackgroundTask(task) }

        let transcribing = ContentState(phase: .transcribing, startedAt: entry.date, duration: entry.duration, levels: levels)
        if activityID == nil { startActivity(transcribing) } else { await update(transcribing) }

        var entry = entry
        do {
            let text = try await AppSettings.client().transcribe(file: history.audioURL(for: entry.id))
            entry.text = text
            entry.error = nil
            history.upsert(entry)
            state = .idle
            if text.isEmpty {
                await showResult(ContentState(phase: .empty, startedAt: entry.date, duration: entry.duration, levels: levels))
            } else {
                UIPasteboard.general.string = text
                await showResult(ContentState(phase: .done, startedAt: entry.date, duration: entry.duration, text: ContentState.preview(text)))
            }
        } catch {
            log.error("transcription failed: \(error.localizedDescription, privacy: .public)")
            entry.error = error.localizedDescription
            history.upsert(entry)
            state = .idle
            // Stays on screen with Retry and Close buttons until the user picks one or starts a new recording.
            await update(ContentState(phase: .failed, startedAt: entry.date, duration: entry.duration, text: entry.error))
        }
    }

    private func showResult(_ state: ContentState) async {
        guard let id = activityID, let shown = Self.activity(id) else { return }
        let content = ActivityContent(state: state, staleDate: nil)
        await shown.update(content, alertConfiguration: AlertConfiguration(
            title: state.phase == .done ? "Скопировано" : "Речь не распознана",
            body: "\(state.text ?? "")",
            sound: .default
        ))
        try? await Task.sleep(for: .seconds(4))
        await shown.end(content, dismissalPolicy: .after(.now + 30))
        if activityID == id { activityID = nil }
    }

    // MARK: - Level meter

    /// How much audio each level bar in the Live Activity covers.
    private static let levelInterval: Duration = .milliseconds(250)
    /// iOS throttles Live Activities that update more often than about once a second.
    private static let levelsPerUpdate = 4

    /// Samples the microphone level while recording and sends the recent levels to the Live Activity,
    /// so it shows that sound reaches the app.
    private func meter(since: Date) async {
        // Each bar is the loudest of several samples, so short syllables still show.
        let samplesPerLevel = 5
        var peak = 0.0
        var samples = 0
        while !Task.isCancelled {
            try? await Task.sleep(for: Self.levelInterval / samplesPerLevel)
            // The state can change while sleeping; a late update would bring back the recording view.
            guard !Task.isCancelled, case .recording = state else { return }
            peak = max(peak, recorder.level())
            samples += 1
            guard samples % samplesPerLevel == 0 else { continue }
            levels = Array((levels + [(peak * 100).rounded() / 100]).suffix(ContentState.levelCount))
            peak = 0
            if samples % (samplesPerLevel * Self.levelsPerUpdate) == 0 {
                await update(ContentState(phase: .recording, startedAt: since, levels: levels))
            }
        }
    }

    private func stopMeter() {
        meterTask?.cancel()
        meterTask = nil
    }

    // MARK: - Live Activity

    /// Returns the reason when the activity could not start.
    @discardableResult
    private func startActivity(_ state: ContentState) -> String? {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            log.error("Live Activities are off for the app")
            return "Live Activities выключены в настройках."
        }
        do {
            activityID = try Activity.request(attributes: TranscriptionAttributes(), content: ActivityContent(state: state, staleDate: nil)).id
            return nil
        } catch {
            log.error("Live Activity failed: \(error.localizedDescription, privacy: .public)")
            return error.localizedDescription
        }
    }

    private func update(_ state: ContentState) async {
        guard let id = activityID, let activity = Self.activity(id) else { return }
        await activity.update(ActivityContent(state: state, staleDate: nil))
    }

    private func endActivities() async {
        activityID = nil
        for activity in Activity<TranscriptionAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    private nonisolated static func activity(_ id: String) -> Activity<TranscriptionAttributes>? {
        Activity<TranscriptionAttributes>.activities.first { $0.id == id }
    }
}
