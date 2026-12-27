import Foundation

/// Local Whisper tokenizer files. Loading never falls through to the Hub:
/// a missing file or a failed local read throws, and there is no second attempt.
enum WhisperCaptionLocalTokenizer {
    /// Companion files the Base tokenizer needs besides `tokenizer.json`.
    /// WhisperKit downloads the whole Hub tokenizer if any required read fails.
    static let files = [
        "tokenizer.json",
        "tokenizer_config.json",
        "vocab.json",
        "merges.txt",
        "special_tokens_map.json",
        "added_tokens.json",
        "normalizer.json",
    ]

    enum LoadError: Error, Equatable {
        case missing(String)
    }

    /// Throws if any dependency file is absent. Does not read or download them.
    static func require(_ directory: URL) throws {
        for name in files {
            guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) else {
                throw LoadError.missing(name)
            }
        }
    }

    /// Checks every dependency, then runs `readLocal` once. Errors from that read propagate.
    static func load<T>(directory: URL, readLocal: (URL) async throws -> T) async throws -> T {
        try require(directory)
        return try await readLocal(directory)
    }
}
