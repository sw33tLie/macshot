import Foundation
import NaturalLanguage
import WhisperKit

// macshotWhisper.xpc: on-device Whisper for Apple Silicon, macOS 13 and later.
// The app stays on macOS 12.3 and does not link WhisperKit. This process never
// downloads a model. `download` is false, and a job that asks to download is
// rejected before WhisperKit is created. A stuck Core ML load ends the process;
// launchd starts a fresh one on the next connection.

private enum WhisperCaptionEngineError: Error {
    case refusedDownload
    case incomplete(String)
}

private actor WhisperCaptionEngine {
    private var pipe: WhisperKit?
    private var loadedDirectory: String?

    func transcribe(_ request: Data) async throws -> WhisperCaptionWire.Result {
        let job = try JSONDecoder().decode(WhisperCaptionWire.Job.self, from: request)
        guard WhisperCaptionWire.allowsInference(job) else { throw WhisperCaptionEngineError.refusedDownload }
        try Task.checkCancellation()
        try Self.preflight(job.modelDirectory)
        let pipe = try await load(directory: job.modelDirectory)
        let options = DecodingOptions(language: job.languageCode,
                                      usePrefillPrompt: true,
                                      detectLanguage: job.languageCode == nil,
                                      wordTimestamps: true,
                                      concurrentWorkerCount: 4,
                                      chunkingStrategy: .vad)
        let results = try await pipe.transcribe(
            audioPath: job.audioPath,
            audioInputOptions: AudioInputOptions(audioLoadingMode: .incremental(chunkDurationSeconds: 30, maxBufferedChunks: 1)),
            decodeOptions: options)
        var words: [WhisperCaptionWire.Word] = []
        for result in results {
            let timed = result.allWords
            if timed.isEmpty {
                for segment in result.segments {
                    let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty, segment.end > segment.start else { continue }
                    words.append(.init(text: text, start: Double(segment.start), end: Double(segment.end)))
                }
            } else {
                for word in timed {
                    let text = word.word.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty, word.end > word.start else { continue }
                    words.append(.init(text: text, start: Double(word.start), end: Double(word.end)))
                }
            }
        }
        return .init(words: words)
    }

    func unload() async {
        await pipe?.unloadModels()
        pipe = nil
        loadedDirectory = nil
    }

    private func load(directory: String) async throws -> WhisperKit {
        if let pipe, loadedDirectory == directory { return pipe }
        await unload()
        let config = WhisperKitConfig(modelFolder: directory,
                                      tokenizerFolder: URL(fileURLWithPath: directory, isDirectory: true),
                                      verbose: false,
                                      prewarm: false,
                                      load: true,
                                      download: false)
        let created = try await LocalOnlyWhisperKit(config)
        pipe = created
        loadedDirectory = directory
        return created
    }

    private static func preflight(_ directory: String) throws {
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        try WhisperCaptionLocalTokenizer.require(root)
        // Base and Large v3 Turbo both have these pieces. Turbo also ships
        // TextDecoderContextPrefill, which WhisperKit 1.2.0 does not load.
        for name in ["config.json", "AudioEncoder.mlmodelc", "TextDecoder.mlmodelc", "MelSpectrogram.mlmodelc"] {
            guard FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path) else {
                throw WhisperCaptionEngineError.incomplete(name)
            }
        }
    }
}

/// WhisperKit's `ModelUtilities.loadTokenizer` catches a failed local read and
/// downloads `openai/whisper-*` from the Hub, even when `download` is false.
/// This subclass loads the verified folder once and does not call that path.
private final class LocalOnlyWhisperKit: WhisperKit {
    override func loadTokenizerIfNeeded() async throws {
        guard tokenizer == nil else { return }
        guard let folder = modelFolder else { throw WhisperCaptionEngineError.incomplete("tokenizer") }
        let wrapper = try await WhisperCaptionLocalTokenizer.load(directory: folder) { folder in
            try await AutoTokenizerWrapper.from(modelFolder: folder)
        }
        tokenizer = LocalWhisperTokenizer(tokenizer: wrapper)
        if let logits = textDecoder.logitsSize {
            textDecoder.isModelMultilingual = logits != 51864
        }
    }
}

/// In-process stand-in for WhisperKit's internal tokenizer wrapper.
/// Word splitting matches that wrapper so timings stay on the same tokens.
private struct LocalWhisperTokenizer: WhisperTokenizer {
    let tokenizer: TokenizerWrapper
    let specialTokens: SpecialTokens
    let allLanguageTokens: Set<Int>

    init(tokenizer: TokenizerWrapper) {
        self.tokenizer = tokenizer
        let special = SpecialTokens(
            endToken: tokenizer.convertTokenToId("<|endoftext|>") ?? 50257,
            englishToken: tokenizer.convertTokenToId("<|en|>") ?? 50259,
            noSpeechToken: Self.firstMatchingId(for: ["<|nospeech|>", "<|nocaptions|>"], in: tokenizer) ?? 50362,
            noTimestampsToken: tokenizer.convertTokenToId("<|notimestamps|>") ?? 50363,
            specialTokenBegin: tokenizer.convertTokenToId("<|endoftext|>") ?? 50257,
            startOfPreviousToken: tokenizer.convertTokenToId("<|startofprev|>") ?? 50361,
            startOfTranscriptToken: tokenizer.convertTokenToId("<|startoftranscript|>") ?? 50258,
            timeTokenBegin: tokenizer.convertTokenToId("<|0.00|>") ?? 50364,
            transcribeToken: tokenizer.convertTokenToId("<|transcribe|>") ?? 50359,
            translateToken: tokenizer.convertTokenToId("<|translate|>") ?? 50358,
            whitespaceToken: tokenizer.convertTokenToId(" ") ?? 220)
        specialTokens = special
        allLanguageTokens = Set(Constants.languages.values.compactMap { tokenizer.convertTokenToId("<|\($0)|>") }
            .filter { $0 > special.specialTokenBegin })
    }

    func encode(text: String) -> [Int] { tokenizer.encode(text: text) }
    func decode(tokens: [Int]) -> String { tokenizer.decode(tokens: tokens) }
    func convertTokenToId(_ token: String) -> Int? { tokenizer.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { tokenizer.convertIdToToken(id) }

    func splitToWordTokens(tokenIds: [Int]) -> (words: [String], wordTokens: [[Int]]) {
        let decoded = tokenizer.decode(tokens: tokenIds.filter { $0 < specialTokens.specialTokenBegin })
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(decoded)
        let languageCode = recognizer.dominantLanguage.flatMap {
            Locale(identifier: $0.rawValue).language.languageCode?.identifier
        }
        if ["zh", "ja", "th", "lo", "my", "yue"].contains(languageCode) {
            return splitTokensOnUnicode(tokens: tokenIds)
        }
        return splitTokensOnSpaces(tokens: tokenIds)
    }

    private func splitTokensOnUnicode(tokens: [Int]) -> (words: [String], wordTokens: [[Int]]) {
        let decodedFull = tokenizer.decode(tokens: tokens)
        let replacement = "\u{fffd}"
        var words: [String] = []
        var wordTokens: [[Int]] = []
        var current: [Int] = []
        for token in tokens {
            current.append(token)
            let decoded = tokenizer.decode(tokens: current)
            var alreadyInFull = false
            if let range = decoded.range(of: replacement) {
                alreadyInFull = decodedFull[range] == replacement
            }
            if !decoded.contains(replacement) || alreadyInFull {
                words.append(decoded)
                wordTokens.append(current)
                current = []
            }
        }
        return (words, wordTokens)
    }

    private func splitTokensOnSpaces(tokens: [Int]) -> (words: [String], wordTokens: [[Int]]) {
        let (subwords, subwordTokens) = splitTokensOnUnicode(tokens: tokens)
        var words: [String] = []
        var wordTokens: [[Int]] = []
        for (subword, tokens) in zip(subwords, subwordTokens) {
            let special = tokens.first! >= specialTokens.specialTokenBegin
            let withSpace = subword.hasPrefix(" ")
            var punctuation = false
            if let scalar = UnicodeScalar(subword.trimmingCharacters(in: .whitespaces)) {
                punctuation = CharacterSet.punctuationCharacters.contains(scalar)
            }
            if special || withSpace || punctuation || words.isEmpty {
                words.append(subword)
                wordTokens.append(tokens)
            } else {
                words[words.count - 1] += subword
                wordTokens[words.count - 1].append(contentsOf: tokens)
            }
        }
        return (words, wordTokens)
    }

    private static func firstMatchingId(for names: [String], in tokenizer: TokenizerWrapper) -> Int? {
        names.lazy.compactMap { name in
            tokenizer.convertTokenToId(name).flatMap { tokenizer.convertIdToToken($0) == name ? $0 : nil }
        }.first
    }
}

final class WhisperCaptionService: NSObject, WhisperCaptionHelperXPC, @unchecked Sendable {
    private let engine = WhisperCaptionEngine()
    private let lock = NSLock()
    private var job: Task<Void, Never>?

    func transcribe(_ request: Data, reply: @escaping (Data?, String?) -> Void) {
        let task = Task {
            let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            watchdog.schedule(deadline: .now() + 8 * 60)
            watchdog.setEventHandler { _exit(0) }
            watchdog.resume()
            defer { watchdog.cancel() }
            do {
                let result = try await self.engine.transcribe(request)
                reply(try JSONEncoder().encode(result), nil)
            } catch is CancellationError {
                reply(nil, WhisperCaptionWire.cancelled)
            } catch {
                reply(nil, "Whisper transcription failed: \(error.localizedDescription)")
            }
        }
        lock.lock()
        job?.cancel()
        job = task
        lock.unlock()
    }

    func cancelAndUnload() {
        lock.lock()
        job?.cancel()
        job = nil
        lock.unlock()
        Task { await engine.unload() }
    }
}

final class WhisperCaptionServiceDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let service = WhisperCaptionService()
        connection.exportedInterface = NSXPCInterface(with: WhisperCaptionHelperXPC.self)
        connection.exportedObject = service
        connection.invalidationHandler = { [weak service] in service?.cancelAndUnload() }
        connection.resume()
        return true
    }
}

let delegate = WhisperCaptionServiceDelegate()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
RunLoop.main.run()
