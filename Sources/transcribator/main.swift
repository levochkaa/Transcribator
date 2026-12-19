#if canImport(AVFoundation)
import AVFoundation
import os
#endif
import Foundation
import TranscribatorCore

let usage = """
Usage:
  transcribator [options] <audio>...   Transcribe audio files
  transcribator record [options]       Record from the microphone until Enter, then transcribe
  transcribator live [--file AUDIO]    Stream the microphone to gpt-live-transcribe and print text while you
                                       speak; Enter stops. --file streams a file at real-time speed instead
  transcribator merge [options] <result.json|entry>...
                                       Merge the saved transcripts of a history entry again
  transcribator config                 Show the config path, effective settings, and sync status
  transcribator sync                   Sync the shared settings with the server in syncURL

Each file goes to every enabled model in parallel. Then Codex (Luna) or Claude (Haiku)
turns the transcripts into the final text, also when only one model is enabled.

Options:
  -m, --models LIST    Comma-separated models (default: \(Config.defaultModels.joined(separator: ",")))
  -l, --language CODE  Language hint, e.g. ru
  -p, --prompt TEXT    Hint for the transcription models (can bias them toward wrong words)
  -x, --context TEXT   Vocabulary and context for the merge model only
      --merger NAME    codex, claude, or off (default: codex)
      --no-merge       Same as --merger off: run only the first enabled model, as is
      --merge-model M  Model for the selected merger (defaults: gpt-6-luna, claude-haiku-5-5)
      --effort LEVEL   Reasoning effort for the merge (default: medium)
  -v, --verbose        Print each model's transcript and timings to stderr
      --json           Print full results as JSON
  -c, --copy           Copy the final text to the clipboard
  -h, --help           Show this help

Config: \(Config.fileURL.path)
History: \(History.directory.path)
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("transcribator: \(message)\n".utf8))
    exit(1)
}

func log(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

struct Options: Sendable {
    var config: Config
    var command = "transcribe"
    var files: [String] = []
    var liveFile: String?
    var verbose = false
    var json = false
    var copy = false
}

func parseOptions() -> Options {
    var options: Options
    do { options = Options(config: try Config.load()) } catch { fail(error.localizedDescription) }
    var arguments = Array(CommandLine.arguments.dropFirst())
    if let first = arguments.first, ["record", "live", "merge", "config", "sync"].contains(first) {
        options.command = first
        arguments.removeFirst()
    }
    var iterator = arguments.makeIterator()
    func value(for option: String) -> String {
        guard let value = iterator.next() else { fail("\(option) needs a value") }
        return value
    }
    var mergeModel: String?
    var mergeEffort: String?
    while let arg = iterator.next() {
        switch arg {
        case "-h", "--help": print(usage); exit(0)
        case "-m", "--models": options.config.models = value(for: arg).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        case "-l", "--language": options.config.language = value(for: arg)
        case "-p", "--prompt": options.config.prompt = value(for: arg)
        case "-x", "--context": options.config.context = value(for: arg)
        case "--merger":
            let name = value(for: arg)
            guard let merger = Merger(rawValue: name) else { fail("unknown merger \(name), use codex, claude, or off") }
            options.config.merger = merger
        case "--no-merge": options.config.merger = .off
        case "--merge-model": mergeModel = value(for: arg)
        case "--effort": mergeEffort = value(for: arg)
        case "-v", "--verbose": options.verbose = true
        case "--json": options.json = true
        case "-c", "--copy": options.copy = true
        case "--file": options.liveFile = value(for: arg)
        case let option where option.hasPrefix("-") && option.count > 1: fail("unknown option \(option)\n\n\(usage)")
        default: options.files.append(arg)
        }
    }
    // Model and effort apply to whichever merger is selected, regardless of option order.
    if let mergeModel { options.config.setMergeModel(mergeModel) }
    if let mergeEffort { options.config.setMergeEffort(mergeEffort) }
    return options
}

let options = parseOptions()
let config = options.config

if options.command == "config" {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var shown = config
    if shown.syncToken != nil { shown.syncToken = "<set>" }
    print("# \(Config.fileURL.path)")
    if let syncURL = config.syncURL, config.syncEnabled {
        let synced = SettingsSync.lastSynced.map { "last synced \($0.formatted(date: .abbreviated, time: .standard))" } ?? "never synced"
        print("# sync: \(syncURL), \(synced)")
    } else {
        print("# sync: off (set syncURL and syncToken)")
    }
    print(String(decoding: try encoder.encode(shown), as: UTF8.self))
    exit(0)
}

if options.command == "sync" {
    do {
        guard let report = try await SettingsSync.run() else { fail("sync is off. Set syncURL and syncToken in \(Config.fileURL.path).") }
        if report.pulled.isEmpty, report.pushed.isEmpty { log("Already in sync.") }
        if !report.pulled.isEmpty { log("From the server: \(report.pulled.joined(separator: ", "))") }
        if !report.pushed.isEmpty { log("To the server: \(report.pushed.joined(separator: ", "))") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        print(String(decoding: try encoder.encode(report.settings), as: UTF8.self))
    } catch {
        fail(error.localizedDescription)
    }
    exit(0)
}

func report(_ result: TranscriptionResult, verbose: Bool) {
    guard verbose else { return }
    log("--- \(result.source)")
    for candidate in result.candidates {
        let time = String(format: "%.1fs", candidate.seconds)
        if let text = candidate.text {
            log("[\(candidate.model), \(time)] \(text)")
        } else {
            log("[\(candidate.model), \(time)] ERROR: \(candidate.error ?? "")")
        }
    }
    if let model = result.mergedBy {
        var line = "[merged by \(model), \(String(format: "%.1fs", result.mergeSeconds ?? 0))"
        if let usage = result.mergeUsage {
            line += ", \(usage.inputTokens) in (\(usage.cachedInputTokens) cached), \(usage.outputTokens) out"
            if let cost = usage.costUSD { line += String(format: ", API price $%.4f", cost) }
        }
        log(line + "]")
    } else if let error = result.mergeError {
        log("[merge failed, using \(result.candidates.first { $0.text?.isEmpty == false }?.model ?? "first model")] \(error)")
    }
}

func transcribe(_ url: URL, entry: URL?, options: Options) async throws -> TranscriptionResult {
    let config = options.config
    let verbose = options.verbose
    let result = try await Pipeline(config: config).run(url) { stage in
        guard verbose else { return }
        switch stage {
        case .preparing: break
        case .transcribing: log("Transcribing \(url.lastPathComponent) with \(config.activeModels.joined(separator: ", "))…")
        case .merging(let model): log("Merging \(url.lastPathComponent) with \(model)…")
        }
    }
    if let entry = entry ?? (try? History.newEntry()) {
        History.save(result, in: entry)
        History.prune(keeping: config.historyLimit)
    }
    if let error = result.mergeError, !verbose { log("transcribator: merge failed, printing the first model's text: \(error)") }
    return result
}

func output(_ results: [(String, Result<TranscriptionResult, Error>)], options: Options) -> Never {
    var failed = false
    var texts: [String] = []
    if options.json {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let successes = results.compactMap { try? $0.1.get() }
        print(String(decoding: (try? encoder.encode(successes)) ?? Data(), as: UTF8.self))
        texts = successes.map(\.text)
    }
    for (name, result) in results {
        switch result {
        case .success(let value):
            report(value, verbose: options.verbose)
            if options.json { continue }
            if results.count > 1 { print("==> \(name) <==") }
            print(value.text)
            if results.count > 1 { print() }
            texts.append(value.text)
        case .failure(let error):
            failed = true
            log("transcribator: \(name): \(error.localizedDescription)")
        }
    }
    if options.copy, !texts.isEmpty {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pbcopy")
        let pipe = Pipe()
        process.standardInput = pipe
        try? process.run()
        pipe.fileHandleForWriting.write(Data(texts.joined(separator: "\n\n").utf8))
        try? pipe.fileHandleForWriting.close()
        process.waitUntilExit()
    }
    exit(failed ? 1 : 0)
}

#if canImport(AVFoundation)
if options.command == "record" {
    guard await Recorder.requestAccess() else { fail("microphone access denied. Allow it for your terminal in System Settings → Privacy & Security → Microphone.") }
    let entry: URL
    do { entry = try History.newEntry() } catch { fail(error.localizedDescription) }
    let recorder = Recorder()
    do { try recorder.start(to: entry.appendingPathComponent("audio.m4a")) } catch { fail(error.localizedDescription) }
    log("Recording… press Enter to stop.")
    _ = await Task.detached { readLine() }.value
    guard let (url, duration) = recorder.stop() else { fail("recording failed") }
    log(String(format: "Recorded %.1fs.", duration))
    do {
        output([(url.lastPathComponent, .success(try await transcribe(url, entry: entry, options: options)))], options: options)
    } catch {
        output([(url.lastPathComponent, .failure(error))], options: options)
    }
}

if options.command == "live" {
    let session: LiveSession
    do {
        let typed = OSAllocatedUnfairLock(initialState: false)
        session = try LiveSession(config: config) { delta in
            // The first delta starts with a space.
            let started = typed.withLock { value in defer { value = true }; return value }
            let text = started ? delta : String(delta.drop { $0.isWhitespace })
            FileHandle.standardOutput.write(Data(text.utf8))
        }
    } catch { fail(error.localizedDescription) }
    let entry = try? History.newEntry()
    await session.start()
    let start = Date()
    var microphone: LiveMicrophone?
    if let liveFile = options.liveFile {
        // Decode to 48 kHz stereo like a typical microphone, then use the microphone's conversion path.
        guard let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first(where: FileManager.default.isExecutableFile) else {
            fail("--file needs ffmpeg")
        }
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("transcribator-live-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wav) }
        let convert = Process()
        convert.executableURL = URL(fileURLWithPath: ffmpeg)
        convert.arguments = ["-v", "error", "-y", "-i", (liveFile as NSString).expandingTildeInPath, "-ac", "2", "-ar", "48000", wav.path]
        try convert.run()
        convert.waitUntilExit()
        guard convert.terminationStatus == 0 else { fail("cannot read \(liveFile)") }
        let format = try AVAudioFile(forReading: wav).processingFormat
        let input = try LiveAudioInput(inputFormat: format, savingTo: entry?.appendingPathComponent("audio.m4a")) { session.append($0) }
        try await input.stream(wav)
        input.close()
    } else {
        guard await Recorder.requestAccess() else { fail("microphone access denied. Allow it for your terminal in System Settings → Privacy & Security → Microphone.") }
        let mic = LiveMicrophone()
        do {
            try mic.start(savingTo: entry?.appendingPathComponent("audio.m4a")) { session.append($0) }
        } catch { fail(error.localizedDescription) }
        microphone = mic
        log("Listening… press Enter to stop.")
        _ = await Task.detached { readLine() }.value
        mic.stop()
    }
    _ = microphone
    do {
        let text = try await session.finish()
        FileHandle.standardOutput.write(Data("\n".utf8))
        let candidate = Candidate(model: config.liveModel, text: text, seconds: Date().timeIntervalSince(start))
        let result = TranscriptionResult(source: options.liveFile ?? "microphone", text: text, candidates: [candidate], createdAt: Date())
        if let entry { History.save(result, in: entry) }
        if options.verbose { log("[\(config.liveModel), \(String(format: "%.1fs", candidate.seconds))] final: \(text)") }
        exit(0)
    } catch {
        FileHandle.standardOutput.write(Data("\n".utf8))
        fail(error.localizedDescription)
    }
}
#else
if options.command == "record" || options.command == "live" {
    fail("\(options.command) needs the microphone, which this build has only on macOS")
}
#endif

guard !options.files.isEmpty else { print(usage); exit(1) }

if options.command == "merge" {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let pipeline = Pipeline(config: config)
    var results: [(String, Result<TranscriptionResult, Error>)] = []
    for path in options.files {
        var url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        if url.hasDirectoryPath { url.appendPathComponent("result.json") }
        do {
            let saved = try decoder.decode(TranscriptionResult.self, from: Data(contentsOf: url))
            results.append((url.deletingLastPathComponent().lastPathComponent, .success(try await pipeline.merge(saved))))
        } catch {
            results.append((url.path, .failure(error)))
        }
    }
    output(results, options: options)
}

let urls = options.files.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
for url in urls where !FileManager.default.fileExists(atPath: url.path) { fail("no such file: \(url.path)") }

// Each task returns its file's name: on Linux, reading the top-level `urls` after the group crashed.
let results = await withTaskGroup(of: (Int, String, Result<TranscriptionResult, Error>).self) { group in
    for (index, url) in urls.enumerated() {
        let name = url.lastPathComponent
        group.addTask {
            do { return (index, name, .success(try await transcribe(url, entry: nil, options: options))) } catch { return (index, name, .failure(error)) }
        }
    }
    var collected: [(Int, String, Result<TranscriptionResult, Error>)] = []
    for await result in group { collected.append(result) }
    return collected.sorted { $0.0 < $1.0 }.map { ($0.1, $0.2) }
}
output(results, options: options)
