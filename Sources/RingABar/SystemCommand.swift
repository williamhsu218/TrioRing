import Foundation
import os

/// Runs a macOS command line tool and returns what it printed.
///
/// No thread waits for the tool, so a slow one cannot hold up unrelated work.
enum SystemCommand {
    /// Nil when the tool cannot start, fails, runs past `timeout`, or prints nothing or more than `limit` bytes.
    static func output(of path: String, _ arguments: [String], limit: Int = 256 * 1024,
                       timeout: TimeInterval = 4) async -> Data? {
        // A file, unlike a pipe, never fills up and stalls the tool.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            return nil
        }
        defer { try? FileManager.default.removeItem(at: url) }
        guard let output = try? FileHandle(forUpdating: url) else { return nil }
        defer { try? output.close() }

        guard await run(path, arguments, output: output, timeout: timeout) else { return nil }
        do {
            try output.seek(toOffset: 0)
            guard let data = try output.read(upToCount: limit + 1), !data.isEmpty, data.count <= limit else { return nil }
            return data
        } catch {
            return nil
        }
    }

    private static func run(_ path: String, _ arguments: [String], output: FileHandle, timeout: TimeInterval) async -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        return await withCheckedContinuation { continuation in
            // Exit and timeout race; the first one answers.
            let waiting = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(initialState: continuation)
            let finish: @Sendable (Bool) -> Void = { succeeded in
                waiting.withLock { current in
                    defer { current = nil }
                    return current
                }?.resume(returning: succeeded)
            }
            process.terminationHandler = { finish($0.terminationReason == .exit && $0.terminationStatus == 0) }
            do {
                try process.run()
            } catch {
                finish(false)
                return
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                if process.isRunning { process.terminate() }
                finish(false)
            }
        }
    }
}
