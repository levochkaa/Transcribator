// Microphone and audio-engine code: macOS only (record and live).
#if canImport(AVFoundation)
import AVFoundation
import os

/// Streams PCM16 24 kHz mono audio to an OpenAI Realtime transcription session and reports text as it is recognized.
/// The whole recording is one turn: deltas only append, and their concatenation equals the final transcript.
public actor LiveSession {
    public static let sampleRate = 24_000.0

    private let config: Config
    private let apiKey: String
    private let onDelta: @Sendable (String) -> Void
    private var socket: URLSessionWebSocketTask?
    private let outgoing: AsyncStream<String>
    private let outgoingContinuation: AsyncStream<String>.Continuation
    private var transcript = ""
    private var final: String?
    private var failure: Error?
    private var waiter: CheckedContinuation<String, Error>?

    public init(config: Config, onDelta: @escaping @Sendable (String) -> Void) throws {
        self.config = config
        self.apiKey = try config.apiKey()
        self.onDelta = onDelta
        (outgoing, outgoingContinuation) = AsyncStream.makeStream(of: String.self)
    }

    /// Opens the socket and configures the session. Audio appended before the connection is up is queued.
    public func start() {
        var request = URLRequest(url: URL(string: "wss://api.openai.com/v1/realtime?intent=transcription")!)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let socket = URLSession.shared.webSocketTask(with: request)
        self.socket = socket
        socket.resume()

        var transcription: [String: Any] = ["model": config.liveModel]
        if let languages = config.liveLanguages, !languages.isEmpty { transcription["languages"] = languages }
        if let delay = config.liveDelay { transcription["delay"] = delay }
        if let prompt = config.prompt, !prompt.isEmpty { transcription["prompt"] = prompt }
        let session: [String: Any] = [
            "type": "transcription",
            "audio": ["input": [
                "format": ["type": "audio/pcm", "rate": Int(Self.sampleRate)],
                "transcription": transcription,
                // The live models do not support server VAD; the client commits the turn.
                "turn_detection": NSNull(),
            ]],
        ]
        enqueue(["type": "session.update", "session": session])

        let messages = outgoing
        Task { [weak self] in
            for await message in messages {
                do {
                    try await socket.send(.string(message))
                } catch {
                    await self?.fail(error)
                    return
                }
            }
        }
        Task { [weak self] in
            while true {
                do {
                    let message = try await socket.receive()
                    guard case .string(let text) = message else { continue }
                    await self?.handle(text)
                } catch {
                    await self?.fail(error)
                    return
                }
            }
        }
    }

    public nonisolated func append(_ pcm16: Data) {
        enqueue(["type": "input_audio_buffer.append", "audio": pcm16.base64EncodedString()])
    }

    /// Commits the turn and waits for the final transcript.
    public func finish(timeout: TimeInterval = 15) async throws -> String {
        if let final { return final }
        if let failure { throw failure }
        enqueue(["type": "input_audio_buffer.commit"])
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            await self?.fail(TranscribatorError.api(model: "live", status: 0, message: "No final transcript after \(Int(timeout)) s"))
        }
        let text = try await withCheckedThrowingContinuation { waiter = $0 }
        close()
        return text
    }

    public func cancel() {
        close()
        waiter?.resume(throwing: CancellationError())
        waiter = nil
    }

    /// Text received so far.
    public var text: String { transcript }

    private nonisolated func enqueue(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        outgoingContinuation.yield(String(decoding: data, as: UTF8.self))
    }

    private func close() {
        outgoingContinuation.finish()
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
    }

    private func handle(_ text: String) {
        guard let event = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return }
        switch event["type"] as? String {
        case "conversation.item.input_audio_transcription.delta":
            guard let delta = event["delta"] as? String, !delta.isEmpty else { return }
            transcript += delta
            onDelta(delta)
        case "conversation.item.input_audio_transcription.completed":
            let value = (event["transcript"] as? String ?? transcript).trimmingCharacters(in: .whitespacesAndNewlines)
            final = value
            waiter?.resume(returning: value)
            waiter = nil
        case "conversation.item.input_audio_transcription.failed", "error":
            let error = event["error"] as? [String: Any]
            fail(TranscribatorError.api(model: config.liveModel, status: 0, message: error?["message"] as? String ?? text))
        default:
            break
        }
    }

    private func fail(_ error: Error) {
        guard final == nil else { return }
        if failure == nil { failure = error }
        waiter?.resume(throwing: error)
        waiter = nil
    }
}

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
              let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: LiveSession.sampleRate, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat)
        else { throw TranscribatorError.audio("Unsupported audio input format \(inputFormat).") }
        self.converter = converter
        self.outputFormat = outputFormat
        self.ratio = LiveSession.sampleRate / inputFormat.sampleRate
        self.onChunk = onChunk
        if let url {
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: LiveSession.sampleRate,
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
