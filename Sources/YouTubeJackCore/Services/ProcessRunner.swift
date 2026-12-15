import Darwin
import os
import Foundation

public struct ProcessResult: Sendable {
    public let exitCode: Int32
    public let stdoutData: Data
    public var stdout: String { String(decoding: stdoutData, as: UTF8.self) }
    public let stderr: String
}

public struct ProcessExecutionError: LocalizedError, Sendable {
    public let executable: String
    public let arguments: [String]
    public let exitCode: Int32
    public let stderr: String

    public var errorDescription: String? {
        let message = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if message.isEmpty {
            return L10n.string("%@ exited with code %d.", defaultValue: "\(executable) exited with code \(exitCode).")
        }
        return message
    }
}

public struct ProcessTimeoutError: LocalizedError, Sendable {
    public let executable: String
    public let timeout: TimeInterval

    public var errorDescription: String? {
        L10n.string("%@ did not finish within %lld seconds.", defaultValue: "\(executable) did not finish within \(Int(timeout)) seconds.")
    }
}

public final class ProcessRunner: Sendable {
    public init() {}

    /// Pass `nil` for `maxCollectedOutputBytes` when complete output is required, such as JSON.
    public func run(
        executablePath: String,
        arguments: [String],
        onStdoutLine: (@Sendable (String) -> Void)? = nil,
        onStderrLine: (@Sendable (String) -> Void)? = nil,
        onProcessStarted: ((Process) -> Void)? = nil,
        timeout: TimeInterval? = 120,
        maxCollectedOutputBytes: Int? = 1_048_576,
        collectOutput: Bool = true
    ) async throws -> ProcessResult {
        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()

        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try Task.checkCancellation()
        try process.run()
        onProcessStarted?(process)

        let lifetime = ProcessLifetime(process: process)
        let watchdog = timeout.map { _ in
            DispatchWorkItem { [weak lifetime] in lifetime?.interrupt() }
        }
        if let watchdog, let timeout {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0, timeout), execute: watchdog)
        }
        defer { watchdog?.cancel() }

        return try await withTaskCancellationHandler {
            async let stdout = readLines(
                from: stdoutPipe.fileHandleForReading, lifetime: lifetime,
                onLine: onStdoutLine,
                maxCollectedOutputBytes: maxCollectedOutputBytes,
                collectOutput: collectOutput
            )
            async let stderr = readLines(
                from: stderrPipe.fileHandleForReading, lifetime: lifetime,
                onLine: onStderrLine,
                maxCollectedOutputBytes: min(maxCollectedOutputBytes ?? 16_384, 16_384),
                collectOutput: true,
                keepRecentOutput: true
            )

            await waitForTermination(process)
            // A child can outlive its parent and keep stdout/stderr open.
            let drainLimit = DispatchWorkItem { [weak lifetime] in lifetime?.interrupt() }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2, execute: drainLimit)
            let stdoutValue = await stdout
            let stderrValue = String(decoding: await stderr, as: UTF8.self)
            drainLimit.cancel()
            let interrupted = lifetime.finish()
            try Task.checkCancellation()
            if interrupted {
                throw ProcessTimeoutError(executable: executablePath, timeout: timeout ?? 2)
            }
            let result = ProcessResult(
                exitCode: process.terminationStatus,
                stdoutData: stdoutValue,
                stderr: collectOutput ? stderrValue : ""
            )

            guard process.terminationStatus == 0 else {
                throw ProcessExecutionError(
                    executable: executablePath,
                    arguments: arguments,
                    exitCode: process.terminationStatus,
                    stderr: stderrValue
                )
            }
            return result
        } onCancel: {
            lifetime.interrupt()
        }
    }

    static func stop(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        let ownsGroup = getpgid(pid) == pid
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(300)) {
            // yt-dlp can leave an ffmpeg child holding the output pipes while it exits.
            if process.isRunning {
                kill(ownsGroup ? -pid : pid, SIGKILL)
            } else if ownsGroup, getpgid(pid) == -1 && errno == ESRCH {
                // A group with live children keeps its group ID reserved.
                kill(-pid, SIGKILL)
            }
        }
    }

    private func waitForTermination(_ process: Process) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let pending = OSAllocatedUnfairLock(initialState: Optional(continuation))
            let finish: @Sendable () -> Void = {
                pending.withLock { slot in
                    defer { slot = nil }
                    return slot
                }?.resume()
            }
            process.terminationHandler = { _ in finish() }
            if !process.isRunning { finish() }
        }
    }

    private func readLines(
        from fileHandle: FileHandle,
        lifetime: ProcessLifetime,
        onLine: (@Sendable (String) -> Void)?,
        maxCollectedOutputBytes: Int?,
        collectOutput: Bool,
        keepRecentOutput: Bool = false
    ) async -> Data {
        // Blocking pipe reads must not occupy Swift's cooperative executor.
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                var collected = Data()
                var buffer = Data()
                let maxLineBufferBytes = 262_144

                var descriptors = [
                    pollfd(fd: fileHandle.fileDescriptor, events: Int16(POLLIN), revents: 0),
                    pollfd(fd: lifetime.wakeReader.fileDescriptor, events: Int16(POLLIN), revents: 0)
                ]
                while true {
                    let ready = poll(&descriptors, 2, -1)
                    if ready < 0 && errno == EINTR { continue }
                    guard ready > 0, descriptors[1].revents == 0 else { break }
                    let data = fileHandle.availableData
                    if data.isEmpty {
                        break
                    }

                    if collectOutput, maxCollectedOutputBytes == nil {
                        collected.append(data)
                    } else if collectOutput, let maxCollectedOutputBytes, maxCollectedOutputBytes > 0 {
                        if keepRecentOutput {
                            // Failures usually appear at the end, after progress and warnings.
                            collected.append(contentsOf: data.suffix(maxCollectedOutputBytes))
                            if collected.count > maxCollectedOutputBytes {
                                collected.removeFirst(collected.count - maxCollectedOutputBytes)
                            }
                        } else if collected.count < maxCollectedOutputBytes {
                            let remaining = maxCollectedOutputBytes - collected.count
                            collected.append(contentsOf: data.prefix(remaining))
                        }
                    }
                    guard onLine != nil else { continue }
                    buffer.append(data)

                    while let newline = buffer.firstIndex(of: 0x0A) {
                        let line = String(decoding: buffer[..<newline], as: UTF8.self)
                        onLine?(line.trimmingCharacters(in: .newlines))
                        buffer.removeSubrange(buffer.startIndex...newline)
                    }

                    if buffer.count > maxLineBufferBytes {
                        // Preserve up to three trailing bytes when a UTF-8 scalar is split across reads.
                        var completeBytes = buffer.count
                        for _ in 0..<3 {
                            if String(data: buffer.prefix(completeBytes), encoding: .utf8) != nil { break }
                            completeBytes -= 1
                        }
                        onLine?(String(decoding: buffer.prefix(completeBytes), as: UTF8.self).trimmingCharacters(in: .newlines))
                        buffer.removeFirst(completeBytes)
                    }
                }

                if buffer.isEmpty == false {
                    onLine?(String(decoding: buffer, as: UTF8.self).trimmingCharacters(in: .newlines))
                }
                continuation.resume(returning: collected)
            }
        }
    }
}

/// Closing the wake pipe unblocks both readers even if another process inherited a writer.
private final class ProcessLifetime: Sendable {
    private enum State { case running, interrupted, finished }
    private let state = OSAllocatedUnfairLock(initialState: State.running)
    private let process: Process
    private let wake = Pipe()
    var wakeReader: FileHandle { wake.fileHandleForReading }

    init(process: Process) { self.process = process }

    func interrupt() {
        let shouldStop = state.withLock { state in
            guard state == .running else { return false }
            state = .interrupted
            return true
        }
        guard shouldStop else { return }
        try? wake.fileHandleForWriting.close()
        ProcessRunner.stop(process)
    }

    func finish() -> Bool {
        state.withLock { state in
            defer { state = .finished }
            return state == .interrupted
        }
    }
}
