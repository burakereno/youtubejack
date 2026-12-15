import Foundation

public enum SubtitleDelivery: String, CaseIterable, Codable, Identifiable, Sendable {
    case embedded
    case separateFile
    public var id: String { rawValue }
    public var title: String { self == .embedded ? L10n.string("Embed in video") : L10n.string("Save separate file") }
}

public enum SubtitleFormat: String, CaseIterable, Codable, Identifiable, Sendable {
    case srt
    case vtt
    public var id: String { rawValue }
    public var title: String { rawValue.uppercased() }
}

public struct SubtitleOptions: Hashable, Codable, Sendable {
    public var isEnabled: Bool
    public var languageCodes: [String]
    public var includesAutomatic: Bool
    public var delivery: SubtitleDelivery
    public var format: SubtitleFormat

    public init(
        isEnabled: Bool = false,
        languageCodes: [String] = ["tr"],
        includesAutomatic: Bool = false,
        delivery: SubtitleDelivery = .embedded,
        format: SubtitleFormat = .srt
    ) {
        self.isEnabled = isEnabled
        self.languageCodes = Array(Set(languageCodes.filter(SubtitleLanguage.isValidCode))).sorted()
        self.includesAutomatic = includesAutomatic
        self.delivery = delivery
        self.format = format
    }

    public var effective: Self {
        guard isEnabled else { return Self() }
        var options = self
        options.languageCodes = Array(Set(languageCodes)).sorted()
        if delivery == .embedded { options.format = .srt }
        return options
    }

    public var languageSelector: String {
        languageCodes.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: ",")
    }

    public var summary: String {
        languageCodes.map { SubtitleLanguage.localizedName(for: $0) }.joined(separator: ", ")
    }
}

public struct SubtitleLanguage: Identifiable, Equatable, Sendable {
    public let code: String
    private let providedName: String?
    public var name: String { providedName ?? Self.localizedName(for: code) }
    public let hasManual: Bool
    public let hasAutomatic: Bool
    public var id: String { code }

    public init(code: String, name: String? = nil, hasManual: Bool, hasAutomatic: Bool) {
        self.code = code
        self.providedName = name
        self.hasManual = hasManual
        self.hasAutomatic = hasAutomatic
    }

    public static func localizedName(for code: String) -> String {
        let base = code.replacingOccurrences(of: "-orig", with: "")
        let name = L10n.locale.localizedString(forIdentifier: base) ?? base
        return code.hasSuffix("-orig") ? L10n.string("%@ (original)", defaultValue: "\(name) (original)") : name
    }

    public static func canonicalCode(for code: String) -> String {
        let base = code.replacingOccurrences(of: "-orig", with: "")
        // YouTube can suffix publisher tracks with an opaque caption-track ID.
        let parts = base.split(separator: "-")
        if parts.dropFirst().contains(where: { $0.count > 8 }) {
            return String(parts.first ?? Substring(base))
        }
        return base
    }

    public static func isValidCode(_ code: String) -> Bool {
        code != "live_chat" && code.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]*$", options: .regularExpression) != nil
    }

    public var sourceTitle: String {
        hasManual ? L10n.string("Publisher") : L10n.string("Automatic / translated")
    }

    /// ffmpeg/MP4 use ISO 639-2 codes for track language metadata.
    public var metadataLanguage: String {
        let base = String(code.split(separator: "-").first ?? Substring(code))
        return ["tr": "tur", "en": "eng", "de": "deu", "fr": "fra", "es": "spa",
                "it": "ita", "pt": "por", "ru": "rus", "ja": "jpn", "ko": "kor",
                "zh": "zho", "ar": "ara", "nl": "nld", "pl": "pol", "uk": "ukr",
                "hi": "hin", "el": "ell", "sv": "swe", "da": "dan", "fi": "fin",
                "no": "nor", "cs": "ces", "ro": "ron", "hu": "hun", "id": "ind",
                "vi": "vie", "th": "tha", "he": "heb", "fa": "fas"][base] ?? "und"
    }
}

public struct SubtitleCatalog: Codable, Equatable, Sendable {
    let manual: [String]
    let automatic: [String]

    public func matching(_ options: SubtitleOptions) -> Self? {
        let tracks = select(options)
        guard !tracks.isEmpty, tracks.count == options.languageCodes.count else { return nil }
        return Self(manual: tracks.filter { !$0.isAutomatic }.map(\.trackCode),
                    automatic: tracks.filter(\.isAutomatic).map(\.trackCode))
    }

    func select(_ options: SubtitleOptions) -> [(code: String, trackCode: String, isAutomatic: Bool)] {
        return options.languageCodes.compactMap { code in
            let publisher = manual.filter { SubtitleLanguage.canonicalCode(for: $0) == code }
                .sorted { left, right in left == right ? false : left == code ? true : right == code ? false : left < right }.first
            if let publisher { return (code, publisher, false) }
            guard options.includesAutomatic else { return nil }
            let generated = automatic.filter { SubtitleLanguage.canonicalCode(for: $0) == code }
                .sorted { left, right in left.hasSuffix("-orig") != right.hasSuffix("-orig") ? left.hasSuffix("-orig") : left < right }.first
            return generated.map { (code, $0, true) }
        }
    }
}

public struct SubtitleAvailability: Equatable, Sendable {
    public internal(set) var catalog: SubtitleCatalog?
    public let isKnown: Bool
    public let languages: [SubtitleLanguage]
    public static let unknown = SubtitleAvailability(isKnown: false, languages: [])

    public init(isKnown: Bool, languages: [SubtitleLanguage]) {
        self.isKnown = isKnown
        self.languages = languages.sorted {
            func priority(_ code: String) -> Int { code == "tr" ? 0 : code == "en" ? 1 : 2 }
            let left = priority($0.code)
            let right = priority($1.code)
            return left == right ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : left < right
        }
    }
}
