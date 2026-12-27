import AVFoundation
import Foundation

/// Transcribes original recording audio with the local Whisper helper.
///
/// Word times stay on the source clock. The edited timeline is not involved.
/// The helper is only launched on an eligible Mac, and only with a verified model.
enum WhisperCaptionTranscriber {
    /// One export at a time, about one Whisper window, so a long take stays bounded.
    static let chunkDuration: Double = 30

    enum Failure: LocalizedError {
        case unavailable
        case modelMissing(String)
        case modelRejected(String)
        case helperMissing
        case helperFailed(String)
        case noAudio
        case exportFailed

        var errorDescription: String? {
            switch self {
            case .unavailable:
                return L("Whisper is only available on Apple Silicon Macs running macOS 13 or later.")
            case .modelMissing(let name):
                return String(format: L("Download or import the %@ model before generating Whisper captions."), L(name))
            case .modelRejected:
                return L("The Whisper model failed verification. Import or download it again.")
            case .helperMissing:
                return L("Whisper couldn't be started.")
            case .helperFailed(let message):
                return message
            case .noAudio:
                return L("This recording has no audio to transcribe.")
            case .exportFailed:
                return L("The recording's audio could not be read.")
            }
        }
    }

    static func transcribe(asset: AVAsset, lease: TemporaryMediaLease, languageCode: String?,
                           store: WhisperCaptionModelStore = .selected,
                           availability: CaptionTranscriptionAvailability = .current) async throws -> [CaptionTimeline.Word] {
        defer { withExtendedLifetime(lease) {} }
        guard availability.isEligible else { throw Failure.unavailable }
        guard store.isInstalled else { throw Failure.modelMissing(store.displayName) }
        let directory = store.installedDirectory
        let manifest = store.files
        let vocabSize = store.vocabSize
        do {
            try await Task.detached {
                try WhisperCaptionModelVerifier.verify(directory: directory, files: manifest, vocabSize: vocabSize)
            }.value
        } catch {
            throw Failure.modelRejected(error.localizedDescription)
        }
        guard !(try await asset.load(.tracks)).filter({ $0.mediaType == .audio }).isEmpty else {
            throw Failure.noAudio
        }
        guard let serviceName = WhisperCaptionClient.embeddedServiceName() else { throw Failure.helperMissing }
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw Failure.exportFailed }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("macshot-whisper-\(UUID().uuidString)",
                                                                                   isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let client = WhisperCaptionClient(serviceName: serviceName)
        store.beginUse()
        defer {
            store.endUse()
            client.close()
        }
        var words: [CaptionTimeline.Word] = []
        var start = 0.0
        var index = 0
        let language = WhisperCaptionLanguage.normalize(languageCode)
        while start < duration - 0.05 {
            try Task.checkCancellation()
            let length = min(chunkDuration, duration - start)
            let url = folder.appendingPathComponent("chunk-\(index).m4a")
            try await exportAudio(asset: asset, range: CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                                                   duration: CMTime(seconds: length, preferredTimescale: 600)),
                                  to: url)
            let job = WhisperCaptionWire.Job(audioPath: url.path, modelDirectory: directory.path, languageCode: language)
            let result: WhisperCaptionWire.Result
            do {
                result = try await client.transcribe(job)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as WhisperCaptionTransportError {
                switch error {
                case .helperMissing: throw Failure.helperMissing
                case .message(let message): throw Failure.helperFailed(message)
                }
            }
            words += WhisperCaptionWords.onSourceClock(result.words.map {
                CaptionTimeline.Word(text: $0.text, start: $0.start, end: $0.end)
            }, chunkStart: start)
            try? FileManager.default.removeItem(at: url)
            start += length
            index += 1
        }
        return words
    }

    private static func exportAudio(asset: AVAsset, range: CMTimeRange, to url: URL) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw Failure.exportFailed
        }
        session.outputURL = url
        session.outputFileType = .m4a
        session.timeRange = range
        await session.export()
        guard session.status == .completed else { throw session.error ?? Failure.exportFailed }
    }
}

/// A helper failure that can cross threads. The transcriber turns it into text for the editor.
enum WhisperCaptionTransportError: Error {
    case helperMissing
    case message(String)
}

/// One connection to macshotWhisper.xpc for a single transcription.
nonisolated final class WhisperCaptionClient: @unchecked Sendable {
    /// Bundle id of the embedded helper, when this process is the real app.
    static func embeddedServiceName(in bundle: Bundle = .main) -> String? {
        let url = bundle.bundleURL.appendingPathComponent("Contents/XPCServices/macshotWhisper.xpc")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return Bundle(url: url)?.bundleIdentifier
    }

    private let connection: NSXPCConnection
    private let lock = NSLock()
    private var closed = false
    private var pending: ResumeBox?

    init(serviceName: String) {
        let connection = NSXPCConnection(serviceName: serviceName)
        connection.remoteObjectInterface = NSXPCInterface(with: WhisperCaptionHelperXPC.self)
        self.connection = connection
        connection.interruptionHandler = { [weak self] in
            self?.failPending(WhisperCaptionTransportError.helperMissing)
        }
        connection.invalidationHandler = { [weak self] in
            self?.failPending(CancellationError())
        }
        connection.resume()
    }

    func close() {
        lock.lock()
        closed = true
        lock.unlock()
        connection.invalidate()
    }

    func transcribe(_ job: WhisperCaptionWire.Job) async throws -> WhisperCaptionWire.Result {
        guard WhisperCaptionWire.allowsInference(job) else { throw WhisperCaptionTransportError.helperMissing }
        let data = try JSONEncoder().encode(job)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<WhisperCaptionWire.Result, Error>) in
                let box = ResumeBox(continuation)
                lock.lock()
                if closed {
                    lock.unlock()
                    box.resume(throwing: CancellationError())
                    return
                }
                pending = box
                lock.unlock()
                let proxy = connection.remoteObjectProxyWithErrorHandler { [weak self] _ in
                    self?.failPending(WhisperCaptionTransportError.helperMissing)
                } as? WhisperCaptionHelperXPC
                guard let proxy else {
                    failPending(WhisperCaptionTransportError.helperMissing)
                    return
                }
                proxy.transcribe(data) { [weak self] payload, message in
                    self?.finish(payload, message)
                }
            }
        } onCancel: { [weak self] in
            self?.close()
        }
    }

    private func finish(_ payload: Data?, _ message: String?) {
        lock.lock()
        let box = pending
        pending = nil
        lock.unlock()
        if message == WhisperCaptionWire.cancelled {
            box?.resume(throwing: CancellationError())
            return
        }
        if let message, payload == nil {
            box?.resume(throwing: WhisperCaptionTransportError.message(message))
            return
        }
        guard let payload, let result = try? JSONDecoder().decode(WhisperCaptionWire.Result.self, from: payload) else {
            box?.resume(throwing: WhisperCaptionTransportError.helperMissing)
            return
        }
        box?.resume(returning: result)
    }

    private func failPending(_ error: Error) {
        lock.lock()
        let box = pending
        pending = nil
        lock.unlock()
        box?.resume(throwing: error)
    }

    private final class ResumeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<WhisperCaptionWire.Result, Error>?
        init(_ continuation: CheckedContinuation<WhisperCaptionWire.Result, Error>) { self.continuation = continuation }
        func resume(returning value: WhisperCaptionWire.Result) {
            lock.lock(); let continuation = continuation; self.continuation = nil; lock.unlock()
            continuation?.resume(returning: value)
        }
        func resume(throwing error: Error) {
            lock.lock(); let continuation = continuation; self.continuation = nil; lock.unlock()
            continuation?.resume(throwing: error)
        }
    }
}
