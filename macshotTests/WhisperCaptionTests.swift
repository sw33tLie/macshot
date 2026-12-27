import XCTest

final class WhisperCaptionTests: XCTestCase {
    func testPinnedManifestIsTheMultilingualBaseModel() {
        XCTAssertEqual(WhisperCaptionModel.modelRevision, "0f63a7800b00dd0226abd051b906c246e1907482")
        XCTAssertEqual(WhisperCaptionModel.tokenizerRevision, "e37978b90ca9030d5170a5c07aadb050351a65bb")
        XCTAssertEqual(WhisperCaptionModel.multilingualVocabSize, 51865)
        XCTAssertEqual(WhisperCaptionModel.files.count, 26)
        XCTAssertEqual(WhisperCaptionModel.totalBytes, 150_901_485)
        XCTAssertEqual(Set(WhisperCaptionModel.files.map(\.relativePath)).count, 26)
        let config = WhisperCaptionModel.files.first { $0.relativePath == "config.json" }
        XCTAssertEqual(config?.sha256, "67e25477d03bf3a1c34bfd137724beed94b5218d0457e8c1d25f70379a61d9d5")
        XCTAssertEqual(config?.byteCount, 1464)
        for name in ["tokenizer.json", "AudioEncoder.mlmodelc/weights/weight.bin",
                     "TextDecoder.mlmodelc/weights/weight.bin", "MelSpectrogram.mlmodelc/weights/weight.bin"] {
            XCTAssertTrue(WhisperCaptionModel.files.contains { $0.relativePath == name }, name)
        }
        for file in WhisperCaptionModel.files {
            XCTAssertEqual(file.sha256.count, 64, file.relativePath)
            XCTAssertGreaterThan(file.byteCount, 0)
            XCTAssertEqual(file.remoteURL.scheme, "https", file.relativePath)
            XCTAssertFalse(file.remoteURL.absoluteString.contains(" "), file.relativePath)
        }
    }

    func testVerifierAcceptsMatchingBytesAndRejectsTampering() throws {
        let file = WhisperCaptionModel.File(relativePath: "note.txt", sha256: "", byteCount: 0, source: .model, remotePath: "note.txt")
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("whisper-verify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = Data("base model".utf8)
        try payload.write(to: root.appendingPathComponent("note.txt"))
        let hashed = try WhisperCaptionModelVerifier.sha256(of: root.appendingPathComponent("note.txt"))
        let manifest = [WhisperCaptionModel.File(relativePath: "note.txt", sha256: hashed.digest,
                                                 byteCount: hashed.byteCount, source: file.source, remotePath: "note.txt")]
        XCTAssertNoThrow(try WhisperCaptionModelVerifier.verify(directory: root, files: manifest))
        try Data("BASE MODEL".utf8).write(to: root.appendingPathComponent("note.txt"))
        XCTAssertThrowsError(try WhisperCaptionModelVerifier.verify(directory: root, files: manifest)) { error in
            switch error {
            case WhisperCaptionModelError.digestMismatch("note.txt"), WhisperCaptionModelError.sizeMismatch("note.txt"):
                break
            default:
                return XCTFail("unexpected \(error)")
            }
        }
    }

    func testVerifierRejectsAMissingFileAndAnEnglishVocab() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("whisper-missing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manifest = [WhisperCaptionModel.File(relativePath: "gone.txt", sha256: String(repeating: "a", count: 64),
                                                 byteCount: 1, source: .model, remotePath: "gone.txt")]
        XCTAssertThrowsError(try WhisperCaptionModelVerifier.verify(directory: root, files: manifest))

        let config = root.appendingPathComponent("config.json")
        try #"{"vocab_size":51864}"#.write(to: config, atomically: true, encoding: .utf8)
        let hashed = try WhisperCaptionModelVerifier.sha256(of: config)
        let configFile = WhisperCaptionModel.File(relativePath: "config.json", sha256: hashed.digest,
                                                  byteCount: hashed.byteCount, source: .model, remotePath: "config.json")
        XCTAssertThrowsError(try WhisperCaptionModelVerifier.verify(directory: root, files: [configFile])) { error in
            guard case WhisperCaptionModelError.notMultilingual = error else { return XCTFail("unexpected \(error)") }
        }
    }

    func testImportPublishesAVerifiedFolderAndRemoveDeletesIt() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("whisper-store-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("incoming", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let body = Data("hello whisper".utf8)
        try body.write(to: source.appendingPathComponent("piece.txt"))
        let hashed = try WhisperCaptionModelVerifier.sha256(of: source.appendingPathComponent("piece.txt"))
        let files = [WhisperCaptionModel.File(relativePath: "piece.txt", sha256: hashed.digest, byteCount: hashed.byteCount,
                                              source: .tokenizer, remotePath: "piece.txt")]
        let store = WhisperCaptionModelStore(root: root.appendingPathComponent("library"), files: files)
        XCTAssertFalse(store.isInstalled)
        try await store.importFolder(source)
        XCTAssertTrue(store.isInstalled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.installedDirectory.appendingPathComponent("piece.txt").path))
        try Data("HELLO whisper".utf8).write(to: source.appendingPathComponent("piece.txt"))
        do {
            try await store.importFolder(source)
            XCTFail("tampered import succeeded")
        } catch let error as WhisperCaptionModelError {
            switch error {
            case .digestMismatch, .sizeMismatch:
                break
            default:
                XCTFail("unexpected \(error)")
                return
            }
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertTrue(store.isInstalled, "a failed import must leave the previous model")
        try store.remove()
        XCTAssertFalse(store.isInstalled)
    }

    func testRemoveIsRefusedWhileTranscriptionIsUsingTheModel() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("whisper-use-\(UUID().uuidString)", isDirectory: true)
        let store = WhisperCaptionModelStore(root: root, files: [])
        store.beginUse()
        XCTAssertThrowsError(try store.remove()) { error in
            guard case WhisperCaptionModelError.inUse = error else { return XCTFail("unexpected \(error)") }
        }
        store.endUse()
    }

    func testWordTimingsMoveOntoTheOriginalRecordingClock() {
        let shifted = WhisperCaptionWords.onSourceClock([
            CaptionTimeline.Word(text: " Hi ", start: 1, end: 1.4),
            CaptionTimeline.Word(text: "   ", start: 2, end: 2.2),
            CaptionTimeline.Word(text: "there", start: 1.5, end: 1.5),
        ], chunkStart: 30)
        XCTAssertEqual(shifted, [CaptionTimeline.Word(text: "Hi", start: 31, end: 31.4)])
    }

    func testFailedLocalTokenizerLoadDoesNotUseTheNetwork() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("whisper-tokenizer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manifestTokenizerFiles = Set(WhisperCaptionModel.files.filter { $0.source == .tokenizer }.map(\.relativePath))
        XCTAssertEqual(Set(WhisperCaptionLocalTokenizer.files), manifestTokenizerFiles)
        var reads = 0
        do {
            _ = try await WhisperCaptionLocalTokenizer.load(directory: root) { _ -> Int in
                reads += 1
                return 0
            }
            XCTFail("missing tokenizer files were accepted")
        } catch let error as WhisperCaptionLocalTokenizer.LoadError {
            guard case .missing = error else {
                XCTFail("unexpected \(error)")
                return
            }
        }
        XCTAssertEqual(reads, 0)
        for name in WhisperCaptionLocalTokenizer.files {
            try Data("{}".utf8).write(to: root.appendingPathComponent(name))
        }
        do {
            _ = try await WhisperCaptionLocalTokenizer.load(directory: root) { _ -> Int in
                reads += 1
                throw CocoaError(.fileReadCorruptFile)
            }
            XCTFail("a failed local tokenizer load succeeded")
        } catch CocoaError.fileReadCorruptFile {
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertEqual(reads, 1, "a failed local read must not be retried")
    }

    func testIneligibleMachinesStayOnAppleSpeech() {
        let intel = CaptionTranscriptionAvailability(isAppleSilicon: false, isOperatingSystemSupported: true)
        let oldOS = CaptionTranscriptionAvailability(isAppleSilicon: true, isOperatingSystemSupported: false)
        withDefaults([
            CaptionTranscriptionSettings.engineKey: CaptionTranscriptionEngine.whisperKit.rawValue,
            CaptionTranscriptionSettings.languageKey: "en",
        ]) {
            XCTAssertEqual(CaptionTranscriptionSettings.engine(availability: intel), .appleSpeech)
            XCTAssertEqual(CaptionTranscriptionSettings.engine(availability: oldOS), .appleSpeech)
            XCTAssertEqual(CaptionTranscriptionSettings.engine(availability: .init(isAppleSilicon: true, isOperatingSystemSupported: true)), .whisperKit)
            XCTAssertEqual(CaptionTranscriptionSettings.languageCode(), "en")
            CaptionTranscriptionSettings.setLanguageCode("nope")
            XCTAssertNil(CaptionTranscriptionSettings.languageCode())
            CaptionTranscriptionSettings.setLanguageCode("JA")
            XCTAssertEqual(CaptionTranscriptionSettings.languageCode(), "ja")
        }
    }

    func testInspectorHidesWhisperUntilTheEngineIsChosen() {
        let hidden = CaptionInspectorControls.make(eligible: false, engine: .whisperKit, allowsDownload: true, modelInstalled: true)
        XCTAssertFalse(hidden.showsEngineMenu)
        XCTAssertFalse(hidden.showsWhisperOptions)
        let apple = CaptionInspectorControls.make(eligible: true, engine: .appleSpeech, allowsDownload: true, modelInstalled: false)
        XCTAssertTrue(apple.showsEngineMenu)
        XCTAssertFalse(apple.showsWhisperOptions)
        let whisper = CaptionInspectorControls.make(eligible: true, engine: .whisperKit, allowsDownload: true, modelInstalled: false)
        XCTAssertTrue(whisper.showsWhisperOptions)
        XCTAssertTrue(whisper.offersModelDownload)
        XCTAssertTrue(whisper.offersModelImport)
        XCTAssertFalse(whisper.offersModelRemoval)
        let installed = CaptionInspectorControls.make(eligible: true, engine: .whisperKit, allowsDownload: false, modelInstalled: true)
        XCTAssertFalse(installed.offersModelDownload)
        XCTAssertTrue(installed.offersModelImport)
        XCTAssertTrue(installed.offersModelRemoval)
    }

    func testPinnedManifestIsTheOfficialLargeV3TurboModel() {
        let model = WhisperCaptionModel.largeV3Turbo
        XCTAssertEqual(WhisperCaptionModel.catalog.map(\.id), [WhisperCaptionModel.base.id, model.id])
        XCTAssertEqual(WhisperCaptionModel.matching(nil).id, WhisperCaptionModel.base.id)
        XCTAssertEqual(WhisperCaptionModel.matching("nope").id, WhisperCaptionModel.base.id)
        XCTAssertEqual(model.id, "openai_whisper-large-v3-v20240930_turbo")
        XCTAssertEqual(model.displayName, "Large v3 Turbo")
        XCTAssertEqual(model.modelRevision, WhisperCaptionModel.modelRevision)
        XCTAssertEqual(model.tokenizerRevision, "41f01f3fe87f28c78e2fbf8b568835947dd65ed9")
        XCTAssertEqual(model.vocabSize, 51866)
        XCTAssertEqual(model.files.count, 31)
        XCTAssertEqual(model.totalBytes, 1_643_077_553)
        XCTAssertEqual(Set(model.files.map(\.relativePath)).count, 31)
        let config = model.files.first { $0.relativePath == "config.json" }
        XCTAssertEqual(config?.sha256, "f01d83dd891791d6f12421c05d3ed8ebbe70866f10d6c9a7a7e80b558ce5a0f1")
        XCTAssertEqual(config?.byteCount, 1149)
        XCTAssertTrue(model.files.contains { $0.relativePath == "TextDecoderContextPrefill.mlmodelc/weights/weight.bin" })
        let tokenizerNames = Set(model.files.filter { $0.source == .tokenizer }.map(\.relativePath))
        XCTAssertEqual(tokenizerNames, Set(WhisperCaptionLocalTokenizer.files))
        for file in model.files {
            XCTAssertEqual(file.sha256.count, 64, file.relativePath)
            XCTAssertGreaterThan(file.byteCount, 0)
            XCTAssertEqual(file.remoteURL.scheme, "https", file.relativePath)
            XCTAssertFalse(file.remoteURL.absoluteString.contains(" "), file.relativePath)
            if file.source == .tokenizer {
                XCTAssertTrue(file.remoteURL.absoluteString.contains("openai/whisper-large-v3-turbo/resolve/41f01f3fe87f28c78e2fbf8b568835947dd65ed9/"),
                              file.relativePath)
            } else {
                XCTAssertTrue(file.remoteURL.absoluteString.contains("openai_whisper-large-v3-v20240930_turbo/"), file.relativePath)
                XCTAssertTrue(file.remoteURL.absoluteString.contains(WhisperCaptionModel.modelRevision), file.relativePath)
            }
        }
    }

    func testModelChoiceDefaultsToBaseAndStaysWithTheJobThatCapturedIt() {
        withDefaults([CaptionTranscriptionSettings.modelKey: nil]) {
            XCTAssertEqual(CaptionTranscriptionSettings.modelID(), WhisperCaptionModel.base.id)
            CaptionTranscriptionSettings.setModelID("nope")
            XCTAssertEqual(CaptionTranscriptionSettings.modelID(), WhisperCaptionModel.base.id)
            CaptionTranscriptionSettings.setModelID(WhisperCaptionModel.largeV3Turbo.id)
            let jobModel = CaptionTranscriptionSettings.modelID()
            XCTAssertEqual(jobModel, WhisperCaptionModel.largeV3Turbo.id)
            CaptionTranscriptionSettings.setModelID(WhisperCaptionModel.base.id)
            XCTAssertEqual(WhisperCaptionModel.matching(jobModel).id, WhisperCaptionModel.largeV3Turbo.id,
                           "a running job keeps the model it started with")
            XCTAssertEqual(CaptionTranscriptionSettings.modelID(), WhisperCaptionModel.base.id)
        }
    }

    func testVerifierAcceptsTheLargeV3TurboVocab() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("whisper-turbo-vocab-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("config.json")
        try #"{"vocab_size":51866}"#.write(to: config, atomically: true, encoding: .utf8)
        let hashed = try WhisperCaptionModelVerifier.sha256(of: config)
        let file = WhisperCaptionModel.File(relativePath: "config.json", sha256: hashed.digest,
                                            byteCount: hashed.byteCount, source: .model, remotePath: "config.json")
        XCTAssertNoThrow(try WhisperCaptionModelVerifier.verify(directory: root, files: [file], vocabSize: 51866))
        XCTAssertThrowsError(try WhisperCaptionModelVerifier.verify(directory: root, files: [file])) { error in
            guard case WhisperCaptionModelError.notMultilingual = error else { return XCTFail("unexpected \(error)") }
        }
    }

    func testModelsInstallAndRemoveIndependently() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("whisper-pair-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let baseSource = root.appendingPathComponent("base-in", isDirectory: true)
        let turboSource = root.appendingPathComponent("turbo-in", isDirectory: true)
        try FileManager.default.createDirectory(at: baseSource, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: turboSource, withIntermediateDirectories: true)
        try Data("base".utf8).write(to: baseSource.appendingPathComponent("piece.txt"))
        try Data("turbo".utf8).write(to: turboSource.appendingPathComponent("piece.txt"))
        let baseHash = try WhisperCaptionModelVerifier.sha256(of: baseSource.appendingPathComponent("piece.txt"))
        let turboHash = try WhisperCaptionModelVerifier.sha256(of: turboSource.appendingPathComponent("piece.txt"))
        func file(_ hash: (digest: String, byteCount: Int64)) -> WhisperCaptionModel.File {
            WhisperCaptionModel.File(relativePath: "piece.txt", sha256: hash.digest, byteCount: hash.byteCount,
                                    source: .model, remotePath: "piece.txt")
        }
        let library = root.appendingPathComponent("library")
        let base = WhisperCaptionModelStore(root: library, files: [file(baseHash)],
                                            folderName: "openai_whisper-base", modelRevision: "base-rev",
                                            tokenizerRevision: "base-tok", displayName: "Base")
        let turbo = WhisperCaptionModelStore(root: library, files: [file(turboHash)],
                                             folderName: "openai_whisper-large-v3-v20240930_turbo",
                                             modelRevision: "turbo-rev", tokenizerRevision: "turbo-tok",
                                             vocabSize: 51866, displayName: "Large v3 Turbo")
        try await base.importFolder(baseSource)
        XCTAssertTrue(base.isInstalled)
        XCTAssertFalse(turbo.isInstalled)
        try await turbo.importFolder(turboSource)
        XCTAssertTrue(base.isInstalled)
        XCTAssertTrue(turbo.isInstalled)
        base.beginUse()
        XCTAssertThrowsError(try base.remove()) { error in
            guard case WhisperCaptionModelError.inUse = error else { return XCTFail("unexpected \(error)") }
        }
        try turbo.remove()
        XCTAssertTrue(base.isInstalled)
        XCTAssertFalse(turbo.isInstalled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: turbo.installedDirectory.path))
        base.endUse()
        try base.remove()
        XCTAssertFalse(base.isInstalled)
    }

    func testInferenceJobNeverAllowsADownload() {
        let job = WhisperCaptionWire.Job(audioPath: "/tmp/a.m4a", modelDirectory: "/tmp/model", languageCode: nil)
        XCTAssertFalse(job.allowModelDownload)
        XCTAssertTrue(WhisperCaptionWire.allowsInference(job))
        var download = job
        download.allowModelDownload = true
        XCTAssertFalse(WhisperCaptionWire.allowsInference(download))
        #if OFFLINE
        XCTAssertFalse(WhisperCaptionModelStore.allowsNetworkDownload)
        #else
        XCTAssertTrue(WhisperCaptionModelStore.allowsNetworkDownload)
        #endif
    }
}
