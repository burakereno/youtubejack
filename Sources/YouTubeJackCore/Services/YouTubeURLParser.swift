import Foundation

public struct ParsedYouTubeURL: Equatable, Sendable {
    public let original: String
    public let normalizedURL: String
    public let videoID: String?
    public let playlistID: String?
    public let isPlaylist: Bool
}

public struct YouTubeURLParser: Sendable {
    public init() {}

    public func parse(_ rawValue: String) -> ParsedYouTubeURL? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return nil }

        let urlString: String
        if trimmed.contains("://") {
            urlString = trimmed
        } else if trimmed.hasPrefix("youtube.com") || trimmed.hasPrefix("www.youtube.com") || trimmed.hasPrefix("youtu.be") {
            urlString = "https://\(trimmed)"
        } else {
            urlString = trimmed
        }

        guard
            let components = URLComponents(string: urlString),
            let host = components.host?.lowercased()
        else {
            return nil
        }

        if let scheme = components.scheme?.lowercased() {
            guard scheme == "http" || scheme == "https" else { return nil }
        }

        let acceptedHosts = [
            "youtube.com",
            "www.youtube.com",
            "m.youtube.com",
            "music.youtube.com",
            "youtu.be"
        ]
        guard acceptedHosts.contains(host) else { return nil }

        let queryItems = components.queryItems ?? []
        let videoID = queryItems.first(where: { $0.name == "v" })?.value ?? videoIDFromPath(components.path, host: host)
        let playlistID = queryItems.first(where: { $0.name == "list" })?.value
        let pathSuggestsPlaylist = components.path == "/playlist"
        let isPlaylist = playlistID != nil || pathSuggestsPlaylist

        guard (isPlaylist ? playlistID : videoID) != nil else { return nil }
        for identifier in [videoID, playlistID].compactMap({ $0 }) {
            guard !identifier.isEmpty, identifier.allSatisfy({
                $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")
            }) else { return nil }
        }

        var canonical = URLComponents()
        canonical.scheme = "https"
        canonical.host = "www.youtube.com"
        if let playlistID {
            canonical.path = "/playlist"
            canonical.queryItems = [URLQueryItem(name: "list", value: playlistID)]
        } else if let videoID {
            canonical.path = "/watch"
            canonical.queryItems = [URLQueryItem(name: "v", value: videoID)]
        }
        guard let normalizedURL = canonical.string else { return nil }

        return ParsedYouTubeURL(
            original: rawValue,
            normalizedURL: normalizedURL,
            videoID: videoID,
            playlistID: playlistID,
            isPlaylist: isPlaylist
        )
    }

    private func videoIDFromPath(_ path: String, host: String) -> String? {
        let components = path.split(separator: "/").map(String.init)
        if host == "youtu.be" {
            return components.first
        }
        if components.count >= 2, ["shorts", "embed", "live"].contains(components[0]) {
            return components[1]
        }
        return nil
    }
}
