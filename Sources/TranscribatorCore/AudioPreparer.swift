import Foundation

/// Converts files the API does not accept and splits long recordings into chunks the models can take.
enum AudioPreparer {
    static let supportedExtensions: Set<String> = ["flac", "mp3", "mp4", "mpeg", "mpga", "m4a", "ogg", "wav", "webm"]
    /// `gpt-4o-transcribe` rejects audio longer than 1500 s; uploads are capped at 25 MB.
    static let maxDuration: TimeInterval = 1400
    static let maxBytes = 24 * 1024 * 1024
    static let chunkDuration = 600

    /// Returns the files to upload, in order. Temporary files go to `workDir`.
    static func prepare(_ url: URL, workDir: URL) async throws -> [URL] {
        let ext = url.pathExtension.lowercased()
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let duration = await probeDuration(url)
        let needsSplit = size > maxBytes || (duration ?? 0) > maxDuration
        if supportedExtensions.contains(ext), !needsSplit { return [url] }

        guard let ffmpeg = Tools.find("ffmpeg") else {
            if supportedExtensions.contains(ext) { return [url] }
            throw TranscribatorError.audio("Unsupported format .\(ext) and ffmpeg is not installed (brew install ffmpeg).")
        }
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        var args = ["-hide_banner", "-loglevel", "error", "-y", "-i", url.path, "-vn", "-ac", "1", "-ar", "16000", "-c:a", "aac", "-b:a", "48k"]
        let pattern: URL
        if needsSplit {
            pattern = workDir.appendingPathComponent("chunk-%03d.m4a")
            args += ["-f", "segment", "-segment_time", "\(chunkDuration)", "-reset_timestamps", "1", pattern.path]
        } else {
            pattern = workDir.appendingPathComponent("audio.m4a")
            args.append(pattern.path)
        }
        let result = try await Subprocess.run(ffmpeg, args, timeout: 600)
        guard result.status == 0 else {
            throw TranscribatorError.audio("ffmpeg failed: \(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        if !needsSplit { return [pattern] }
        let chunks = try FileManager.default.contentsOfDirectory(at: workDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("chunk-") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !chunks.isEmpty else { throw TranscribatorError.audio("ffmpeg produced no chunks for \(url.path).") }
        return chunks
    }

    static func probeDuration(_ url: URL) async -> TimeInterval? {
        guard let ffprobe = Tools.find("ffprobe") else { return nil }
        let args = ["-v", "error", "-show_entries", "format=duration", "-of", "default=noprint_wrappers=1:nokey=1", url.path]
        guard let result = try? await Subprocess.run(ffprobe, args, timeout: 30), result.status == 0 else { return nil }
        return TimeInterval(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
