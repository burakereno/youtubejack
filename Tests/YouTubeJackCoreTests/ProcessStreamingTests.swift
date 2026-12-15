import Foundation
import os
import Testing
@testable import YouTubeJackCore

struct ProcessStreamingTests {
    @Test func aUTF8CharacterSplitAcrossWritesPreservesTheWholeLine() async throws {
        let lines = OSAllocatedUnfairLock(initialState: [String]())
        let result = try await ProcessRunner().run(executablePath: "/usr/bin/python3", arguments: [
            "-c", "import os,time; os.write(1,b'download-output:/tmp/\\xc4'); time.sleep(.1); os.write(1,b'\\xb0stanbul.mp4\\n')"
        ], onStdoutLine: { line in lines.withLock { $0.append(line) } })
        #expect(lines.withLock { $0 } == ["download-output:/tmp/İstanbul.mp4"])
        #expect(result.stdout == "download-output:/tmp/İstanbul.mp4\n")
    }
}

extension ProcessStreamingTests {
    @Test func timeoutIncludesDrainingInheritedOutputPipes() async {
        let start = ContinuousClock.now
        await #expect(throws: ProcessTimeoutError.self) {
            try await ProcessRunner().run(executablePath: "/bin/sh",
                arguments: ["-c", "/bin/sleep 2 & exit 0"], timeout: 0.15)
        }
        #expect(start.duration(to: .now) < .seconds(1.5))
    }
}

extension ProcessStreamingTests {
    @Test func cancellationWhileDrainingAnInheritedPipeReturnsPromptly() async throws {
        let operation = Task {
            try await ProcessRunner().run(executablePath: "/bin/sh",
                arguments: ["-c", "/bin/sleep 2 & exit 0"], timeout: nil)
        }
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        operation.cancel()
        await #expect(throws: CancellationError.self) { try await operation.value }
        #expect(start.duration(to: .now) < .seconds(1.5))
    }

    @Test func shortLivedChildCanFinishWritingAfterItsParentExits() async throws {
        let output = try await ProcessRunner().run(executablePath: "/bin/sh",
            arguments: ["-c", "(/bin/sleep 0.1; printf child) & exit 0"])
        #expect(output.stdout == "child")
    }
}
