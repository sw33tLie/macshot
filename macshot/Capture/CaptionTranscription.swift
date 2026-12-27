import Foundation

/// Which on-device speech engine produces caption words.
/// Apple Speech stays the default and ignores Whisper settings.
enum CaptionTranscriptionEngine: String, Codable, Sendable, CaseIterable {
    case appleSpeech
    case whisperKit
}

/// Whisper's package floor is macOS 13, and the models run on Apple Silicon.
/// Intel and older systems keep Apple Speech with no extra controls.
struct CaptionTranscriptionAvailability: Equatable, Sendable {
    var isAppleSilicon: Bool
    var isOperatingSystemSupported: Bool

    var isEligible: Bool { isAppleSilicon && isOperatingSystemSupported }

    static let minimumOperatingSystem = 13

    /// Safe from any thread: it only reads the process architecture and OS version.
    nonisolated static var current: Self {
        let silicon: Bool
        #if arch(arm64)
        silicon = true
        #else
        silicon = false
        #endif
        let supported: Bool
        if #available(macOS 13, *) { supported = true } else { supported = false }
        return Self(isAppleSilicon: silicon, isOperatingSystemSupported: supported)
    }
}

/// Saved caption engine and Whisper language. Not part of the project file.
enum CaptionTranscriptionSettings {
    static let engineKey = "captionTranscriptionEngine"
    static let languageKey = "captionWhisperLanguage"
    static let modelKey = "captionWhisperModel"

    static func engine(defaults: UserDefaults = .standard,
                       availability: CaptionTranscriptionAvailability = .current) -> CaptionTranscriptionEngine {
        guard availability.isEligible,
              let raw = defaults.string(forKey: engineKey),
              let engine = CaptionTranscriptionEngine(rawValue: raw) else { return .appleSpeech }
        return engine
    }

    static func setEngine(_ engine: CaptionTranscriptionEngine, defaults: UserDefaults = .standard) {
        defaults.set(engine.rawValue, forKey: engineKey)
    }

    /// nil means automatic detection. Unknown codes are treated as automatic.
    static func languageCode(defaults: UserDefaults = .standard) -> String? {
        WhisperCaptionLanguage.normalize(defaults.string(forKey: languageKey))
    }

    static func setLanguageCode(_ code: String?, defaults: UserDefaults = .standard) {
        if let code = WhisperCaptionLanguage.normalize(code) {
            defaults.set(code, forKey: languageKey)
        } else {
            defaults.removeObject(forKey: languageKey)
        }
    }

    /// The installed model a new transcription will use. Unknown values are Base.
    static func modelID(defaults: UserDefaults = .standard) -> String {
        WhisperCaptionModel.matching(defaults.string(forKey: modelKey)).id
    }

    static func setModelID(_ id: String, defaults: UserDefaults = .standard) {
        defaults.set(WhisperCaptionModel.matching(id).id, forKey: modelKey)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .whisperCaptionModelDidChange, object: nil)
        }
    }
}

/// Languages either multilingual Whisper model can be forced to. Automatic is the absence of a code.
enum WhisperCaptionLanguage {
    struct Choice: Equatable, Sendable {
        var code: String
        var name: String
    }

    static let choices: [Choice] = [
        .init(code: "en", name: "English"), .init(code: "es", name: "Spanish"),
        .init(code: "fr", name: "French"), .init(code: "de", name: "German"),
        .init(code: "it", name: "Italian"), .init(code: "pt", name: "Portuguese"),
        .init(code: "nl", name: "Dutch"), .init(code: "pl", name: "Polish"),
        .init(code: "ru", name: "Russian"), .init(code: "uk", name: "Ukrainian"),
        .init(code: "ja", name: "Japanese"), .init(code: "ko", name: "Korean"),
        .init(code: "zh", name: "Chinese"), .init(code: "ar", name: "Arabic"),
        .init(code: "hi", name: "Hindi"), .init(code: "tr", name: "Turkish"),
        .init(code: "sv", name: "Swedish"), .init(code: "da", name: "Danish"),
        .init(code: "fi", name: "Finnish"), .init(code: "no", name: "Norwegian"),
        .init(code: "cs", name: "Czech"), .init(code: "el", name: "Greek"),
        .init(code: "he", name: "Hebrew"), .init(code: "id", name: "Indonesian"),
        .init(code: "vi", name: "Vietnamese"), .init(code: "th", name: "Thai"),
        .init(code: "ro", name: "Romanian"), .init(code: "hu", name: "Hungarian"),
        .init(code: "sk", name: "Slovak"), .init(code: "hr", name: "Croatian"),
        .init(code: "bg", name: "Bulgarian"), .init(code: "ca", name: "Catalan"),
        .init(code: "fa", name: "Persian"), .init(code: "ms", name: "Malay"),
        .init(code: "ta", name: "Tamil"), .init(code: "tl", name: "Tagalog"),
    ]

    static func normalize(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty,
              raw != "auto" else { return nil }
        return choices.first { $0.code == raw }?.code
    }
}

/// Which caption controls the inspector shows. Unsupported Macs show none of these.
struct CaptionInspectorControls: Equatable, Sendable {
    var showsEngineMenu: Bool
    var showsWhisperOptions: Bool
    var offersModelDownload: Bool
    var offersModelImport: Bool
    var offersModelRemoval: Bool

    static func make(eligible: Bool, engine: CaptionTranscriptionEngine, allowsDownload: Bool,
                     modelInstalled: Bool) -> Self {
        let whisper = eligible && engine == .whisperKit
        return Self(showsEngineMenu: eligible,
                    showsWhisperOptions: whisper,
                    offersModelDownload: whisper && allowsDownload,
                    offersModelImport: whisper,
                    offersModelRemoval: whisper && modelInstalled)
    }
}

/// Moves chunk-local Whisper words onto the original recording clock.
enum WhisperCaptionWords {
    static func onSourceClock(_ words: [CaptionTimeline.Word], chunkStart: Double) -> [CaptionTimeline.Word] {
        words.compactMap { word in
            let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let start = word.start + chunkStart
            let end = word.end + chunkStart
            guard !text.isEmpty, end > start else { return nil }
            return CaptionTimeline.Word(text: text, start: start, end: end)
        }
    }
}
