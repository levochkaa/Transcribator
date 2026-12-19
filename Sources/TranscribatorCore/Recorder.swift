// Microphone and audio-engine code: macOS only (record and live).
#if canImport(AVFoundation)
import AVFoundation

/// Records the default input device to AAC mono 16 kHz, the rate the transcription models use.
@MainActor
public final class Recorder {
    private var recorder: AVAudioRecorder?
    public private(set) var url: URL?
    public private(set) var startedAt: Date?

    public init() {}

    public var isRecording: Bool { recorder?.isRecording ?? false }

    public var level: Float {
        guard let recorder, recorder.isRecording else { return 0 }
        recorder.updateMeters()
        return recorder.averagePower(forChannel: 0)
    }

    public static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    public func start(to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48_000,
        ]
        let recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder.isMeteringEnabled = true
        guard recorder.record() else {
            throw TranscribatorError.audio("Cannot start recording. Check microphone access.")
        }
        self.recorder = recorder
        self.url = url
        startedAt = Date()
    }

    /// Stops recording and returns the file and its duration.
    @discardableResult
    public func stop() -> (url: URL, duration: TimeInterval)? {
        guard let recorder, let url else { return nil }
        let duration = recorder.currentTime
        recorder.stop()
        self.recorder = nil
        self.url = nil
        startedAt = nil
        return (url, duration)
    }
}
#endif
