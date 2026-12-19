// Microphone capture for live mode: PCM16 24 kHz mono chunks for the CLI, and an AAC copy in the history.
#if canImport(AVFoundation)
import AVFoundation
import os

/// PCM16 mono at this rate goes to `transcribator live --stdin`.
public let liveSampleRate = 24_000.0

/// Converts captured audio to PCM16 24 kHz mono chunks for the session and saves it to an AAC file.
public final class LiveAudioInput: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let outputFormat: AVAudioFormat
    private let ratio: Double
    private var file: AVAudioFile?
    private let lock = OSAllocatedUnfairLock()
    private let onChunk: @Sendable (Data) -> Void

    public init(inputFormat: AVAudioFormat, savingTo url: URL?, onChunk: @escaping @Sendable (Data) -> Void) throws {
        guard inputFormat.sampleRate > 0,
              let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: liveSampleRate, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat)
        else { throw TranscribatorError.audio("Unsupported audio input format \(inputFormat).") }
        self.converter = converter
        self.outputFormat = outputFormat
        self.ratio = liveSampleRate / inputFormat.sampleRate
        self.onChunk = onChunk
        if let url {
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: liveSampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 48_000,
            ]
            file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatInt16, interleaved: true)
        }
    }

    public func process(_ buffer: AVAudioPCMBuffer) {
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        lock.withLockUnchecked {
            converter.convert(to: output, error: &error) { _, status in
                if supplied {
                    status.pointee = .noDataNow
                    return nil
                }
                supplied = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, output.frameLength > 0 else { return }
            try? file?.write(from: output)
        }
        guard error == nil, output.frameLength > 0, let samples = output.int16ChannelData else { return }
        onChunk(Data(bytes: samples[0], count: Int(output.frameLength) * 2))
    }

    public func close() {
        lock.withLockUnchecked {
            file?.close()
            file = nil
        }
    }

    /// Feeds an audio file through the same path as the microphone, at real-time speed. Used for testing.
    public func stream(_ url: URL) async throws {
        let source = try AVAudioFile(forReading: url)
        let frames: AVAudioFrameCount = 2048
        while source.framePosition < source.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: frames) else { break }
            try source.read(into: buffer, frameCount: frames)
            process(buffer)
            try await Task.sleep(for: .seconds(Double(buffer.frameLength) / source.processingFormat.sampleRate))
        }
    }
}

/// Captures the default input device for a live session.
public final class LiveMicrophone: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private var input: LiveAudioInput?

    public init() {}

    public func start(savingTo url: URL?, onChunk: @escaping @Sendable (Data) -> Void) throws {
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        let input = try LiveAudioInput(inputFormat: format, savingTo: url, onChunk: onChunk)
        self.input = input
        node.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in input.process(buffer) }
        engine.prepare()
        try engine.start()
    }

    public func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        input?.close()
        input = nil
    }
}
#endif
