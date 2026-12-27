import Foundation

/// XPC boundary for one local Whisper transcription.
///
/// The helper loads a model folder it is given and must refuse any job that
/// asks it to download. Words come back on the audio file's own clock.
@objc nonisolated protocol WhisperCaptionHelperXPC {
    func transcribe(_ request: Data, reply: @escaping (Data?, String?) -> Void)
}

/// JSON spoken across the Whisper helper connection.
nonisolated enum WhisperCaptionWire {
    /// Reply string the helper uses when the app cancels. Not a localization key.
    static let cancelled = "Whisper transcription cancelled"

    nonisolated struct Job: Codable, Equatable, Sendable {
        var audioPath: String
        var modelDirectory: String
        /// nil detects the language. A code forces that language.
        var languageCode: String?
        /// Inference never downloads. The helper rejects `true`.
        var allowModelDownload: Bool

        init(audioPath: String, modelDirectory: String, languageCode: String?) {
            self.audioPath = audioPath
            self.modelDirectory = modelDirectory
            self.languageCode = languageCode
            self.allowModelDownload = false
        }
    }

    nonisolated struct Word: Codable, Equatable, Sendable {
        var text: String
        var start: Double
        var end: Double
    }

    nonisolated struct Result: Codable, Equatable, Sendable {
        var words: [Word]
    }

    /// A job may run only when it carries a local model and forbids download.
    static func allowsInference(_ job: Job) -> Bool {
        job.allowModelDownload == false && !job.audioPath.isEmpty && !job.modelDirectory.isEmpty
    }
}
