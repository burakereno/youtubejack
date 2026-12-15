import AppKit
import Combine
import Foundation
import YouTubeJackCore

@MainActor
final class AppModel: ObservableObject {
    typealias YTDLPUpdateTimerFactory = @MainActor (TimeInterval, @escaping @MainActor @Sendable () async -> Void) -> Timer

    @Published var inputURL = "" {
        didSet {
            guard parser.parse(inputURL)?.normalizedURL != parser.parse(oldValue)?.normalizedURL else { return }
            invalidateAnalysis()
            if parser.parse(inputURL)?.normalizedURL != lastAnalyzedURL { clearLoadedMedia() }
        }
    }
    @Published var media: MediaInfo?
    @Published var playlistEntries: [PlaylistEntry] = [] {
        didSet {
            cachedAvailability = nil
            if playlistEntries.filter(\.isSelected).map(\.url) != oldValue.filter(\.isSelected).map(\.url),
               media?.kind == .playlist {
                startPlaylistFormatAnalysis()
            }
        }
    }
    @Published private(set) var playlistMetadata: [String: MediaInfo] = [:] { didSet { cachedAvailability = nil } }
    @Published private(set) var failedPlaylistURLs: Set<String> = [] { didSet { cachedAvailability = nil } }
    @Published var selectedQuality: QualityProfile
    @Published var selectedContainer: DownloadContainer
    @Published var selectedVideoCodec: VideoCodecPreference
    @Published var selectedAudioLanguage = AudioLanguageSelection.original
    @Published var subtitleOptions = SubtitleOptions() {
        didSet {
            if let data = try? JSONEncoder().encode(subtitleOptions) {
                defaults.set(data, forKey: AppPreferenceKeys.subtitleOptions)
            }
        }
    }
    @Published var queue: [DownloadItem] = [] { didSet { cachedCandidates = nil } }
    @Published var isQueuePaused = true
    @Published var isQueueProcessing = false
    @Published var isAnalyzing = false
    @Published var isAnalyzingFormats = false
    @Published var statusMessage: String?
    @Published var dependencyStatus: DependencyStatus
    @Published var ytdlpInstalledVersion: String?
    @Published var ytdlpLatestVersion: String?
    @Published var ytdlpUpdateMessage: String?
    @Published var isUpdatingYTDLP = false
    @Published private(set) var isInstallingYTDLP = false
    @Published var isSettingsPanelPresented = false
    @Published var isUpdatePanelPresented = false
    @Published private(set) var isPreparingAppUpdate = false

    private let parser = YouTubeURLParser()
    private let defaults: UserDefaults
    private let dependencyResolver: DependencyResolver
    private let metadataClient: MetadataClient
    let downloads: DownloadQueueSession
    private let ytdlpUpdateService: YTDLPUpdateService
    private let ytdlpUpdateTimerFactory: YTDLPUpdateTimerFactory
    private var ytdlpUpdateTimer: Timer?
    private var ytdlpVersionReadID = UUID()
    private let playlistAnalyzer = PlaylistAnalyzer()
    private var cachedAvailability: PlaylistAvailability? { didSet { cachedCandidates = nil } }
    private var cachedCandidates: (PlaylistAvailability.Format, SubtitleOptions, [DownloadItem])?
    private var pendingAnalysis: Task<Void, Never>?
    private var analyzeTask: Task<Void, Never>?
    private var formatTask: Task<Void, Never>?
    private var analysisID = UUID()
    private var lastAnalyzedURL = ""
    let transfer = ActiveTransfer()
    private(set) var isTerminating = false
    private var formatAnalysisID = UUID()

    init(dependencyResolver resolver: DependencyResolver = DependencyResolver(), defaults: UserDefaults = .standard,
         metadataClient: MetadataClient? = nil, ytdlpUpdateService: YTDLPUpdateService? = nil,
         ytdlpUpdateTimerFactory: @escaping YTDLPUpdateTimerFactory = { interval, action in
             AppModel.makeYTDLPUpdateTimer(interval: interval, action: action)
         }) {
        self.defaults = defaults
        downloads = DownloadQueueSession(resolver: resolver, defaults: defaults)
        dependencyResolver = resolver
        self.metadataClient = metadataClient ?? MetadataClient(service: MetadataService(dependencyResolver: resolver))
        self.ytdlpUpdateService = ytdlpUpdateService ?? YTDLPUpdateService(dependencyResolver: resolver)
        self.ytdlpUpdateTimerFactory = ytdlpUpdateTimerFactory
        dependencyStatus = resolver.resolveStatus()

        let storedQuality = defaults.string(forKey: AppPreferenceKeys.defaultQuality)
        selectedQuality = QualityProfile(rawValue: storedQuality ?? AppPreferenceDefaults.defaultQuality) ?? .q1080
        let storedContainer = defaults.string(forKey: AppPreferenceKeys.defaultContainer)
        selectedContainer = DownloadContainer(rawValue: storedContainer ?? AppPreferenceDefaults.defaultContainer) ?? .mp4
        let storedCodec = defaults.string(forKey: AppPreferenceKeys.defaultVideoCodec)
        selectedVideoCodec = VideoCodecPreference(rawValue: storedCodec ?? AppPreferenceDefaults.defaultVideoCodec) ?? .automatic
        var initialSubtitleOptions = SubtitleOptions()
        if let data = defaults.data(forKey: AppPreferenceKeys.subtitleOptions),
           let saved = try? JSONDecoder().decode(SubtitleOptions.self, from: data) {
            initialSubtitleOptions = saved
        }
        if defaults.bool(forKey: AppPreferenceKeys.subtitleAutomaticOptInMigrated) == false {
            // Earlier builds enabled automatic captions by default; require an explicit opt-in once.
            initialSubtitleOptions.includesAutomatic = false
            if let data = try? JSONEncoder().encode(initialSubtitleOptions) {
                defaults.set(data, forKey: AppPreferenceKeys.subtitleOptions)
            }
            defaults.set(true, forKey: AppPreferenceKeys.subtitleAutomaticOptInMigrated)
        }
        subtitleOptions = initialSubtitleOptions
        if selectedVideoCodec == .h264 {
            selectedContainer = .mp4
        }
        ensureDefaultDownloadDirectory()
        queue = downloads.archive.restore()
    }

    var canAnalyze: Bool {
        parser.parse(inputURL) != nil && isAnalyzing == false && isAnyDrawerPresented == false
    }

    var isAnyDrawerPresented: Bool { isSettingsPanelPresented || isUpdatePanelPresented }

    var canAddToQueue: Bool {
        guard !isTerminating, isPreparingAppUpdate == false, isAnyDrawerPresented == false else { return false }
        guard media != nil, isAnalyzing == false, isAnalyzingFormats == false else { return false }
        if subtitleOptions.isEnabled, canIncludeSubtitles, selectedSubtitleLanguageCodes.isEmpty { return false }
        if media?.kind == .video, media?.formatAvailability.isKnown == false {
            return false
        }
        guard isQualityAvailable(selectedQuality) else { return false }
        if selectedQuality.isVideoQuality, isContainerAvailable(selectedContainer, for: selectedQuality) == false {
            return false
        }
        if media?.kind == .playlist {
            return playlistQueueCount > 0
        }
        return true
    }

    var canToggleQueue: Bool {
        guard isPreparingAppUpdate == false else { return false }
        return queue.contains { $0.status == .pending || $0.status == .running }
    }

    private var hasUnfinishedDownloads: Bool {
        isQueueProcessing || downloads.isActive || queue.contains { $0.status == .pending || $0.status == .running }
    }

    var canInstallAppUpdate: Bool { isPreparingAppUpdate == false && hasUnfinishedDownloads == false }

    @discardableResult
    func installAppUpdate(using updater: UpdateChecker) -> Task<Void, Never>? {
        guard canInstallAppUpdate else {
            updater.reportInstallationBlocked()
            presentUpdatePanel()
            return nil
        }
        return updater.downloadAndInstall(canInstall: { [weak self] in
            self?.hasUnfinishedDownloads == false
        }, onPreparationChanged: { [weak self] in
            self?.isPreparingAppUpdate = $0
        })
    }

    var canClearQueue: Bool {
        queue.contains { $0.status != .running }
    }

    var queueControlTitle: String {
        isQueuePaused ? L10n.string("Start") : L10n.string("Pause")
    }

    var queueControlIcon: String {
        isQueuePaused ? "play.fill" : "pause.fill"
    }

    var formatSelectionDetail: String {
        if media?.kind == .playlist {
            let availability = playlistAvailability
            if availability.selectedEntries.isEmpty { return L10n.string("Select playlist videos to see download options.") }
            if isAnalyzingFormats {
                return L10n.string("Checking selected videos: %lld/%lld.", defaultValue: "Checking selected videos: \(availability.checkedCount + availability.failedCount)/\(availability.selectedEntries.count).")
            }
            if availability.failedCount > 0 {
                return L10n.string("Could not check options for %lld videos. They will be checked again when downloaded.", defaultValue: "Could not check options for \(availability.failedCount) videos. They will be checked again when downloaded.")
            }
            let matching = availability.matchingCount(selectedFormat)
            return L10n.string("The selected video and audio options are available for %lld/%lld videos.", defaultValue: "The selected video and audio options are available for \(matching)/\(availability.selectedEntries.count) videos.")
        }
        if isAnalyzingFormats {
            return L10n.string("Analyzing formats…")
        }
        if media?.formatAvailability.isKnown == false {
            return L10n.string("Availability is checked separately for each playlist video.")
        }
        if selectedQuality.isAudioOnly {
            return selectedQuality.detail
        }
        if isQualityAvailable(selectedQuality) == false || isContainerAvailable(selectedContainer, for: selectedQuality) == false {
            return L10n.string("This video stream is unavailable at the selected resolution or format. Choose another option.")
        }
        return "\(selectedQuality.title) · \(selectedVideoCodec.title) · \(selectedContainer.title)"
    }

    var maxResolutionDetail: String? {
        guard media?.kind != .playlist else { return nil }
        guard selectedQuality.isVideoQuality else { return nil }
        guard
            let availability = media?.formatAvailability,
            availability.isKnown,
            let maxHeight = availability.maxVideoHeight(codec: selectedVideoCodec, audioLanguage: selectedAudioLanguage)
        else {
            return nil
        }
        if selectedVideoCodec == .automatic {
            return L10n.string("The maximum resolution for this video is %lldp.", defaultValue: "The maximum resolution for this video is \(maxHeight)p.")
        }
        return L10n.string("Maximum resolution for %@: %lldp.", defaultValue: "Maximum resolution for \(selectedVideoCodec.title): \(maxHeight)p.")
    }

    func isQualityAvailable(_ profile: QualityProfile) -> Bool {
        if media?.kind == .playlist {
            return playlistAvailability.supports(.init(quality: profile, container: nil, codec: selectedVideoCodec, audio: selectedAudioLanguage))
        }
        return media?.formatAvailability.isResolutionAvailable(profile, codec: selectedVideoCodec, audioLanguage: selectedAudioLanguage) ?? true
    }

    func isContainerAvailable(_ container: DownloadContainer, for profile: QualityProfile) -> Bool {
        guard selectedVideoCodec.allows(container) else { return false }
        if media?.kind == .playlist {
            return playlistAvailability.supports(.init(quality: profile, container: container, codec: selectedVideoCodec, audio: selectedAudioLanguage))
        }
        return media?.formatAvailability.isContainerAvailable(container, for: profile, codec: selectedVideoCodec, audioLanguage: selectedAudioLanguage) ?? true
    }

    func isVideoCodecAvailable(_ codec: VideoCodecPreference) -> Bool {
        guard selectedQuality.isVideoQuality else { return false }
        if media?.kind == .playlist {
            return playlistAvailability.supports(.init(quality: selectedQuality, container: nil, codec: codec, audio: selectedAudioLanguage))
        }
        return media?.formatAvailability.isResolutionAvailable(selectedQuality, codec: codec, audioLanguage: selectedAudioLanguage) ?? true
    }

    func updateSelectedQuality(_ quality: QualityProfile) {
        raisedFromQuality = nil
        selectedQuality = quality
        reconcileSelectionWithAvailability()
    }

    var audioLanguages: [AudioLanguage] {
        if media?.kind == .playlist { return isAnalyzingFormats ? [] : playlistAvailability.audioLanguages }
        return media?.formatAvailability.audioLanguages ?? []
    }

    var playlistAvailability: PlaylistAvailability {
        if let cachedAvailability { return cachedAvailability }
        let snapshot = PlaylistAvailability(entries: playlistEntries, metadataByURL: playlistMetadata, failedURLs: failedPlaylistURLs)
        cachedAvailability = snapshot
        return snapshot
    }

    private var selectedFormat: PlaylistAvailability.Format {
        .init(quality: selectedQuality, container: selectedContainer, codec: selectedVideoCodec, audio: selectedAudioLanguage)
    }

    var formatAnalysisTitle: String {
        guard media?.kind == .playlist else { return L10n.string("Analyzing formats") }
        let availability = playlistAvailability
        return L10n.string("Checking videos · %lld/%lld", defaultValue: "Checking videos · \(availability.checkedCount + availability.failedCount)/\(availability.selectedEntries.count)")
    }

    var formatAnalysisProgress: Double? {
        guard media?.kind == .playlist else { return nil }
        let availability = playlistAvailability
        let total = availability.selectedEntries.count
        guard total > 0 else { return nil }
        return Double(availability.checkedCount + availability.failedCount) / Double(total)
    }

    var formatAnalysisDetail: String? {
        guard media?.kind == .playlist else { return nil }
        let availability = playlistAvailability
        let total = availability.selectedEntries.count
        guard total > 0 else { return nil }
        // Keep 100% reserved for when every selected video has been checked.
        let percentage = (availability.checkedCount + availability.failedCount) * 100 / total
        return L10n.string("%lld%% · %lld videos remaining", defaultValue: "\(percentage)% · \(availability.pendingCount) videos remaining")
    }

    var queuedAudioLanguage: AudioLanguageSelection {
        selectedAudioLanguage.resolved(in: media?.formatAvailability ?? .unknown)
    }

    func updateSelectedAudioLanguage(_ language: AudioLanguageSelection) {
        selectedAudioLanguage = language
        reconcileSelectionWithAvailability()
    }

    var subtitleLanguages: [SubtitleLanguage] {
        subtitleAvailability.languages
    }

    var selectableSubtitleLanguages: [SubtitleLanguage] {
        subtitleLanguages.filter { $0.hasManual || subtitleOptions.includesAutomatic && $0.hasAutomatic }
    }

    var hasOnlyAutomaticSubtitles: Bool {
        subtitleAvailability.isKnown && subtitleLanguages.isEmpty == false &&
            subtitleLanguages.allSatisfy { $0.hasManual == false && $0.hasAutomatic }
    }

    var subtitleAvailability: SubtitleAvailability {
        media?.kind == .playlist ? (isAnalyzingFormats ? .unknown : playlistAvailability.subtitleAvailability) : media?.subtitleAvailability ?? .unknown
    }

    var canIncludeSubtitles: Bool {
        guard selectedQuality.isVideoQuality else { return false }
        if media?.kind == .playlist, playlistAvailability.selectedEntries.isEmpty { return false }
        // Unknown availability is not evidence that captions are absent.
        return subtitleAvailability.isKnown == false || selectableSubtitleLanguages.isEmpty == false
    }

    var includesSubtitles: Bool {
        get { canIncludeSubtitles && subtitleOptions.isEnabled }
        set { subtitleOptions.isEnabled = newValue }
    }

    var includesAutomaticSubtitles: Bool {
        get { subtitleOptions.includesAutomatic }
        set { subtitleOptions.includesAutomatic = newValue }
    }

    var queuedSubtitleOptions: SubtitleOptions {
        guard subtitleOptions.isEnabled, canIncludeSubtitles else { return SubtitleOptions() }
        var options = subtitleOptions
        options.languageCodes = selectedSubtitleLanguageCodes
        return options
    }

    func setSubtitleLanguage(_ code: String, selected: Bool) {
        var codes = Set(selectedSubtitleLanguageCodes)
        if selected { codes.insert(code) } else { codes.remove(code) }
        subtitleOptions.languageCodes = codes.sorted()
    }

    var selectedSubtitleLanguageCodes: [String] {
        let preferred = subtitleOptions.languageCodes
        guard !preferred.isEmpty else { return [] }
        let availability = subtitleAvailability
        guard availability.isKnown else { return preferred }
        let eligible = availability.languages.filter { $0.hasManual || subtitleOptions.includesAutomatic && $0.hasAutomatic }
        let codes = Set(eligible.map(\.code))
        let selected = preferred.filter(codes.contains)
        return selected.isEmpty ? eligible.prefix(1).map(\.code) : selected
    }

    func updateSelectedContainer(_ container: DownloadContainer) {
        if selectedVideoCodec.allows(container) == false {
            selectedVideoCodec = .automatic
        }
        selectedContainer = container
        reconcileSelectionWithAvailability()
    }

    func updateSelectedVideoCodec(_ codec: VideoCodecPreference) {
        selectedVideoCodec = codec
        if codec == .h264 {
            selectedContainer = .mp4
        }
        reconcileSelectionWithAvailability()
    }

    func updateDefaultQuality(_ quality: QualityProfile) {
        defaults.set(quality.rawValue, forKey: AppPreferenceKeys.defaultQuality)
        updateSelectedQuality(quality)
    }

    func updateDefaultContainer(_ container: DownloadContainer) {
        defaults.set(container.rawValue, forKey: AppPreferenceKeys.defaultContainer)
        let codec = VideoCodecPreference(rawValue: defaults.string(forKey: AppPreferenceKeys.defaultVideoCodec) ?? "") ?? .automatic
        if codec.allows(container) == false { defaults.set(VideoCodecPreference.automatic.rawValue, forKey: AppPreferenceKeys.defaultVideoCodec) }
        updateSelectedContainer(container)
    }

    func updateDefaultVideoCodec(_ codec: VideoCodecPreference) {
        defaults.set(codec.rawValue, forKey: AppPreferenceKeys.defaultVideoCodec)
        if codec == .h264 { defaults.set(DownloadContainer.mp4.rawValue, forKey: AppPreferenceKeys.defaultContainer) }
        updateSelectedVideoCodec(codec)
    }

    private func applySavedDownloadDefaults() {
        selectedQuality = QualityProfile(rawValue: defaults.string(forKey: AppPreferenceKeys.defaultQuality) ?? "") ?? .q1080
        selectedContainer = DownloadContainer(rawValue: defaults.string(forKey: AppPreferenceKeys.defaultContainer) ?? "") ?? .mp4
        selectedVideoCodec = VideoCodecPreference(rawValue: defaults.string(forKey: AppPreferenceKeys.defaultVideoCodec) ?? "") ?? .automatic
        if selectedVideoCodec == .h264 { selectedContainer = .mp4 }
    }

    func refreshDependencies() {
        dependencyStatus = dependencyResolver.resolveStatus()
        Task { await refreshYTDLPVersion() }
    }

    func refreshYTDLPVersion() async {
        guard isInstallingYTDLP == false else { return }
        let readID = ytdlpVersionReadID
        let version = await ytdlpUpdateService.installedVersion()
        guard readID == ytdlpVersionReadID, isInstallingYTDLP == false else { return }
        ytdlpInstalledVersion = version
    }

    var canUpdateYTDLP: Bool {
        guard isUpdatingYTDLP == false, isPreparingAppUpdate == false,
              let latest = ytdlpLatestVersion, latest.isEmpty == false else { return false }
        guard let installed = ytdlpInstalledVersion, installed.isEmpty == false else { return true }
        return latest.compare(installed, options: .numeric) == .orderedDescending
    }

    var shouldShowYTDLPToolbarUpdate: Bool {
        if isInstallingYTDLP { return true }
        guard let installed = ytdlpInstalledVersion, installed.isEmpty == false,
              let latest = ytdlpLatestVersion, latest.isEmpty == false else { return false }
        return latest.compare(installed, options: .numeric) == .orderedDescending
    }

    func startYTDLPUpdateChecks() async {
        guard ytdlpUpdateTimer == nil else { return }
        ytdlpUpdateTimer = ytdlpUpdateTimerFactory(2 * 60 * 60) { [weak self] in
            await self?.checkYTDLPUpdate(reportsStatus: false)
        }
        await checkYTDLPUpdate(reportsStatus: false)
    }

    func stopYTDLPUpdateChecks() {
        ytdlpUpdateTimer?.invalidate()
        ytdlpUpdateTimer = nil
    }

    private static func makeYTDLPUpdateTimer(interval: TimeInterval, action: @escaping @MainActor @Sendable () async -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in
            Task { @MainActor in await action() }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    func checkYTDLPUpdate() async {
        await checkYTDLPUpdate(reportsStatus: true)
    }

    private func checkYTDLPUpdate(reportsStatus: Bool) async {
        guard isUpdatingYTDLP == false else { return }
        isUpdatingYTDLP = true
        if reportsStatus { ytdlpUpdateMessage = L10n.string("Checking yt-dlp…") }
        defer { isUpdatingYTDLP = false }

        ytdlpVersionReadID = UUID()
        let installedVersion = await ytdlpUpdateService.installedVersion()
        ytdlpInstalledVersion = installedVersion

        do {
            let latestRelease = try await ytdlpUpdateService.latestRelease(installedVersion: installedVersion)
            ytdlpLatestVersion = latestRelease.version

            guard reportsStatus else { return }
            if let installedVersion, latestRelease.version.compare(installedVersion, options: .numeric) != .orderedDescending {
                ytdlpUpdateMessage = L10n.string("yt-dlp is up to date.")
            } else if installedVersion == nil {
                ytdlpUpdateMessage = L10n.string("yt-dlp is ready to download.")
            } else {
                ytdlpUpdateMessage = L10n.string("New version available: %@", defaultValue: "New version available: \(latestRelease.version)")
            }
        } catch {
            if reportsStatus {
                ytdlpUpdateMessage = L10n.string("Could not check the latest version: %@", defaultValue: "Could not check the latest version: \(error.localizedDescription)")
            }
        }
    }

    func updateYTDLP() async {
        guard canUpdateYTDLP else { return }
        ytdlpVersionReadID = UUID()
        isUpdatingYTDLP = true
        isInstallingYTDLP = true
        defer {
            isUpdatingYTDLP = false
            isInstallingYTDLP = false
        }
        ytdlpUpdateMessage = L10n.string("Downloading yt-dlp…")

        do {
            let result = try await ytdlpUpdateService.installLatest()
            dependencyStatus = dependencyResolver.resolveStatus()
            ytdlpInstalledVersion = result.version
            ytdlpLatestVersion = result.version
            ytdlpUpdateMessage = L10n.string("yt-dlp %@ installed.", defaultValue: "yt-dlp \(result.version) installed.")
        } catch {
            ytdlpUpdateMessage = error.localizedDescription
        }
    }

    func presentSettingsPanel() {
        clearKeyboardFocus()
        isUpdatePanelPresented = false
        isSettingsPanelPresented = true
    }

    func toggleSettingsPanel() {
        if isSettingsPanelPresented {
            isSettingsPanelPresented = false
        } else {
            presentSettingsPanel()
        }
    }

    func presentUpdatePanel() {
        clearKeyboardFocus()
        isSettingsPanelPresented = false
        isUpdatePanelPresented = true
    }

    func toggleUpdatePanel() {
        if isUpdatePanelPresented {
            isUpdatePanelPresented = false
        } else {
            presentUpdatePanel()
        }
    }

    private func clearKeyboardFocus() {
        NSApp?.keyWindow?.makeFirstResponder(nil)
    }

    private var didCheckClipboard = false

    func detectClipboardURL() {
        guard !didCheckClipboard, inputURL.isEmpty else { return }
        didCheckClipboard = true
        guard let value = NSPasteboard.general.string(forType: .string), parser.parse(value) != nil else {
            return
        }
        inputURL = value
        scheduleAnalyzeForCurrentURL()
    }

    func pasteFromClipboard() {
        guard let value = NSPasteboard.general.string(forType: .string) else { return }
        inputURL = value
        scheduleAnalyzeForCurrentURL()
    }

    func clearCurrentInput() {
        inputURL = ""
        statusMessage = nil
        clearLoadedMedia()
    }

    func scheduleAnalyzeForCurrentURL() {
        guard !isAnalyzing else { return }
        pendingAnalysis?.cancel()
        let trimmedURL = inputURL.trimmingCharacters(in: .whitespacesAndNewlines)

        guard trimmedURL.isEmpty == false else {
            statusMessage = nil
            clearLoadedMedia()
            return
        }

        guard parser.parse(trimmedURL) != nil else {
            if trimmedURL != lastAnalyzedURL {
                clearLoadedMedia()
            }
            return
        }

        pendingAnalysis = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 650_000_000)
            guard Task.isCancelled == false else { return }
            self?.pendingAnalysis = nil
            await self?.analyzeCurrentURL()
        }
    }

    func analyzeCurrentURL() async {
        pendingAnalysis?.cancel()
        pendingAnalysis = nil
        if let analyzeTask {
            await analyzeTask.value
            return
        }
        analysisID = UUID()
        let requestID = analysisID
        let task = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await performAnalysis(requestID)
        }
        analyzeTask = task
        await task.value
        if analysisID == requestID { analyzeTask = nil }
    }

    private func performAnalysis(_ requestID: UUID) async {
        let trimmedURL = inputURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsedURL = parser.parse(trimmedURL) else {
            clearLoadedMedia()
            statusMessage = AppError.invalidYouTubeURL.localizedDescription
            return
        }
        guard parsedURL.normalizedURL != lastAnalyzedURL || media == nil else {
            if media?.kind == .playlist, isAnalyzingFormats == false, failedPlaylistURLs.isEmpty == false {
                failedPlaylistURLs = []
                startPlaylistFormatAnalysis()
            } else if media?.kind == .video, media?.formatAvailability.isKnown == false, isAnalyzingFormats == false {
                statusMessage = nil
                startFormatAnalysisIfNeeded(for: parsedURL.normalizedURL)
            }
            return
        }
        if parsedURL.normalizedURL != lastAnalyzedURL {
            selectedAudioLanguage = .original
            applySavedDownloadDefaults()
        }

        formatTask?.cancel()
        formatAnalysisID = UUID()
        isAnalyzing = true
        isAnalyzingFormats = false
        media = nil
        playlistEntries = []
        playlistMetadata = [:]
        failedPlaylistURLs = []
        statusMessage = nil
        dependencyStatus = dependencyResolver.resolveStatus()

        do {
            let result = try await metadataClient.fetchPreview(parsedURL.normalizedURL)
            guard isCurrentAnalysis(requestID, url: parsedURL.normalizedURL), Task.isCancelled == false else { return }
            media = result.media
            playlistEntries = result.entries
            lastAnalyzedURL = parsedURL.normalizedURL
            reconcileSelectionWithAvailability()
            isAnalyzing = false
            startFormatAnalysisIfNeeded(for: parsedURL.normalizedURL)
        } catch {
            guard isCurrentAnalysis(requestID, url: parsedURL.normalizedURL) else { return }
            if error is CancellationError { isAnalyzing = false; return }
            clearLoadedMedia()
            statusMessage = error.localizedDescription
        }
    }

    private func startFormatAnalysisIfNeeded(for url: String) {
        if media?.kind == .playlist {
            startPlaylistFormatAnalysis()
            return
        }
        guard media?.kind == .video, media?.formatAvailability.isKnown == false else { return }

        formatTask?.cancel()
        formatAnalysisID = UUID()
        let requestID = formatAnalysisID
        isAnalyzingFormats = true
        formatTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.metadataClient.fetch(url)
                guard Task.isCancelled == false, self.formatAnalysisID == requestID, self.lastAnalyzedURL == url,
                      self.parser.parse(self.inputURL)?.normalizedURL == url else { return }
                self.media = result.media
                self.playlistEntries = result.entries
                self.reconcileSelectionWithAvailability()
                self.statusMessage = nil
            } catch {
                guard Task.isCancelled == false, self.formatAnalysisID == requestID, self.lastAnalyzedURL == url else { return }
                self.statusMessage = error.localizedDescription
            }
            self.isAnalyzingFormats = false
        }
    }

    private func startPlaylistFormatAnalysis() {
        guard media?.kind == .playlist, isAnalyzing == false else { return }
        var seen = Set<String>()
        let urls = playlistEntries.filter(\.isSelected).map(\.url).filter {
            seen.insert($0).inserted && playlistMetadata[$0] == nil && !failedPlaylistURLs.contains($0)
        }
        isAnalyzingFormats = !urls.isEmpty
        playlistAnalyzer.select(urls, client: metadataClient) { [weak self] url, info in
            if let info, info.kind == .video, info.formatAvailability.isKnown {
                self?.playlistMetadata[url] = info
            } else {
                self?.failedPlaylistURLs.insert(url)
            }
        } finished: { [weak self] in
            self?.isAnalyzingFormats = false
            self?.reconcileSelectionWithAvailability()
        }
    }

    func setAllPlaylistEntries(_ selected: Bool) {
        playlistEntries = playlistEntries.map { entry in
            var copy = entry
            copy.isSelected = selected
            return copy
        }
    }

    var playlistQueueCount: Int {
        guard let media, !isAnalyzingFormats else { return 0 }
        return queueCandidates(for: media).count
    }

    private func queueCandidates(for media: MediaInfo) -> [DownloadItem] {
        let subtitles = queuedSubtitleOptions
        if media.kind == .playlist, let cachedCandidates,
           cachedCandidates.0 == selectedFormat, cachedCandidates.1 == subtitles { return cachedCandidates.2 }
        var existing = Set(queue.lazy.filter { $0.status != .cancelled }.map(DownloadRequest.init))
        func candidate(url: String, title: String, info: MediaInfo?, image: URL?, index: Int?) -> DownloadItem? {
            guard let parsed = parser.parse(url), !parsed.isPlaylist else { return nil }
            let language = selectedAudioLanguage.resolved(in: info?.formatAvailability ?? .unknown)
            var item = DownloadItem(
                url: parsed.normalizedURL, title: title, quality: selectedQuality, container: selectedContainer,
                videoCodecPreference: selectedVideoCodec, audioLanguage: language, subtitles: subtitles,
                thumbnailURL: image, estimatedSizeBytes: index == nil ? estimatedSizeBytes(for: media) : nil,
                playlistIndex: index
            )
            if item.subtitles.isEnabled { item.subtitleCatalog = info?.subtitleAvailability.catalog?.matching(item.subtitles) }
            return existing.insert(DownloadRequest(item)).inserted ? item : nil
        }
        if media.kind == .playlist {
            let items = playlistAvailability.selectedEntries.compactMap {
                candidate(url: $0.url, title: $0.title, info: playlistMetadata[$0.url], image: $0.thumbnailURL, index: $0.index)
            }
            cachedCandidates = (selectedFormat, subtitles, items)
            return items
        }
        return [candidate(url: media.webpageURL, title: media.title, info: media, image: media.thumbnailURL, index: nil)].compactMap { $0 }
    }

    func prepareForTermination() async {
        isTerminating = true
        invalidateAnalysis()
        pauseQueue()
        await downloads.waitUntilIdle()
        saveQueue()
    }

    func addSelectedToQueue() {
        guard let media else {
            statusMessage = AppError.noMediaLoaded.localizedDescription
            return
        }
        guard canAddToQueue else { return }

        var newItems = queueCandidates(for: media)
        let destination = currentDownloadDirectoryURL()
        for index in newItems.indices {
            newItems[index].destinationDirectoryURL = destination
        }
        guard newItems.isEmpty == false else {
            statusMessage = L10n.string("The selected videos are already queued.")
            return
        }

        statusMessage = nil
        queue.append(contentsOf: newItems)
        saveQueue()
        if isQueuePaused == false {
            startQueueIfNeeded()
        }
    }

    private func currentDownloadDirectory() -> String {
        defaults.string(forKey: AppPreferenceKeys.downloadDirectory) ?? AppPreferenceDefaults.downloadDirectory
    }

    func currentDownloadDirectoryURL() -> URL {
        if let bookmark = defaults.data(forKey: AppPreferenceKeys.downloadDirectoryBookmark) {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                if isStale, let refreshedBookmark = try? url.bookmarkData(
                    options: .withSecurityScope,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                ) {
                    defaults.set(refreshedBookmark, forKey: AppPreferenceKeys.downloadDirectoryBookmark)
                }
                return url
            }
        }
        return URL(fileURLWithPath: currentDownloadDirectory())
    }

    private func ensureDefaultDownloadDirectory() {
        if defaults.string(forKey: AppPreferenceKeys.downloadDirectory) == nil {
            defaults.set(AppPreferenceDefaults.downloadDirectory, forKey: AppPreferenceKeys.downloadDirectory)
        }
        if defaults.string(forKey: AppPreferenceKeys.defaultQuality) == nil {
            defaults.set(AppPreferenceDefaults.defaultQuality, forKey: AppPreferenceKeys.defaultQuality)
        }
        if defaults.string(forKey: AppPreferenceKeys.defaultContainer) == nil {
            defaults.set(AppPreferenceDefaults.defaultContainer, forKey: AppPreferenceKeys.defaultContainer)
        }
        if defaults.string(forKey: AppPreferenceKeys.defaultVideoCodec) == nil {
            defaults.set(AppPreferenceDefaults.defaultVideoCodec, forKey: AppPreferenceKeys.defaultVideoCodec)
        }
    }

    @Published private(set) var raisedFromQuality: QualityProfile?

    private func selectNearestQuality() {
        if let requested = raisedFromQuality {
            if isQualityAvailable(requested) {
                selectedQuality = requested
                raisedFromQuality = nil
                return
            }
            selectedQuality = requested
            raisedFromQuality = nil
        }
        guard let height = selectedQuality.height, !isQualityAvailable(selectedQuality) else { return }
        let options = QualityProfile.allCases.filter { $0.height != nil && isQualityAvailable($0) }
        if let lower = options.first(where: { ($0.height ?? 0) <= height }) {
            selectedQuality = lower
        } else if let higher = options.last {
            raisedFromQuality = selectedQuality
            selectedQuality = higher
        }
    }

    private func reconcileSelectionWithAvailability() {
        guard let media else { return }

        if media.kind == .playlist {
            let availability = playlistAvailability
            guard availability.selectedEntries.isEmpty == false, availability.pendingCount == 0 else { return }
            if availability.isComplete, selectedAudioLanguage.isOriginal == false,
               audioLanguages.contains(where: { $0.code == selectedAudioLanguage.languageCode }) == false {
                selectedAudioLanguage = .original
            }
            if selectedQuality.isVideoQuality, isVideoCodecAvailable(selectedVideoCodec) == false {
                selectedVideoCodec = .automatic
            }
            selectNearestQuality()
            if selectedQuality.isVideoQuality, isContainerAvailable(selectedContainer, for: selectedQuality) == false,
               let container = DownloadContainer.allCases.first(where: { isContainerAvailable($0, for: selectedQuality) }) {
                selectedContainer = container
            }
            return
        }

        if media.kind == .video, media.formatAvailability.isKnown,
           selectedAudioLanguage.isOriginal == false,
           media.formatAvailability.audioLanguages.contains(where: { $0.code == selectedAudioLanguage.languageCode }) == false {
            selectedAudioLanguage = .original
        }

        if media.formatAvailability.isKnown, selectedQuality.isVideoQuality,
           isVideoCodecAvailable(selectedVideoCodec) == false {
            selectedVideoCodec = .automatic
        }

        selectNearestQuality()

        guard selectedQuality.isVideoQuality else { return }

        if let container = media.formatAvailability.preferredContainer(
            for: selectedQuality, preferred: selectedContainer, codec: selectedVideoCodec, audioLanguage: selectedAudioLanguage
        ) {
            selectedContainer = container
        }
    }

    private func estimatedSizeBytes(for media: MediaInfo) -> Int64? {
        media.formatAvailability.estimatedDownloadSizeBytes(
            for: selectedQuality,
            container: selectedContainer,
            codec: selectedVideoCodec,
            audioLanguage: selectedAudioLanguage
        )
    }

    private func clearLoadedMedia() {
        invalidateAnalysis()
        formatTask?.cancel()
        formatAnalysisID = UUID()
        media = nil
        raisedFromQuality = nil
        selectedAudioLanguage = .original
        playlistEntries = []
        playlistMetadata = [:]
        failedPlaylistURLs = []
        lastAnalyzedURL = ""
        isAnalyzing = false
        isAnalyzingFormats = false
    }

    private func invalidateAnalysis() {
        analysisID = UUID()
        pendingAnalysis?.cancel()
        analyzeTask?.cancel()
        analyzeTask = nil
        playlistAnalyzer.cancel()
        formatTask?.cancel()
        formatAnalysisID = UUID()
        isAnalyzing = false
        isAnalyzingFormats = false
    }

    private func isCurrentAnalysis(_ requestID: UUID, url: String) -> Bool {
        analysisID == requestID && parser.parse(inputURL)?.normalizedURL == url
    }
}
