import Foundation
import os

struct SubprocessResult: Sendable {
    var status: Int32
    var stdout: String
    var stderr: String
    var timedOut: Bool
}

enum Subprocess {
    /// Runs a tool and returns its stdout and stderr. Output goes through files, so a chatty child
    /// cannot block on a full pipe. The child is terminated when the timeout expires or the task is cancelled.
    static func run(
        _ executable: String,
        _ arguments: [String],
        stdin: String? = nil,
        currentDirectory: URL? = nil,
        timeout: TimeInterval
    ) async throws -> SubprocessResult {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("transcribator-\(UUID().uuidString)")
        let outURL = base.appendingPathExtension("out")
        let errURL = base.appendingPathExtension("err")
        fm.createFile(atPath: outURL.path, contents: nil)
        fm.createFile(atPath: errURL.path, contents: nil)
        defer {
            try? fm.removeItem(at: outURL)
            try? fm.removeItem(at: errURL)
        }
        let out = try FileHandle(forWritingTo: outURL)
        let err = try FileHandle(forWritingTo: errURL)
        defer {
            try? out.close()
            try? err.close()
        }

        let timedOut = OSAllocatedUnfairLock(initialState: false)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = Tools.environment
        process.currentDirectoryURL = currentDirectory
        process.standardOutput = out
        process.standardError = err
        let input = Pipe()
        process.standardInput = input

        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
                process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                    return
                }
                if let stdin { input.fileHandleForWriting.write(Data(stdin.utf8)) }
                try? input.fileHandleForWriting.close()
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    if process.isRunning {
                        timedOut.withLock { $0 = true }
                        process.terminate()
                    }
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }

        return SubprocessResult(
            status: status,
            stdout: (try? String(contentsOf: outURL, encoding: .utf8)) ?? "",
            stderr: (try? String(contentsOf: errURL, encoding: .utf8)) ?? "",
            timedOut: timedOut.withLock { $0 }
        )
    }
}
