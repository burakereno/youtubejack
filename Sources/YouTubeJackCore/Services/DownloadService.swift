import CryptoKit
import Foundation
import os

public final class DownloadService: Sendable {
    private let dependencyResolver: DependencyResolver
    private let processRunner: ProcessRunner
    private let control = DownloadCancellationControl()

    public init(
        dependencyResolver: DependencyResolver = DependencyResolver(),
        processRunner: ProcessRunner = ProcessRunner()
    ) {
        self.dependencyResolver = dependencyResolver
        self.processRunner = processRunner
    }

    public func cancelCurrentDownload() {
        control.cancel()
    }

    public func download(
        item: DownloadItem,
        outputDirectory: String,
        onProgress: @escaping @Sendable (DownloadProgress) -> Void,
        onOutputPath: @escaping @Sendable (String) -> Void,
        onContainerChanged: @escaping @Sendable (DownloadContainer) -> Void = { _ in },
        onSelectedMediaFormat: @escaping @Sendable (SelectedMediaFormat?) -> Void = { _ in },
        onSubtitleMessage: @escaping @Sendable (String?) -> Void = { _ in },
        onArtifactPath: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> String? {
        try Task.checkCancellation()
        control.begin()
        let ytdlp = try dependencyResolver.requireYTDLP()
        guard let ffmpeg = dependencyResolver.ffmpegPath() else {
            throw AppError.missingDependency("ffmpeg")
        }
        try ensureDirectoryExists(outputDirectory)
        let workspace = DownloadWorkspace(outputDirectory: outputDirectory, itemID: item.id)
        try workspace.prepare()

        var skipChunkedRetry = false
        var lastFailure: Error?
        var attemptCount = 0
        let progressState = OSAllocatedUnfairLock(initialState: TransferProgress())
        func reportedError(_ error: Error) -> Error {
            guard attemptCount > 1 else { return error }
            return AppError.processFailed(L10n.string("Download failed after %lld attempts. %@", defaultValue: "Download failed after \(attemptCount) attempts. \(error.localizedDescription)"))
        }
        for attempt in attempts(for: item) {
            if skipChunkedRetry && attempt.usesChunking { continue }
            skipChunkedRetry = false
            attemptCount += 1
            let finalPath = OSAllocatedUnfairLock(initialState: String?.none)
            progressState.withLock { $0.beginAttempt() }
            try checkCancellation()
            let arguments = arguments(
                for: item,
                attempt: attempt,
                ffmpeg: ffmpeg,
                outputDirectory: outputDirectory
            )

            do {
                onSelectedMediaFormat(nil)

                _ = try await processRunner.run(
                    executablePath: ytdlp,
                    arguments: arguments,
                    onStdoutLine: { line in
                        if let format = ProgressParser.selectedMediaFormat(line) {
                            onSelectedMediaFormat(format)
                        }
                        if let progress = progressState.withLock({ $0.consume(line) }) {
                            onProgress(progress)
                        }
                        if let destination = ProgressParser.destinationPath(line) {
                            if line.hasPrefix("download-output:") {
                                finalPath.withLock { $0 = destination }
                            } else {
                                onArtifactPath(destination)
                            }
                        }
                    },
                    onProcessStarted: { [weak self] process in
                        self?.control.setProcess(process)
                    },
                    timeout: 21_600,
                    maxCollectedOutputBytes: 16_384,
                    collectOutput: false
                )
                control.setProcess(nil)
                try checkCancellation()
                let path = try verifiedOutput(finalPath.withLock { $0 }, directory: outputDirectory,
                                              extension: item.quality.isAudioOnly ? "m4a" : attempt.container.rawValue)
                onOutputPath(path)
                onContainerChanged(attempt.container)
                if item.quality.isVideoQuality, item.subtitles.isEnabled, item.subtitles.languageCodes.isEmpty == false {
                    onProgress(DownloadProgress(fraction: 0.99, speed: "", eta: "", phase: .subtitles))
                    var actualItem = item
                    actualItem.actualContainer = attempt.container
                    do {
                        let result = try await SubtitleService(dependencyResolver: dependencyResolver).download(
                            item: actualItem, videoPath: path, onMessage: onSubtitleMessage,
                            run: { executable, arguments in
                                try self.checkCancellation()
                                defer { self.control.setProcess(nil) }
                                let result = try await self.processRunner.run(
                                    executablePath: executable, arguments: arguments,
                                    onProcessStarted: { process in
                                        self.control.setProcess(process)
                                    },
                                    timeout: 600, maxCollectedOutputBytes: arguments.contains("--dump-single-json") ? nil : 16_384
                                )
                                try self.checkCancellation()
                                return result
                            }
                        )
                        result.outputPaths.forEach(onArtifactPath)
                        onSubtitleMessage(result.message)
                    } catch {
                        try checkCancellation()
                        onSubtitleMessage(L10n.string("Could not add subtitles; the video was downloaded. %@", defaultValue: "Could not add subtitles; the video was downloaded. \(error.localizedDescription)"))
                    }
                }
                try checkCancellation()
                _ = try verifiedOutput(path, directory: outputDirectory, extension: item.quality.isAudioOnly ? "m4a" : attempt.container.rawValue)
                DownloadArtifactCleaner().removeWorkspace(at: workspace.directory.path, itemID: item.id)
                return path
            } catch {
                control.setProcess(nil)
                try checkCancellation()

                guard let failure = error as? ProcessExecutionError else { throw error }
                let message = failure.localizedDescription
                if message.localizedCaseInsensitiveContains("requested format is not available") {
                    // Chunk size cannot affect the set of formats offered by the extractor.
                    skipChunkedRetry = true
                    if !item.audioLanguage.isOriginal {
                        lastFailure = AppError.processFailed(L10n.string("The selected format is unavailable with %@ audio.", defaultValue: "The selected format is unavailable with \(item.audioLanguage.title) audio."))
                    } else {
                        lastFailure = failure
                    }
                } else if isForbidden(failure) {
                    lastFailure = failure
                } else {
                    // A local I/O error, for example, must supersede an earlier HTTP error.
                    throw reportedError(failure)
                }
            }
        }
        throw reportedError(lastFailure ?? AppError.processFailed(L10n.string("Download failed.")))
    }

    private func verifiedOutput(_ path: String?, directory: String, extension expectedExtension: String) throws -> String {
        let failure = AppError.processFailed(L10n.string("The final media file is missing or empty. Partial files were kept for retry."))
        guard let path, !path.isEmpty else { throw failure }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let destination = URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL
        guard url.pathExtension.lowercased() == expectedExtension,
              url.deletingLastPathComponent().resolvingSymlinksInPath().path == destination.resolvingSymlinksInPath().path,
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .isReadableKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, values.isReadable == true,
              (values.fileSize ?? 0) > 0 else { throw failure }
        return path
    }

    private func attempts(for item: DownloadItem) -> [DownloadAttempt] {
        guard item.quality.isVideoQuality else {
            return [
                DownloadAttempt(container: item.container, usesChunking: false),
                DownloadAttempt(container: item.container, usesChunking: true)
            ]
        }

        guard item.videoCodecPreference != .h264 else {
            return [
                DownloadAttempt(container: .mp4, usesChunking: false),
                DownloadAttempt(container: .mp4, usesChunking: true)
            ]
        }

        let alternate: DownloadContainer = item.container == .mp4 ? .webm : .mp4
        return [
            DownloadAttempt(container: item.container, usesChunking: false),
            DownloadAttempt(container: item.container, usesChunking: true),
            DownloadAttempt(container: alternate, usesChunking: false),
            DownloadAttempt(container: alternate, usesChunking: true)
        ]
    }

    private func arguments(
        for item: DownloadItem,
        attempt: DownloadAttempt,
        ffmpeg: String,
        outputDirectory: String
    ) -> [String] {
        var arguments = [
            "--ignore-config",
            "--no-write-subs", "--no-write-auto-subs", "--no-embed-subs",
            "--newline",
            "--no-warnings",
            "--no-cache-dir",
            "--no-playlist",
            "--paths", "home:\(outputDirectory)",
            "--paths", "temp:\(DownloadWorkspace(outputDirectory: outputDirectory, itemID: item.id).directory.path)",
            "--print", "after_move:download-output:%(filepath)s",
            "--no-simulate", "--no-quiet", "--progress",
            "--retries", "3",
            "--fragment-retries", "3",
            "--retry-sleep", "http:linear=1::1",
            "--retry-sleep", "fragment:linear=1::1",
            "--progress-template",
            "download:download-progress:%(progress._percent_str)s|%(progress._speed_str)s|%(progress._eta_str)s|%(info.vcodec)s"
        ]
        arguments.append(contentsOf: dependencyResolver.javaScriptRuntimeArguments())

        if attempt.usesChunking {
            arguments.append(contentsOf: ["--http-chunk-size", "10M"])
        }

        if item.quality.isAudioOnly {
            arguments.append(contentsOf: [
                "-f", item.quality.audioSelector(language: item.audioLanguage),
                "-x",
                "--audio-format", "m4a",
                "--audio-quality", "0"
            ])
        } else {
            arguments.append(contentsOf: [
                "-f", item.quality.formatSelector(container: attempt.container, codec: item.videoCodecPreference, audioLanguage: item.audioLanguage),
                "--merge-output-format", attempt.container.rawValue,
                "--remux-video", attempt.container.rawValue,
                "--print", "before_dl:download-streams:%(requested_formats.1.acodec|NA)s|%(requested_formats.0.filesize,requested_formats.0.filesize_approx|NA)s|%(requested_formats.1.filesize,requested_formats.1.filesize_approx|NA)s",
                "--print", "before_dl:download-codecs:%(height)s|%(vcodec)s|%(acodec)s|%(requested_formats.-1.language,language|NA)s"
            ])
        }

        arguments.append(contentsOf: ["--ffmpeg-location", ffmpeg])

        arguments.append(contentsOf: ["-o", Self.outputTemplate(for: item)])
        arguments.append(item.url)
        return arguments
    }

    private func isForbidden(_ error: Error) -> Bool {
        let message = error.localizedDescription.lowercased()
        return message.contains("http error 403") || message.contains("403 forbidden") || message.contains("403: forbidden")
    }

    private func checkCancellation() throws {
        try Task.checkCancellation()
        if control.isCancelled { throw CancellationError() }
    }

    private func ensureDirectoryExists(_ path: String) throws {
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        } catch {
            throw AppError.outputDirectoryUnavailable(path)
        }
    }

    static func outputTemplate(for item: DownloadItem) -> String {
        let prefix: String
        if let playlistIndex = item.playlistIndex {
            prefix = String(format: "%03d - ", playlistIndex)
        } else {
            prefix = ""
        }
        let languageSuffix = item.audioLanguage.isOriginal ? "" : item.audioLanguage.languageCode.map { " [\($0)]" } ?? ""
        let subtitles = item.subtitles.isEnabled ? item.subtitles : SubtitleOptions()
        let configuration = [item.quality.rawValue, item.container.rawValue, item.videoCodecPreference.rawValue,
                             item.audioLanguage.languageCode ?? "original", String(item.audioLanguage.isOriginal),
                             String(subtitles.isEnabled), subtitles.languageCodes.sorted().joined(separator: ","),
                             String(subtitles.includesAutomatic), subtitles.delivery.rawValue, subtitles.format.rawValue]
            .joined(separator: "|")
        let fingerprint = SHA256.hash(data: Data(configuration.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        return "\(prefix)%(title).120B [%(id)s] [\(item.quality.rawValue)-\(fingerprint)]\(languageSuffix).%(ext)s"
    }
}

private struct DownloadAttempt {
    let container: DownloadContainer
    let usesChunking: Bool
}

/// Process callbacks and the UI cancel from different executors. All mutable state is lock-protected.
private final class DownloadCancellationControl: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }

    func begin() {
        lock.withLock { cancelled = false; process = nil }
    }

    func setProcess(_ process: Process?) {
        let shouldTerminate = lock.withLock {
            self.process = process
            return cancelled
        }
        if shouldTerminate, let process { ProcessRunner.stop(process) }
    }

    func cancel() {
        let process = lock.withLock { cancelled = true; return self.process }
        if let process { ProcessRunner.stop(process) }
    }
}
