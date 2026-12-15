import CryptoKit
import Foundation

public enum YTDLPUpdateError: LocalizedError, Sendable {
    case releaseAssetMissing
    case releaseVersionMissing
    case checksumMissing
    case checksumMismatch
    case untrustedReleaseURL
    case downloadFailed(Int)

    public var errorDescription: String? {
        switch self {
        case .releaseAssetMissing:
            return L10n.string("The yt-dlp macOS release asset was not found.")
        case .releaseVersionMissing:
            return L10n.string("The yt-dlp release version was not found.")
        case .checksumMissing:
            return L10n.string("The yt-dlp checksum was not found.")
        case .checksumMismatch:
            return L10n.string("yt-dlp checksum verification failed.")
        case .untrustedReleaseURL:
            return L10n.string("yt-dlp release URL verification failed.")
        case .downloadFailed(let statusCode):
            return L10n.string("yt-dlp download failed: HTTP %lld.", defaultValue: "yt-dlp download failed: HTTP \(statusCode).")
        }
    }
}

private actor InstalledVersionCache {
    struct Key: Equatable {
        let path: String
        let modified: Date
        let size: Int
        let inode: UInt64

        init?(_ path: String) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: URL(fileURLWithPath: path).resolvingSymlinksInPath().path),
                  let modified = attributes[.modificationDate] as? Date,
                  let size = attributes[.size] as? NSNumber,
                  let inode = attributes[.systemFileNumber] as? NSNumber else { return nil }
            self.path = path
            self.modified = modified
            self.size = size.intValue
            self.inode = inode.uint64Value
        }
    }

    private var read: (key: Key, task: Task<String?, Never>)?

    func version(at path: String, runner: ProcessRunner) async -> String? {
        guard let key = Key(path) else { read = nil; return nil }
        if let read, read.key == key { return await read.task.value }
        let task = Task<String?, Never> {
            let result = try? await runner.run(executablePath: path, arguments: ["--version"], timeout: 30)
            guard let version = result?.stdout.trimmingCharacters(in: .whitespacesAndNewlines), !version.isEmpty else { return nil }
            return version
        }
        read = (key, task)
        let value = await task.value
        if value == nil, read?.task == task { read = nil }
        return value
    }

    func invalidate() { read = nil }
}

public final class YTDLPUpdateService: Sendable {
    private let dependencyResolver: DependencyResolver
    private let processRunner: ProcessRunner
    private let session: URLSession
    private let cache = InstalledVersionCache()

    public init(
        dependencyResolver: DependencyResolver = DependencyResolver(),
        processRunner: ProcessRunner = ProcessRunner(),
        session: URLSession = .shared
    ) {
        self.dependencyResolver = dependencyResolver
        self.processRunner = processRunner
        self.session = session
    }

    public func installedVersion() async -> String? {
        guard let ytdlpPath = dependencyResolver.findTool(named: "yt-dlp")?.path else {
            return nil
        }

        return await cache.version(at: ytdlpPath, runner: processRunner)
    }

    public func latestRelease(installedVersion: String? = nil) async throws -> YTDLPReleaseInfo {
        let tag = try await latestReleaseTag()
        let assetURL = releaseAssetURL(tag: tag, assetName: "yt-dlp_macos")
        let checksumURL = releaseAssetURL(tag: tag, assetName: "SHA2-256SUMS")

        guard isTrustedGitHubReleaseURL(assetURL), isTrustedGitHubReleaseURL(checksumURL) else {
            throw YTDLPUpdateError.untrustedReleaseURL
        }
        if installedVersion.map({ tag.compare($0, options: .numeric) == .orderedDescending }) ?? true {
            try await validateReleaseAssetURL(assetURL, missingError: .releaseAssetMissing)
            try await validateReleaseAssetURL(checksumURL, missingError: .checksumMissing)
        }

        return YTDLPReleaseInfo(
            version: tag,
            assetURL: assetURL,
            checksumURL: checksumURL
        )
    }

    public func installLatest() async throws -> YTDLPInstallResult {
        let release = try await latestRelease()
        let binaryData = try await data(from: release.assetURL)
        let checksumData = try await data(from: release.checksumURL)
        try validate(binaryData: binaryData, checksumData: checksumData, assetName: "yt-dlp_macos")

        let binDirectory = try dependencyResolver.managedBinDirectory()
        try FileManager.default.createDirectory(at: binDirectory, withIntermediateDirectories: true)

        let destination = binDirectory.appendingPathComponent("yt-dlp")
        let temporaryDestination = binDirectory.appendingPathComponent("yt-dlp.tmp")
        try? FileManager.default.removeItem(at: temporaryDestination)
        defer { try? FileManager.default.removeItem(at: temporaryDestination) }

        try binaryData.write(to: temporaryDestination, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: temporaryDestination.path)

        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporaryDestination)
        } else {
            try FileManager.default.moveItem(at: temporaryDestination, to: destination)
        }

        await cache.invalidate()
        return YTDLPInstallResult(version: release.version, path: destination.path)
    }

    private func data(from url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("YouTubeJack-YTDLPUpdater", forHTTPHeaderField: "User-Agent")
        if url.host?.lowercased() == "api.github.com" {
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        }

        let (data, response) = try await session.data(for: request)
        if let httpResponse = response as? HTTPURLResponse, (200..<300).contains(httpResponse.statusCode) == false {
            throw YTDLPUpdateError.downloadFailed(httpResponse.statusCode)
        }
        return data
    }

    private func latestReleaseTag() async throws -> String {
        let url = URL(string: "https://github.com/yt-dlp/yt-dlp/releases/latest")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 12
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        request.setValue("YouTubeJack-YTDLPUpdater", forHTTPHeaderField: "User-Agent")

        let (_, response) = try await session.data(for: request)
        if let httpResponse = response as? HTTPURLResponse, (200..<300).contains(httpResponse.statusCode) == false {
            throw YTDLPUpdateError.downloadFailed(httpResponse.statusCode)
        }

        guard
            let resolvedURL = response.url,
            resolvedURL.lastPathComponent != "latest"
        else {
            throw YTDLPUpdateError.releaseVersionMissing
        }

        return resolvedURL.lastPathComponent
    }

    private func releaseAssetURL(tag: String, assetName: String) -> URL {
        URL(string: "https://github.com/yt-dlp/yt-dlp/releases/download/\(tag)/\(assetName)")!
    }

    private func validateReleaseAssetURL(_ url: URL, missingError: YTDLPUpdateError) async throws {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 12
        request.setValue("YouTubeJack-YTDLPUpdater", forHTTPHeaderField: "User-Agent")

        let (_, response) = try await session.data(for: request)
        if let httpResponse = response as? HTTPURLResponse {
            if httpResponse.statusCode == 404 {
                throw missingError
            }
            if (200..<300).contains(httpResponse.statusCode) == false {
                throw YTDLPUpdateError.downloadFailed(httpResponse.statusCode)
            }
        }
    }

    private func isTrustedGitHubReleaseURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https" else { return false }
        return url.host?.lowercased() == "github.com"
            && url.path.hasPrefix("/yt-dlp/yt-dlp/releases/download/")
    }

    private func validate(binaryData: Data, checksumData: Data, assetName: String) throws {
        guard
            let checksumText = String(data: checksumData, encoding: .utf8),
            let expected = checksumText
                .split(separator: "\n")
                .first(where: { line in
                    let parts = line.split(separator: " ")
                    guard let fileName = parts.last.map(String.init) else { return false }
                    return parts.count >= 2 && (fileName == assetName || fileName == "*\(assetName)")
                })?
                .split(separator: " ")
                .first
                .map(String.init)
        else {
            throw YTDLPUpdateError.checksumMissing
        }

        let actual = SHA256.hash(data: binaryData)
            .map { String(format: "%02x", $0) }
            .joined()

        guard actual.caseInsensitiveCompare(expected) == .orderedSame else {
            throw YTDLPUpdateError.checksumMismatch
        }
    }
}
