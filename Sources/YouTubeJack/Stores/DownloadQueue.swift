import AppKit
import Foundation
import Observation
import YouTubeJackCore

/// Only the running row observes transfer samples. Playlist controls don't need them.
@MainActor @Observable
final class ActiveTransfer {
    private(set) var id: UUID?
    private(set) var sample: DownloadProgress?

    func begin(_ id: UUID) {
        self.id = id
        sample = nil
    }

    func update(_ sample: DownloadProgress, for id: UUID) {
        guard self.id == id else { return }
        self.sample = sample
    }

    func finish() {
        id = nil
        sample = nil
    }
}

/// A single atomic snapshot of unfinished jobs, scoped to the app's preferences.
/// Transfer samples never cause a write. yt-dlp resumes from the item's workspace.
struct QueueArchive {
    private static let key = "unfinishedDownloads.v1"
    let defaults: UserDefaults

    func restore() -> [DownloadItem] {
        guard let data = defaults.data(forKey: Self.key),
              let jobs = try? PropertyListDecoder().decode([DownloadItem].self, from: data) else { return [] }
        var seen = Set<UUID>()
        return jobs.compactMap { job in
            guard seen.insert(job.id).inserted,
                  job.status != .completed, job.status != .cancelled,
                  let directory = job.destinationDirectoryURL, directory.isFileURL,
                  YouTubeURLParser().parse(job.url)?.isPlaylist == false else { return nil }
            var restored = job
            if restored.status == .running { restored.status = .pending }
            restored.speed = ""
            restored.eta = ""
            let workspace = DownloadWorkspace(outputDirectory: directory.path, itemID: job.id)
            if job.temporaryDirectoryPath != nil || job.status == .running {
                restored.temporaryDirectoryPath = workspace.directory.path
            }
            return restored
        }
    }

    func save(_ queue: [DownloadItem]) throws {
        let jobs = queue.filter { $0.status == .running || $0.status == .pending || $0.status == .failed }
        if jobs.isEmpty {
            defaults.removeObject(forKey: Self.key)
        } else {
            defaults.set(try PropertyListEncoder().encode(jobs), forKey: Self.key)
        }
    }
}

struct DownloadRequest: Hashable {
    let url: String
    let quality: QualityProfile
    let container: DownloadContainer
    let codec: VideoCodecPreference
    let audio: AudioLanguageSelection
    let subtitles: SubtitleOptions

    init(_ item: DownloadItem) {
        url = YouTubeURLParser().parse(item.url)?.normalizedURL ?? item.url
        quality = item.quality
        container = item.container
        codec = item.videoCodecPreference
        audio = item.audioLanguage
        subtitles = item.subtitles
    }
}

private enum QueueEvent: Sendable {
    case progress(DownloadProgress)
    case output(String)
    case container(DownloadContainer)
    case format(SelectedMediaFormat?)
    case subtitle(String?)
    case artifact(String)
}

/// A single worker owns the current subprocess and consumes events from one attempt at a time.
@MainActor
final class DownloadQueueSession {
    let archive: QueueArchive
    fileprivate let cleaner = DownloadArtifactCleaner()
    private let service: DownloadService
    fileprivate var worker: Task<Void, Never>?
    private var operation: Task<String?, any Error>?
    private var pausedID: UUID?

    init(resolver: DependencyResolver, defaults: UserDefaults) {
        archive = QueueArchive(defaults: defaults)
        service = DownloadService(dependencyResolver: resolver)
    }

    var isActive: Bool { worker != nil }
    func waitUntilIdle() async { await worker?.value }

    fileprivate func stop(pausing id: UUID? = nil) {
        pausedID = id
        operation?.cancel()
        service.cancelCurrentDownload()
    }

    fileprivate func wasPaused(_ id: UUID) -> Bool { pausedID == id }

    fileprivate func run(_ item: DownloadItem, in directory: String,
                         receive: (QueueEvent) -> Void) async throws -> String? {
        pausedID = nil
        let (events, sink) = AsyncStream<QueueEvent>.makeStream()
        let task = Task { [service] in
            defer { sink.finish() }
            return try await service.download(
                item: item, outputDirectory: directory,
                onProgress: { sink.yield(.progress($0)) },
                onOutputPath: { sink.yield(.output($0)) },
                onContainerChanged: { sink.yield(.container($0)) },
                onSelectedMediaFormat: { sink.yield(.format($0)) },
                onSubtitleMessage: { sink.yield(.subtitle($0)) },
                onArtifactPath: { sink.yield(.artifact($0)) }
            )
        }
        operation = task
        defer { operation = nil }
        for await event in events { receive(event) }
        return try await task.value
    }
}

extension AppModel {
    func saveQueue() {
        do { try downloads.archive.save(queue) }
        catch { statusMessage = L10n.string("Could not save the download queue.") }
    }

    var hasUnstartedJobs: Bool {
        queue.contains { $0.status == .pending && $0.temporaryDirectoryPath == nil }
    }

    func redirectUnstartedJobs(to folder: URL) {
        var updated = queue
        for index in updated.indices where updated[index].status == .pending && updated[index].temporaryDirectoryPath == nil {
            updated[index].destinationDirectoryURL = folder
        }
        queue = updated
        saveQueue()
    }

    func reviewUnusedWorkspaces() async {
        let folder = currentDownloadDirectoryURL()
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        do {
            let unused = try await downloads.cleaner.unusedWorkspaces(in: folder, excluding: Set(queue.map(\.id)))
            let alert = NSAlert()
            if unused.isEmpty {
                alert.messageText = L10n.string("No unused download folders found.")
                alert.runModal()
                return
            }
            alert.messageText = L10n.string("Move unused download folders to the Trash?")
            let details = unused.map {
                "\($0.directory.lastPathComponent) · \(ByteCountFormatter.string(fromByteCount: $0.bytes, countStyle: .file))"
            }
            alert.informativeText = ([folder.path] + details.prefix(6)).joined(separator: "\n")
                + "\n\(unused.count) · \(ByteCountFormatter.string(fromByteCount: unused.reduce(0) { $0 + $1.bytes }, countStyle: .file))"
            alert.addButton(withTitle: L10n.string("Cancel"))
            alert.addButton(withTitle: L10n.string("Move to Trash"))
            guard alert.runModal() == .alertSecondButtonReturn else { return }
            let current = Set(queue.map(\.id))
            for entry in unused where !current.contains(entry.itemID) {
                try downloads.cleaner.trashUnusedWorkspace(entry)
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    func toggleQueuePlayback() {
        if isQueuePaused {
            resumeQueue()
        } else {
            pauseQueue()
        }
    }

    func resumeQueue() {
        guard !isTerminating, canToggleQueue, isPreparingAppUpdate == false else { return }
        isQueuePaused = false
        startQueueIfNeeded()
    }

    func pauseQueue() {
        isQueuePaused = true
        if let item = queue.first(where: { $0.status == .running }) {
            downloads.stop(pausing: item.id)
        }
    }

    func retry(_ item: DownloadItem) {
        guard !isTerminating, isPreparingAppUpdate == false else { return }
        guard let index = queue.firstIndex(where: { $0.id == item.id }),
              queue[index].status == .failed || queue[index].status == .cancelled else { return }
        queue[index].status = .pending
        queue[index].progress = 0
        queue[index].selectedMediaFormat = nil
        queue[index].speed = ""
        queue[index].eta = ""
        queue[index].fileSizeBytes = nil
        queue[index].errorMessage = nil
        queue[index].subtitleMessage = nil
        queue[index].actualContainer = nil
        saveQueue()
        if isQueuePaused == false {
            startQueueIfNeeded()
        }
    }

    func clearCompleted() {
        queue.removeAll { $0.status == .completed }
    }

    func clearQueue() {
        let removableItems = queue.filter { $0.status != .running }
        let removableIDs = Set(removableItems.map(\.id))

        removableItems
            .filter { $0.status != .completed }
            .forEach { cleanupFiles(for: $0) }

        queue.removeAll { removableIDs.contains($0.id) }
        saveQueue()

        if queue.isEmpty {
            isQueuePaused = true
        }
    }

    func removeFromQueue(_ item: DownloadItem) {
        guard let current = queue.first(where: { $0.id == item.id }) else { return }
        if current.status == .running {
            downloads.stop()
        } else if current.status != .completed {
            cleanupFiles(for: current)
        }
        queue.removeAll { $0.id == item.id }
        saveQueue()
    }

    func moveQueueItemUp(_ item: DownloadItem) {
        guard
            item.status != .running,
            let index = queue.firstIndex(where: { $0.id == item.id }),
            index > 0
        else {
            return
        }
        queue.swapAt(index, index - 1)
        saveQueue()
    }

    func moveQueueItemDown(_ item: DownloadItem) {
        guard
            item.status != .running,
            let index = queue.firstIndex(where: { $0.id == item.id }),
            index < queue.count - 1
        else {
            return
        }
        queue.swapAt(index, index + 1)
        saveQueue()
    }

    func canMoveUp(_ item: DownloadItem) -> Bool {
        guard item.status != .running, let index = queue.firstIndex(where: { $0.id == item.id }) else {
            return false
        }
        return index > 0
    }

    func canMoveDown(_ item: DownloadItem) -> Bool {
        guard item.status != .running, let index = queue.firstIndex(where: { $0.id == item.id }) else {
            return false
        }
        return index < queue.count - 1
    }

    func moveQueueItem(draggedID: UUID, before targetID: UUID) {
        guard
            draggedID != targetID,
            let sourceIndex = queue.firstIndex(where: { $0.id == draggedID }),
            let targetIndex = queue.firstIndex(where: { $0.id == targetID }),
            queue[sourceIndex].status != .running
        else {
            return
        }

        let movedItem = queue.remove(at: sourceIndex)
        let destinationIndex = sourceIndex < targetIndex ? targetIndex - 1 : targetIndex
        queue.insert(movedItem, at: max(0, destinationIndex))
        saveQueue()
    }

    func moveQueueItemToEnd(_ draggedID: UUID) {
        guard
            let sourceIndex = queue.firstIndex(where: { $0.id == draggedID }),
            queue[sourceIndex].status != .running,
            sourceIndex < queue.count - 1
        else {
            return
        }

        let movedItem = queue.remove(at: sourceIndex)
        queue.append(movedItem)
        saveQueue()
    }

    func revealInFinder(_ item: DownloadItem) {
        guard let outputPath = item.outputPath else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: outputPath)])
    }

    func startQueueIfNeeded() {
        guard !isTerminating, isQueuePaused == false, downloads.worker == nil, isPreparingAppUpdate == false else { return }
        downloads.worker = Task { [weak self] in
            await self?.runQueue()
        }
    }

    private func runQueue() async {
        isQueueProcessing = true
        defer {
            downloads.worker = nil
            isQueueProcessing = false
            if queue.contains(where: { $0.status == .pending }) == false {
                isQueuePaused = true
            }
        }
        while isQueuePaused == false, let index = queue.firstIndex(where: { $0.status == .pending }) {
            queue[index].status = .running
            queue[index].speed = ""
            queue[index].eta = ""
            queue[index].selectedMediaFormat = nil
            queue[index].errorMessage = nil
            queue[index].subtitleMessage = nil

            let outputDirectoryURL = queue[index].destinationDirectoryURL ?? currentDownloadDirectoryURL()
            queue[index].destinationDirectoryURL = outputDirectoryURL
            queue[index].temporaryDirectoryPath = DownloadWorkspace(outputDirectory: outputDirectoryURL.path, itemID: queue[index].id).directory.path
            let item = queue[index]
            saveQueue()
            transfer.begin(item.id)
            let isAccessingSecurityScopedResource = outputDirectoryURL.startAccessingSecurityScopedResource()
            defer {
                transfer.finish()
                saveQueue()
                if queue.contains(where: { $0.id == item.id }) == false { cleanupFiles(for: item) }
                if isAccessingSecurityScopedResource {
                    outputDirectoryURL.stopAccessingSecurityScopedResource()
                }
            }
            let outputDirectory = outputDirectoryURL.path

            do {
                let outputPath = try await downloads.run(item, in: outputDirectory) { event in
                    switch event {
                    case .progress(let sample): transfer.update(sample, for: item.id)
                    case .output(let path): setOutputPath(path, for: item.id)
                    case .container(let container): setContainer(container, for: item.id)
                    case .format(let format): setSelectedMediaFormat(format, for: item.id)
                    case .subtitle(let message): setSubtitleMessage(message, for: item.id)
                    case .artifact(let path): trackArtifact(path, for: item.id)
                    }
                }

                setOutputPath(outputPath, for: item.id)
                mark(item.id, status: .completed)
            } catch {
                if downloads.wasPaused(item.id) {
                    mark(item.id, status: .pending)
                    clearTransientProgress(for: item.id)
                    if isQueuePaused { break }
                    continue
                } else {
                    mark(item.id, status: .failed, errorMessage: error.localizedDescription)
                }
            }
        }
    }

    private func setOutputPath(_ path: String?, for id: UUID) {
        guard let path, let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue[index].outputPath = path
        if queue[index].outputPaths.contains(path) == false {
            queue[index].outputPaths.append(path)
        }
    }

    private func setContainer(_ container: DownloadContainer, for id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue[index].actualContainer = container
    }

    private func setSelectedMediaFormat(_ format: SelectedMediaFormat?, for id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue[index].selectedMediaFormat = format
    }

    private func setSubtitleMessage(_ message: String?, for id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue[index].subtitleMessage = message
    }

    private func trackArtifact(_ path: String, for id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        if queue[index].outputPaths.contains(path) == false { queue[index].outputPaths.append(path) }
    }

    private func mark(_ id: UUID, status: DownloadState, errorMessage: String? = nil) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue[index].status = status
        queue[index].errorMessage = errorMessage
        if status == .completed {
            queue[index].progress = 1
            queue[index].fileSizeBytes = fileSizeBytes(for: queue[index])
        }
    }

    private func clearTransientProgress(for id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue[index].progress = transfer.sample?.fraction ?? queue[index].progress
        queue[index].speed = ""
        queue[index].eta = ""
        queue[index].errorMessage = nil
    }

    private func fileSizeBytes(for item: DownloadItem) -> Int64? {
        let paths = [item.outputPath].compactMap { $0 } + item.outputPaths
        for path in paths {
            if let size = fileSizeBytes(at: path) {
                return size
            }
        }
        return nil
    }

    private func fileSizeBytes(at path: String) -> Int64? {
        guard
            let attributes = try? FileManager.default.attributesOfItem(atPath: path),
            let size = attributes[.size] as? NSNumber
        else {
            return nil
        }
        return size.int64Value
    }

    private func cleanupFiles(for item: DownloadItem) {
        guard let path = item.temporaryDirectoryPath else { return }
        downloads.cleaner.removeWorkspace(at: path, itemID: item.id)
    }
}
