import Foundation

public struct DownloadArtifactCleaner: Sendable {
    public init() {}

    public func removeWorkspace(at path: String, itemID: UUID) {
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        guard DownloadWorkspace.isOwnedDirectory(directory, itemID: itemID) else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    public struct UnusedWorkspace: Sendable {
        public let itemID: UUID
        public let directory: URL
        public let bytes: Int64
    }

    public func trashUnusedWorkspace(_ workspace: UnusedWorkspace) throws {
        guard DownloadWorkspace.isOwnedDirectory(workspace.directory, itemID: workspace.itemID) else { return }
        try FileManager.default.trashItem(at: workspace.directory, resultingItemURL: nil)
    }

    public func unusedWorkspaces(in directory: URL, excluding ids: Set<UUID>) async throws -> [UnusedWorkspace] {
        let children = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let prefix = ".youtubejack-download-"
        return try children.compactMap { child in
            try Task.checkCancellation()
            guard child.lastPathComponent.hasPrefix(prefix),
                  let id = UUID(uuidString: String(child.lastPathComponent.dropFirst(prefix.count))),
                  !ids.contains(id), DownloadWorkspace.isOwnedDirectory(child, itemID: id) else { return nil }
            let files = try FileManager.default.contentsOfDirectory(at: child, includingPropertiesForKeys: [.fileSizeKey])
            let bytes = files.reduce(Int64(0)) { total, url in
                total + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
            return UnusedWorkspace(itemID: id, directory: child, bytes: bytes)
        }
    }
}
