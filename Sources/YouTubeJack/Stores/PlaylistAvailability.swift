import Foundation
import YouTubeJackCore

/// Availability belongs to each video: streams from different entries must never be combined.
final class PlaylistAvailability {
    let selectedEntries: [PlaylistEntry]
    let selectedMedia: [MediaInfo]
    let failedCount: Int
    private var cachedAudio: (String, [AudioLanguage])?
    private var cachedSubtitles: (String, SubtitleAvailability)?
    private var matches: [Format: Int] = [:]
    private var supported: [Format: Bool] = [:]

    struct Format: Hashable {
        let quality: QualityProfile
        let container: DownloadContainer?
        let codec: VideoCodecPreference
        let audio: AudioLanguageSelection

        func matches(_ media: MediaInfo) -> Bool {
            let formats = media.formatAvailability
            guard let container, quality.isVideoQuality else {
                return formats.isResolutionAvailable(quality, codec: codec, audioLanguage: audio)
            }
            return formats.isContainerAvailable(container, for: quality, codec: codec, audioLanguage: audio)
        }
    }

    init(entries: [PlaylistEntry], metadataByURL: [String: MediaInfo], failedURLs: Set<String>) {
        selectedEntries = entries.filter(\.isSelected)
        selectedMedia = selectedEntries.compactMap { metadataByURL[$0.url] }
        failedCount = selectedEntries.filter { failedURLs.contains($0.url) }.count
    }

    var checkedCount: Int { selectedMedia.count }
    var pendingCount: Int { selectedEntries.count - checkedCount - failedCount }
    var isComplete: Bool { selectedEntries.isEmpty == false && pendingCount == 0 && failedCount == 0 }

    func supports(_ format: Format) -> Bool {
        if pendingCount > 0 || failedCount > 0 { return true }
        if let cached = supported[format] { return cached }
        let value = selectedMedia.contains(where: format.matches)
        supported[format] = value
        return value
    }

    func matchingCount(_ format: Format) -> Int {
        if let cached = matches[format] { return cached }
        let count = selectedMedia.lazy.filter(format.matches).count
        matches[format] = count
        return count
    }

    var audioLanguages: [AudioLanguage] {
        let locale = L10n.locale.identifier
        if let cachedAudio, cachedAudio.0 == locale { return cachedAudio.1 }
        let alternatives = selectedMedia.flatMap { $0.formatAvailability.audioLanguageSummary.filter { $0.isOriginal == false } }
        let groups = Dictionary(grouping: alternatives, by: \.code)
        let result = groups.map { code, languages in
            AudioLanguage(code: code, isOriginal: false, isAutomatic: languages.allSatisfy(\.isAutomatic))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        cachedAudio = (locale, result)
        return result
    }

    var subtitleAvailability: SubtitleAvailability {
        let locale = L10n.locale.identifier
        if let cachedSubtitles, cachedSubtitles.0 == locale { return cachedSubtitles.1 }
        let groups = Dictionary(grouping: selectedMedia.flatMap { $0.subtitleAvailability.languages }, by: \.code)
        let result = SubtitleAvailability(isKnown: isComplete, languages: groups.map { code, languages in
            SubtitleLanguage(code: code, hasManual: languages.contains(where: \.hasManual), hasAutomatic: languages.contains(where: \.hasAutomatic))
        })
        cachedSubtitles = (locale, result)
        return result
    }
}
