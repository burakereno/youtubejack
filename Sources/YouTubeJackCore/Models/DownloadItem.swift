import Foundation

public enum DownloadState: String, Codable, Sendable {
    case pending
    case running
    case completed
    case failed
    case cancelled

    public var title: String {
        switch self {
        case .pending:
            return L10n.string("Pending")
        case .running:
            return L10n.string("Downloading")
        case .completed:
            return L10n.string("Completed")
        case .failed:
            return L10n.string("Failed")
        case .cancelled:
            return L10n.string("Cancelled")
        }
    }
}

public struct DownloadItem: Identifiable, Equatable, Codable, Sendable {
    public let id: UUID
    public let url: String
    public let title: String
    public let quality: QualityProfile
    public let container: DownloadContainer
    public var actualContainer: DownloadContainer?
    public let videoCodecPreference: VideoCodecPreference
    public let audioLanguage: AudioLanguageSelection
    public let subtitles: SubtitleOptions
    public var subtitleCatalog: SubtitleCatalog?
    public var subtitleMessage: String?
    public var selectedMediaFormat: SelectedMediaFormat?
    public let thumbnailURL: URL?
    public let estimatedSizeBytes: Int64?
    public let playlistIndex: Int?
    public var status: DownloadState
    public var progress: Double
    public var speed: String
    public var eta: String
    public var outputPath: String?
    public var outputPaths: [String]
    public var destinationDirectoryURL: URL?
    public var temporaryDirectoryPath: String?
    public var fileSizeBytes: Int64?
    public var errorMessage: String?

    public init(
        id: UUID = UUID(),
        url: String,
        title: String,
        quality: QualityProfile,
        container: DownloadContainer,
        videoCodecPreference: VideoCodecPreference = .automatic,
        audioLanguage: AudioLanguageSelection = .original,
        subtitles: SubtitleOptions = SubtitleOptions(),
        subtitleMessage: String? = nil,
        selectedMediaFormat: SelectedMediaFormat? = nil,
        thumbnailURL: URL? = nil,
        estimatedSizeBytes: Int64? = nil,
        playlistIndex: Int? = nil,
        status: DownloadState = .pending,
        progress: Double = 0,
        speed: String = "",
        eta: String = "",
        outputPath: String? = nil,
        outputPaths: [String] = [],
        temporaryDirectoryPath: String? = nil,
        fileSizeBytes: Int64? = nil,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.url = url
        self.title = title
        self.quality = quality
        self.container = quality.isAudioOnly ? .mp4 : container
        self.videoCodecPreference = quality.isAudioOnly ? .automatic : videoCodecPreference
        self.audioLanguage = audioLanguage
        self.subtitles = quality.isAudioOnly ? SubtitleOptions() : subtitles.effective
        self.subtitleMessage = subtitleMessage
        self.selectedMediaFormat = selectedMediaFormat
        self.thumbnailURL = thumbnailURL
        self.estimatedSizeBytes = estimatedSizeBytes
        self.playlistIndex = playlistIndex
        self.status = status
        self.progress = progress
        self.speed = speed
        self.eta = eta
        self.outputPath = outputPath
        self.outputPaths = outputPaths
        self.temporaryDirectoryPath = temporaryDirectoryPath
        self.fileSizeBytes = fileSizeBytes
        self.errorMessage = errorMessage
    }
}
