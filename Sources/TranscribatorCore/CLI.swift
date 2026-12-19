import Foundation

/// The Rust `transcribator` CLI does the transcription, the merge, the live session and the settings sync;
/// the app records, shows the menu, and pastes. The CLI sits in the app bundle at `Contents/Helpers`.
public enum CLI {
    public struct Model: Decodable, Sendable {
        public var id: String
        public var title: String
    }

    public static var executable: String? {
        if let path = ProcessInfo.processInfo.environment["TRANSCRIBATOR_CLI"], !path.isEmpty { return path }
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/transcribator").path
        if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        return Tools.find("transcribator")
    }

    /// Known transcription models with their menu titles, from `transcribator models`. Read once per launch.
    public static let models: [Model] = {
        let fallback = ["gpt-transcribe", "gpt-4o-transcribe", "gpt-4o-mini-transcribe", "whisper-1"].map { Model(id: $0, title: $0) }
        guard let executable else { return fallback }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["models"]
        process.environment = Tools.environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return fallback }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (try? JSONDecoder().decode([Model].self, from: data)) ?? fallback
    }()

    /// Transcribes `audio` and saves the result in `entry`. `stage` gets the CLI's progress.
    public static func transcribe(_ audio: URL, entry: URL, stage: @escaping @Sendable (Stage) -> Void) async throws -> TranscriptionResult {
        let run = try ProcessRun(["--json", "--events", "--entry", entry.path, audio.path], onEvent: { line in
            guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return false }
            switch event["stage"] as? String {
            case "preparing": stage(.preparing)
            case "transcribing": stage(.transcribing(models: (event["models"] as? [String])?.count ?? 1))
            case "merging": stage(.merging(model: event["model"] as? String ?? "merge model"))
            default: return false
            }
            return true
        })
        let output = try await run.wait()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard output.status == 0, let result = (try? decoder.decode([TranscriptionResult].self, from: output.stdout))?.first else {
            throw TranscribatorError.cli(output.errorMessage)
        }
        return result
    }

    /// Syncs the shared settings with the server. Returns the keys that changed locally.
    public static func sync() async throws -> [String] {
        let output = try await ProcessRun(["sync", "--json"]).wait()
        struct Report: Decodable { let pulled: [String] }
        guard output.status == 0, let report = try? JSONDecoder().decode(Report.self, from: output.stdout) else {
            throw TranscribatorError.cli("Sync: \(output.errorMessage)")
        }
        return report.pulled
    }
}

/// One run of the CLI. stderr lines that `onEvent` does not consume count as error output.
final class ProcessRun: @unchecked Sendable {
    struct Output {
        var status: Int32
        var stdout: Data
        var stderr: String

        /// The CLI's error output without its `transcribator: ` and file-name prefixes.
        var errorMessage: String {
            var text = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix("transcribator: ") { text.removeFirst("transcribator: ".count) }
            if let colon = text.range(of: ": "), !text[..<colon.lowerBound].contains(" "), text[..<colon.lowerBound].contains(".") {
                text = String(text[colon.upperBound...])
            }
            return text.isEmpty ? "transcribator exited with \(status)" : text
        }
    }

    let process = Process()
    private let lock = NSLock()
    private var stdout = Data()
    private var stderrText = ""
    private var stderrBuffer = Data()
    /// Bytes of stdout after its last newline; readability handlers run one at a time per pipe.
    private var stdoutBuffer = Data()
    private let group = DispatchGroup()

    init(_ arguments: [String], stdin: Pipe? = nil, onStdoutLine: (@Sendable (String) -> Void)? = nil, onEvent: (@Sendable (String) -> Bool)? = nil) throws {
        guard let executable = CLI.executable else {
            throw TranscribatorError.cli("The transcribator CLI is missing from the app bundle and ~/.local/bin.")
        }
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = Tools.environment
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = stdin ?? FileHandle.nullDevice
        group.enter()
        out.fileHandleForReading.readabilityHandler = { [unowned self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                group.leave()
                return
            }
            lock.withLock { stdout.append(data) }
            guard let onStdoutLine else { return }
            stdoutBuffer.append(data)
            while let newline = stdoutBuffer.firstIndex(of: 0x0A) {
                let line = String(decoding: stdoutBuffer[..<newline], as: UTF8.self)
                stdoutBuffer.removeSubrange(...newline)
                onStdoutLine(line)
            }
        }
        group.enter()
        err.fileHandleForReading.readabilityHandler = { [unowned self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                if !stderrBuffer.isEmpty { consume(String(decoding: stderrBuffer, as: UTF8.self), onEvent) }
                group.leave()
                return
            }
            stderrBuffer.append(data)
            while let newline = stderrBuffer.firstIndex(of: 0x0A) {
                let line = String(decoding: stderrBuffer[..<newline], as: UTF8.self)
                stderrBuffer.removeSubrange(...newline)
                consume(line, onEvent)
            }
        }
        group.enter()
        process.terminationHandler = { [group] _ in group.leave() }
        try process.run()
    }

    private func consume(_ line: String, _ onEvent: (@Sendable (String) -> Bool)?) {
        if onEvent?(line) == true { return }
        lock.withLock { stderrText += line + "\n" }
    }

    /// Waits for the process and both pipes. Cancelling the task terminates the process.
    func wait() async throws -> Output {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                group.notify(queue: .global()) { continuation.resume() }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        try Task.checkCancellation()
        return lock.withLock { Output(status: process.terminationStatus, stdout: stdout, stderr: stderrText) }
    }

    func terminate() {
        if process.isRunning { process.terminate() }
    }
}

/// `transcribator live --stdin --json`: the app writes PCM16 24 kHz mono to stdin, the CLI streams it to
/// the live model and prints each delta, then the final text, as JSON lines.
public final class LiveCLI: @unchecked Sendable {
    private let input = Pipe()
    private let writes = DispatchQueue(label: "com.levochkaa.Transcribator.live-input")
    private let run: ProcessRun
    private let finalBox = FinalBox()

    public init(entry: URL, onDelta: @escaping @Sendable (String) -> Void) throws {
        let finalBox = finalBox
        run = try ProcessRun(["live", "--stdin", "--json", "--entry", entry.path], stdin: input, onStdoutLine: { line in
            guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return }
            if let delta = event["delta"] as? String { onDelta(delta) }
            if let text = event["text"] as? String { finalBox.set(text) }
        })
    }

    /// Queues microphone audio; writing happens off the audio thread.
    public func append(_ pcm16: Data) {
        writes.async { [input] in try? input.fileHandleForWriting.write(contentsOf: pcm16) }
    }

    /// Ends the audio and waits for the final transcript.
    public func finish() async throws -> String {
        await withCheckedContinuation { continuation in
            writes.async { [input] in
                try? input.fileHandleForWriting.close()
                continuation.resume()
            }
        }
        let output = try await run.wait()
        if let text = finalBox.value { return text }
        throw TranscribatorError.cli(output.errorMessage)
    }

    public func cancel() {
        run.terminate()
        writes.async { [input] in try? input.fileHandleForWriting.close() }
    }
}

private final class FinalBox: @unchecked Sendable {
    private let lock = NSLock()
    private var text: String?
    func set(_ value: String) { lock.withLock { text = value } }
    var value: String? { lock.withLock { text } }
}
