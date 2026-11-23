import AVFoundation

@MainActor
final class Recorder {
    enum Failure: LocalizedError {
        case couldNotStart
        var errorDescription: String? { "Не удалось начать запись." }
    }

    private var recorder: AVAudioRecorder?

    func start(to url: URL) throws {
        try activateSession()
        let session = AVAudioSession.sharedInstance()

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000,
        ]
        let recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder.isMeteringEnabled = true
        guard recorder.record() else {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            throw Failure.couldNotStart
        }
        self.recorder = recorder
    }

    /// A non-mixable session pauses the user's music while recording; deactivating with
    /// notifyOthersOnDeactivation lets it resume. iOS refuses a non-mixable session to a background app
    /// (`cannotInterruptOthers`), which is how the Action Button runs the intent, so then the session mixes:
    /// music gets quieter and spoken audio pauses. AirPods record through their own mic either way.
    private func activateSession() throws {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .default, options: [.allowBluetoothHFP])
            try session.setActive(true)
        } catch {
            try session.setCategory(.playAndRecord, mode: .default, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers, .allowBluetoothHFP])
            try session.setActive(true)
        }
    }

    /// Current input level, 0…1: average power from -50 dB (silence) to 0 dB.
    func level() -> Double {
        guard let recorder else { return 0 }
        recorder.updateMeters()
        return min(max((Double(recorder.averagePower(forChannel: 0)) + 50) / 50, 0), 1)
    }

    /// Stops the recording and returns its duration.
    func stop() -> TimeInterval {
        let duration = recorder?.currentTime ?? 0
        recorder?.stop()
        recorder = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        return duration
    }
}
