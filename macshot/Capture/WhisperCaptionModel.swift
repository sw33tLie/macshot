import CryptoKit
import Foundation

/// Pinned multilingual Whisper models and the on-disk checks for
/// installing, importing, or refusing one of them.
///
/// Base stays the default. Large v3 Turbo is the other official snapshot.
/// Inference never downloads. The offline build has no download code;
/// it can only import a folder that matches that model's manifest.
nonisolated enum WhisperCaptionModel {
    /// Hugging Face snapshot of argmaxinc/whisperkit-coreml. Not a floating branch.
    /// Base and Large v3 Turbo are both files in this snapshot.
    static let modelRevision = "0f63a7800b00dd0226abd051b906c246e1907482"
    /// Hugging Face snapshot of openai/whisper-base, tokenizer files only.
    static let tokenizerRevision = "e37978b90ca9030d5170a5c07aadb050351a65bb"
    /// Hugging Face snapshot of openai/whisper-large-v3-turbo, tokenizer files only.
    static let largeV3TurboTokenizerRevision = "41f01f3fe87f28c78e2fbf8b568835947dd65ed9"
    static let largeV3TurboTokenizerRepo = "openai/whisper-large-v3-turbo"
    static let repo = "argmaxinc/whisperkit-coreml"
    static let variant = "openai_whisper-base"
    /// Shown in the captions inspector for the default model.
    static let displayName = "Base"
    /// WhisperKit treats 51864 as English-only. Base is 51865. Large v3 Turbo is 51866.
    static let multilingualVocabSize = 51865
    static let verifiedMarkerName = "macshot-whisper-verified.json"

    struct File: Equatable, Sendable {
        var relativePath: String
        var sha256: String
        var byteCount: Int64
        /// model files come from the Core ML repo; tokenizer files from openai/whisper-base.
        var source: Source
        var remotePath: String
        /// Defaults keep the Base snapshot. Large v3 Turbo tokenizer files override these.
        var modelRevision: String = WhisperCaptionModel.modelRevision
        var tokenizerRevision: String = WhisperCaptionModel.tokenizerRevision
        var tokenizerRepo: String = "openai/whisper-base"
        enum Source: String, Sendable { case model, tokenizer }
        var remoteURL: URL {
            switch source {
            case .model:
                return URL(string: "https://huggingface.co/\(WhisperCaptionModel.repo)/resolve/\(modelRevision)/\(remotePath)")!
            case .tokenizer:
                return URL(string: "https://huggingface.co/\(tokenizerRepo)/resolve/\(tokenizerRevision)/\(remotePath)")!
            }
        }
    }

    static let files: [File] = [
        .init(relativePath: "AudioEncoder.mlmodelc/analytics/coremldata.bin", sha256: "c4e096b2abd561f00b9b698401df3fbe1a0d0c8d2476ff19cb4e1995680e827e", byteCount: 243, source: .model, remotePath: "openai_whisper-base/AudioEncoder.mlmodelc/analytics/coremldata.bin"),
        .init(relativePath: "AudioEncoder.mlmodelc/coremldata.bin", sha256: "e316980638e2099e83cb1a93b903717dc12b3c2168d0ab69113764c3767696ba", byteCount: 347, source: .model, remotePath: "openai_whisper-base/AudioEncoder.mlmodelc/coremldata.bin"),
        .init(relativePath: "AudioEncoder.mlmodelc/metadata.json", sha256: "d6785fae31c3f86d60058c14c79902f716f106dd9e36af7d3fe78b9c34867fce", byteCount: 1863, source: .model, remotePath: "openai_whisper-base/AudioEncoder.mlmodelc/metadata.json"),
        .init(relativePath: "AudioEncoder.mlmodelc/model.mil", sha256: "dc74813e26fce790fe22a33dcef8be535b9dce566f38a8bdb677f5e07dcf9138", byteCount: 579125, source: .model, remotePath: "openai_whisper-base/AudioEncoder.mlmodelc/model.mil"),
        .init(relativePath: "AudioEncoder.mlmodelc/model.mlmodel", sha256: "1d42038f84b508da5ce9b953302387ffedc097c346d36a56b765109002b6080e", byteCount: 79853, source: .model, remotePath: "openai_whisper-base/AudioEncoder.mlmodelc/model.mlmodel"),
        .init(relativePath: "AudioEncoder.mlmodelc/weights/weight.bin", sha256: "061ff4d74e5de3937b31288465d6c6f2697f92d121c80b23f51dd26bbdfe642b", byteCount: 41189632, source: .model, remotePath: "openai_whisper-base/AudioEncoder.mlmodelc/weights/weight.bin"),
        .init(relativePath: "MelSpectrogram.mlmodelc/analytics/coremldata.bin", sha256: "7f77e6457285248f99cd7aa3fd4cc2efbb17733e63e7023ac53abe1f95785d07", byteCount: 243, source: .model, remotePath: "openai_whisper-base/MelSpectrogram.mlmodelc/analytics/coremldata.bin"),
        .init(relativePath: "MelSpectrogram.mlmodelc/coremldata.bin", sha256: "dabdc5aa69f6ef4d97dc9499f5c30514e00e96b53b750b33a5a6471363c71662", byteCount: 328, source: .model, remotePath: "openai_whisper-base/MelSpectrogram.mlmodelc/coremldata.bin"),
        .init(relativePath: "MelSpectrogram.mlmodelc/metadata.json", sha256: "f2b08d80d9cdd39fc0ccdbb5fac86a5f8dd9bcaa839706c3568be6fe8abd82d4", byteCount: 1848, source: .model, remotePath: "openai_whisper-base/MelSpectrogram.mlmodelc/metadata.json"),
        .init(relativePath: "MelSpectrogram.mlmodelc/model.mil", sha256: "b8063d8e57c113472ac7c2d248e44383568a018978a753c1884ac406b997a374", byteCount: 10176, source: .model, remotePath: "openai_whisper-base/MelSpectrogram.mlmodelc/model.mil"),
        .init(relativePath: "MelSpectrogram.mlmodelc/weights/weight.bin", sha256: "35d74417ef9c765e70f4ef85fe7405015a7086e9af05e3b63a5c2c7c748b2efc", byteCount: 354080, source: .model, remotePath: "openai_whisper-base/MelSpectrogram.mlmodelc/weights/weight.bin"),
        .init(relativePath: "TextDecoder.mlmodelc/analytics/coremldata.bin", sha256: "6ac1227740ecc2fd7a03df50ac6e2a7f7946acfa77069cf2c486ae0255356b95", byteCount: 243, source: .model, remotePath: "openai_whisper-base/TextDecoder.mlmodelc/analytics/coremldata.bin"),
        .init(relativePath: "TextDecoder.mlmodelc/coremldata.bin", sha256: "9f1f6fe409486e2797d3f0c65d9a6d5af596771760548cd86f41939c54cdbe7c", byteCount: 633, source: .model, remotePath: "openai_whisper-base/TextDecoder.mlmodelc/coremldata.bin"),
        .init(relativePath: "TextDecoder.mlmodelc/metadata.json", sha256: "0a64b3686b9a4b2eff0792e7df3cfe1b20467ec5d5ac52c0e01c3dbf6697b65d", byteCount: 4753, source: .model, remotePath: "openai_whisper-base/TextDecoder.mlmodelc/metadata.json"),
        .init(relativePath: "TextDecoder.mlmodelc/model.mil", sha256: "45b9e61a0f286cddcad96e2c890c7a68460adcaa3319c4907ee4f962dfeb2c8b", byteCount: 205217, source: .model, remotePath: "openai_whisper-base/TextDecoder.mlmodelc/model.mil"),
        .init(relativePath: "TextDecoder.mlmodelc/model.mlmodel", sha256: "ae260ff7b95d0c957c3c1f4df4dbeaa0ae6c76bacc55eb86caca8f6820d346f0", byteCount: 164481, source: .model, remotePath: "openai_whisper-base/TextDecoder.mlmodelc/model.mlmodel"),
        .init(relativePath: "TextDecoder.mlmodelc/weights/weight.bin", sha256: "72325d42a4a4ccc8a6fa974ede6cdf2e0770685a5c4f9da94f41495b94d8d174", byteCount: 104122162, source: .model, remotePath: "openai_whisper-base/TextDecoder.mlmodelc/weights/weight.bin"),
        .init(relativePath: "config.json", sha256: "67e25477d03bf3a1c34bfd137724beed94b5218d0457e8c1d25f70379a61d9d5", byteCount: 1464, source: .model, remotePath: "openai_whisper-base/config.json"),
        .init(relativePath: "generation_config.json", sha256: "662a99e3db3067708549d04d5f141910eb455f0935aed0c9b06d707f44bfbcaf", byteCount: 2762, source: .model, remotePath: "openai_whisper-base/generation_config.json"),
        .init(relativePath: "tokenizer.json", sha256: "27fc476bfe7f17299480be2273fc0608e4d5a99aba2ab5dec5374b4482d1a566", byteCount: 2480466, source: .tokenizer, remotePath: "tokenizer.json"),
        .init(relativePath: "tokenizer_config.json", sha256: "2a4c4281cf9f51ac6ccc406fdc711a087afe6530f671fa7b80953edc498275ce", byteCount: 282683, source: .tokenizer, remotePath: "tokenizer_config.json"),
        .init(relativePath: "vocab.json", sha256: "8f680bba319e01a653d2e8a5dbc17a9157179e0576e6ce74ce0c06356c6e24f9", byteCount: 835550, source: .tokenizer, remotePath: "vocab.json"),
        .init(relativePath: "merges.txt", sha256: "2df2990a395e35e8dfbc7511e08c12d56018d8d04691e0133e5d63b21e154dc6", byteCount: 493869, source: .tokenizer, remotePath: "merges.txt"),
        .init(relativePath: "special_tokens_map.json", sha256: "e67ae3a0aaa99abcd9f187138e12db1f65c16a14761c50ef10eef2c174a7a691", byteCount: 2194, source: .tokenizer, remotePath: "special_tokens_map.json"),
        .init(relativePath: "added_tokens.json", sha256: "9715fd2243b6f06a5858b5e32950d2853f73dd5bc201aafcf76f5082a2d8acd1", byteCount: 34604, source: .tokenizer, remotePath: "added_tokens.json"),
        .init(relativePath: "normalizer.json", sha256: "bf1c507dc8724ca9cf9903640dacfb69dae2f00edee4f21ceba106a7392f26dd", byteCount: 52666, source: .tokenizer, remotePath: "normalizer.json"),
    ]

    /// Official whisperkit-coreml Large v3 Turbo, plus its own tokenizer snapshot.
    static let largeV3TurboFiles: [File] = [
        .init(relativePath: "AudioEncoder.mlmodelc/analytics/coremldata.bin", sha256: "b58d36a7f4a729570b46b424ed8d847baefa07580e6cb9d47773ae738f8b845a", byteCount: 243, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/AudioEncoder.mlmodelc/analytics/coremldata.bin"),
        .init(relativePath: "AudioEncoder.mlmodelc/coremldata.bin", sha256: "ffa9eb76e8e9d9be75a4d527e5249e61d67fd43081c5aa110fd24efa6c8c5ea3", byteCount: 348, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/AudioEncoder.mlmodelc/coremldata.bin"),
        .init(relativePath: "AudioEncoder.mlmodelc/metadata.json", sha256: "3f8920fecd553c40dfc978e1b2664cefbac80d97937c2c160e079b37cfa95e13", byteCount: 1824, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/AudioEncoder.mlmodelc/metadata.json"),
        .init(relativePath: "AudioEncoder.mlmodelc/model.mil", sha256: "9aac7799f12bc5fc414cb0bd6b60536d4fb7723d8bb0d879e3c0ceb220b224aa", byteCount: 7175750, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/AudioEncoder.mlmodelc/model.mil"),
        .init(relativePath: "AudioEncoder.mlmodelc/model.mlmodel", sha256: "c5eb570c19871d7b0c59e0a84718cc9c8cde77a94273886de87e866961262e2c", byteCount: 441653, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/AudioEncoder.mlmodelc/model.mlmodel"),
        .init(relativePath: "AudioEncoder.mlmodelc/weights/weight.bin", sha256: "98daf651a919978e28fe185daf55ce2f70085a8e59fa07fe8a4d08c87d368ae4", byteCount: 1273974400, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/AudioEncoder.mlmodelc/weights/weight.bin"),
        .init(relativePath: "MelSpectrogram.mlmodelc/analytics/coremldata.bin", sha256: "c5be419f8622083ac7046306400643539f0e7577c843448c36defc090d41e7ce", byteCount: 243, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/MelSpectrogram.mlmodelc/analytics/coremldata.bin"),
        .init(relativePath: "MelSpectrogram.mlmodelc/coremldata.bin", sha256: "98efa1e351b759e078c4044668926d32bee886caf7596ae897e08e21da45565a", byteCount: 329, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/MelSpectrogram.mlmodelc/coremldata.bin"),
        .init(relativePath: "MelSpectrogram.mlmodelc/metadata.json", sha256: "2bc552e09a6f124d9e6c178dd1a6979e010206acb26308b2224887c9dcbeb35f", byteCount: 1850, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/MelSpectrogram.mlmodelc/metadata.json"),
        .init(relativePath: "MelSpectrogram.mlmodelc/model.mil", sha256: "c270b95b5f81d7f7d0b8a3e8f991d4e5812a37cad29349868a35b91f3a6a4463", byteCount: 10143, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/MelSpectrogram.mlmodelc/model.mil"),
        .init(relativePath: "MelSpectrogram.mlmodelc/weights/weight.bin", sha256: "009d9fb8f6b589accfa08cebf1c712ef07c3405229ce3cfb3a57ee033c9d8a49", byteCount: 373376, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/MelSpectrogram.mlmodelc/weights/weight.bin"),
        .init(relativePath: "TextDecoder.mlmodelc/analytics/coremldata.bin", sha256: "47703aed03fbfa5128e118cfe6519024006f953a53e921d66003f1412c27996c", byteCount: 243, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/TextDecoder.mlmodelc/analytics/coremldata.bin"),
        .init(relativePath: "TextDecoder.mlmodelc/coremldata.bin", sha256: "605dad4099a82cf2c7afe93e6d8e322f1c16d4160ab27bd017ec2517b81c1bdd", byteCount: 633, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/TextDecoder.mlmodelc/coremldata.bin"),
        .init(relativePath: "TextDecoder.mlmodelc/metadata.json", sha256: "de6afb1e8fa1d01568b8d96283ca17af19f6124f151d0fdbdbd5917edc7b4836", byteCount: 4756, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/TextDecoder.mlmodelc/metadata.json"),
        .init(relativePath: "TextDecoder.mlmodelc/model.mil", sha256: "1a1c2ec962fc7c9d2de9e2e4cf2d3827c8671f86a918b5698c00bf62c322ed3f", byteCount: 132680, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/TextDecoder.mlmodelc/model.mil"),
        .init(relativePath: "TextDecoder.mlmodelc/model.mlmodel", sha256: "03b79e4355e814c56239ea809e5d8f6432d70d74256bc9d70c27184fe9fcec48", byteCount: 113164, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/TextDecoder.mlmodelc/model.mlmodel"),
        .init(relativePath: "TextDecoder.mlmodelc/weights/weight.bin", sha256: "47b2703aa37448e09cf2f06e45984fabd5ded4c34ba3400cec38a5294af39dc1", byteCount: 343933748, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/TextDecoder.mlmodelc/weights/weight.bin"),
        .init(relativePath: "TextDecoderContextPrefill.mlmodelc/analytics/coremldata.bin", sha256: "97639d36c7b137ea51c3c39b175911788f4d4a601ab03cd67a4b14164c3145e1", byteCount: 243, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/TextDecoderContextPrefill.mlmodelc/analytics/coremldata.bin"),
        .init(relativePath: "TextDecoderContextPrefill.mlmodelc/coremldata.bin", sha256: "2c159f5c862ec187092ea58e755d8c0b298952e22f3d75da023d7693c1c7389e", byteCount: 380, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/TextDecoderContextPrefill.mlmodelc/coremldata.bin"),
        .init(relativePath: "TextDecoderContextPrefill.mlmodelc/metadata.json", sha256: "eb88dc350fa6748a8bc3fa5fb10958152c138752ebbbac1824d2f99b4c9fc068", byteCount: 2240, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/TextDecoderContextPrefill.mlmodelc/metadata.json"),
        .init(relativePath: "TextDecoderContextPrefill.mlmodelc/model.mil", sha256: "990ff5052fd817e28ba7c34d9d06d324c69c7c0630b6eaac9cfdf08329dbcb34", byteCount: 4092, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/TextDecoderContextPrefill.mlmodelc/model.mil"),
        .init(relativePath: "TextDecoderContextPrefill.mlmodelc/weights/weight.bin", sha256: "1310070082639173e9d81508c5f220692d489e85655aa6883cc1c7506da7fcfd", byteCount: 12288192, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/TextDecoderContextPrefill.mlmodelc/weights/weight.bin"),
        .init(relativePath: "config.json", sha256: "f01d83dd891791d6f12421c05d3ed8ebbe70866f10d6c9a7a7e80b558ce5a0f1", byteCount: 1149, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/config.json"),
        .init(relativePath: "generation_config.json", sha256: "7fbb053a023be11fbeccd8421811610308143daa93d9617c52aab4a0fa1491c6", byteCount: 2767, source: .model, remotePath: "openai_whisper-large-v3-v20240930_turbo/generation_config.json"),
        .init(relativePath: "tokenizer.json", sha256: "297b13372ac43916285644fb9687add3cc62ee2a1adb60da3dc25cc94c1871fd", byteCount: 2710337, source: .tokenizer, remotePath: "tokenizer.json", tokenizerRevision: largeV3TurboTokenizerRevision, tokenizerRepo: largeV3TurboTokenizerRepo),
        .init(relativePath: "tokenizer_config.json", sha256: "844b642c73a91359722f47b35705f7174686df33d252695d8572cf9ac03a6389", byteCount: 282843, source: .tokenizer, remotePath: "tokenizer_config.json", tokenizerRevision: largeV3TurboTokenizerRevision, tokenizerRepo: largeV3TurboTokenizerRepo),
        .init(relativePath: "vocab.json", sha256: "e2aa043ef015641d363d8288e7c241c85e36a5c761fb303598e0710233344387", byteCount: 1036558, source: .tokenizer, remotePath: "vocab.json", tokenizerRevision: largeV3TurboTokenizerRevision, tokenizerRepo: largeV3TurboTokenizerRepo),
        .init(relativePath: "merges.txt", sha256: "2df2990a395e35e8dfbc7511e08c12d56018d8d04691e0133e5d63b21e154dc6", byteCount: 493869, source: .tokenizer, remotePath: "merges.txt", tokenizerRevision: largeV3TurboTokenizerRevision, tokenizerRepo: largeV3TurboTokenizerRepo),
        .init(relativePath: "special_tokens_map.json", sha256: "baea4ea09372eb4fca86b4e4346139fd73cb807d5087e9de0948e971739c3e74", byteCount: 2186, source: .tokenizer, remotePath: "special_tokens_map.json", tokenizerRevision: largeV3TurboTokenizerRevision, tokenizerRepo: largeV3TurboTokenizerRepo),
        .init(relativePath: "added_tokens.json", sha256: "3c51f66c4c21f9e126970078f11ae77a78c74aee8df606ee9daba86e467108e0", byteCount: 34648, source: .tokenizer, remotePath: "added_tokens.json", tokenizerRevision: largeV3TurboTokenizerRevision, tokenizerRepo: largeV3TurboTokenizerRepo),
        .init(relativePath: "normalizer.json", sha256: "bf1c507dc8724ca9cf9903640dacfb69dae2f00edee4f21ceba106a7392f26dd", byteCount: 52666, source: .tokenizer, remotePath: "normalizer.json", tokenizerRevision: largeV3TurboTokenizerRevision, tokenizerRepo: largeV3TurboTokenizerRepo),
    ]

    /// One installable model. `id` is the preference value and the folder name.
    struct Variant: Equatable, Sendable {
        var id: String
        var displayName: String
        var folderName: String
        var modelRevision: String
        var tokenizerRevision: String
        var vocabSize: Int
        var files: [File]
        var totalBytes: Int64 { files.reduce(0) { $0 + $1.byteCount } }
    }

    static let base = Variant(
        id: variant,
        displayName: displayName,
        folderName: variant,
        modelRevision: modelRevision,
        tokenizerRevision: tokenizerRevision,
        vocabSize: multilingualVocabSize,
        files: files)

    static let largeV3Turbo = Variant(
        id: "openai_whisper-large-v3-v20240930_turbo",
        displayName: "Large v3 Turbo",
        folderName: "openai_whisper-large-v3-v20240930_turbo",
        modelRevision: modelRevision,
        tokenizerRevision: largeV3TurboTokenizerRevision,
        vocabSize: 51866,
        files: largeV3TurboFiles)

    /// Base first, so a missing preference stays on Base.
    static let catalog: [Variant] = [base, largeV3Turbo]

    /// Unknown ids, including a missing preference, are Base.
    static func matching(_ id: String?) -> Variant {
        guard let id, let found = catalog.first(where: { $0.id == id }) else { return base }
        return found
    }

    static var totalBytes: Int64 { files.reduce(0) { $0 + $1.byteCount } }
}

/// Why a model folder was refused. Messages start with "Whisper model" so a
/// log line finds this file.
nonisolated enum WhisperCaptionModelError: Error, Equatable, LocalizedError {
    case missing(String)
    case digestMismatch(String)
    case sizeMismatch(String)
    case notMultilingual
    case downloadFailed(String)
    case unreadable
    case inUse
    case cancelled

    var errorDescription: String? {
        switch self {
        case .missing(let name): return "Whisper model is missing \(name)"
        case .digestMismatch(let name): return "Whisper model file failed verification: \(name)"
        case .sizeMismatch(let name): return "Whisper model file has the wrong size: \(name)"
        case .notMultilingual: return "Whisper model is not the pinned multilingual model"
        case .downloadFailed(let reason): return "Whisper model download failed: \(reason)"
        case .unreadable: return "Whisper model folder could not be read"
        case .inUse: return "Whisper model is in use"
        case .cancelled: return "Whisper model install cancelled"
        }
    }
}

/// SHA-256 check of a model folder against a manifest. Reads files in chunks
/// so a weight file is never held in memory.
nonisolated enum WhisperCaptionModelVerifier {
    static func verify(directory: URL, files: [WhisperCaptionModel.File],
                       vocabSize: Int = WhisperCaptionModel.multilingualVocabSize,
                       shouldCancel: () -> Bool = { false },
                       onProgress: ((Double) -> Void)? = nil) throws {
        let total = max(Int64(1), files.reduce(0) { $0 + $1.byteCount })
        var done: Int64 = 0
        for file in files {
            if shouldCancel() { throw WhisperCaptionModelError.cancelled }
            let url = directory.appendingPathComponent(file.relativePath)
            let hashed: (digest: String, byteCount: Int64)
            do {
                hashed = try sha256(of: url) {
                    if shouldCancel() { throw WhisperCaptionModelError.cancelled }
                }
            } catch let error as WhisperCaptionModelError {
                throw error
            } catch {
                throw WhisperCaptionModelError.missing(file.relativePath)
            }
            guard hashed.byteCount == file.byteCount else { throw WhisperCaptionModelError.sizeMismatch(file.relativePath) }
            guard hashed.digest == file.sha256 else { throw WhisperCaptionModelError.digestMismatch(file.relativePath) }
            done += file.byteCount
            onProgress?(Double(done) / Double(total))
        }
        if files.contains(where: { $0.relativePath == "config.json" }) {
            try confirmMultilingual(directory, vocabSize: vocabSize)
        }
    }

    /// Streaming SHA-256. `byteCount` is the number of bytes read.
    static func sha256(of url: URL, chunk: () throws -> Void = {}) throws -> (digest: String, byteCount: Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var count: Int64 = 0
        while true {
            try chunk()
            let data = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
            count += Int64(data.count)
        }
        return (hasher.finalize().map { String(format: "%02x", $0) }.joined(), count)
    }

    private static func confirmMultilingual(_ directory: URL, vocabSize: Int) throws {
        let url = directory.appendingPathComponent("config.json")
        let data: Data
        do { data = try Data(contentsOf: url) } catch { throw WhisperCaptionModelError.missing("config.json") }
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let vocab = json?["vocab_size"] as? Int, vocab == vocabSize else {
            throw WhisperCaptionModelError.notMultilingual
        }
    }
}

extension Notification.Name {
    /// Posted on the main queue when install state or the visible phase changes.
    static let whisperCaptionModelDidChange = Notification.Name("whisperCaptionModelDidChange")
}

/// Installs, imports, and removes one local Whisper model folder.
///
/// Each variant has its own store, so install, removal, and cancellation do not
/// block the other model. The app's stores live in Application Support. Tests
/// pass their own root and a small stand-in manifest. Download exists only in
/// the online build.
nonisolated final class WhisperCaptionModelStore: @unchecked Sendable {
    struct Marker: Codable, Equatable, Sendable {
        var modelRevision: String
        var tokenizerRevision: String
        var fileCount: Int
        var totalBytes: Int64
    }

    enum Kind: String, Sendable { case download, importCopy, verify }
    enum Phase: Equatable, Sendable {
        case idle
        case working(Kind, Double)
        case failed(String)
    }

    static let installedFolderName = "openai_whisper-base"

    /// False in the offline build: that variant has no download method.
    static var allowsNetworkDownload: Bool {
        #if OFFLINE
        false
        #else
        true
        #endif
    }

    static func applicationSupportRoot() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent("Whisper", isDirectory: true)
    }

    /// One store per variant id. A `static let` so the mutable map stays behind the lock.
    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var stores: [String: WhisperCaptionModelStore] = [:]

        func store(for variant: WhisperCaptionModel.Variant) -> WhisperCaptionModelStore {
            lock.lock()
            defer { lock.unlock() }
            if let existing = stores[variant.id] { return existing }
            let created = WhisperCaptionModelStore(
                root: WhisperCaptionModelStore.applicationSupportRoot(),
                files: variant.files,
                folderName: variant.folderName,
                modelRevision: variant.modelRevision,
                tokenizerRevision: variant.tokenizerRevision,
                vocabSize: variant.vocabSize,
                displayName: variant.displayName)
            stores[variant.id] = created
            return created
        }
    }

    private static let registry = Registry()

    /// The preference's model. Base when the preference is missing or unknown.
    @MainActor static var selected: WhisperCaptionModelStore {
        registry.store(for: WhisperCaptionModel.matching(CaptionTranscriptionSettings.modelID()))
    }

    static func store(for variant: WhisperCaptionModel.Variant) -> WhisperCaptionModelStore {
        registry.store(for: variant)
    }

    let root: URL
    let files: [WhisperCaptionModel.File]
    let folderName: String
    let modelRevision: String
    let tokenizerRevision: String
    let vocabSize: Int
    let displayName: String
    private let lock = NSLock()
    private var phaseStorage: Phase = .idle
    private var useCount = 0
    private var busy = false
    private var cancelRequested = false
    /// Set from the model window. Called on the main queue.
    @MainActor var onProgress: (@MainActor @Sendable (Phase) -> Void)?

    init(root: URL, files: [WhisperCaptionModel.File],
         folderName: String = WhisperCaptionModelStore.installedFolderName,
         modelRevision: String = WhisperCaptionModel.modelRevision,
         tokenizerRevision: String = WhisperCaptionModel.tokenizerRevision,
         vocabSize: Int = WhisperCaptionModel.multilingualVocabSize,
         displayName: String = WhisperCaptionModel.displayName) {
        self.root = root
        self.files = files
        self.folderName = folderName
        self.modelRevision = modelRevision
        self.tokenizerRevision = tokenizerRevision
        self.vocabSize = vocabSize
        self.displayName = displayName
    }

    var phase: Phase {
        lock.lock(); defer { lock.unlock() }
        return phaseStorage
    }

    var isInUse: Bool {
        lock.lock(); defer { lock.unlock() }
        return useCount > 0
    }

    /// Held for the whole transcription so Remove cannot delete a model Core ML has open.
    func beginUse() {
        lock.lock(); useCount += 1; lock.unlock()
    }

    func endUse() {
        lock.lock(); useCount = max(0, useCount - 1); lock.unlock()
    }

    func cancel() {
        lock.lock(); cancelRequested = true; lock.unlock()
    }

    var installedDirectory: URL {
        root.appendingPathComponent(folderName, isDirectory: true)
    }

    /// Cheap check: marker plus every manifest path exists. Transcription hashes again.
    var isInstalled: Bool {
        guard let marker = readMarker(), marker == expectedMarker() else { return false }
        return files.allSatisfy {
            FileManager.default.fileExists(atPath: installedDirectory.appendingPathComponent($0.relativePath).path)
        }
    }

    func remove() throws {
        lock.lock()
        let blocked = useCount > 0 || busy
        lock.unlock()
        if blocked { throw WhisperCaptionModelError.inUse }
        if FileManager.default.fileExists(atPath: installedDirectory.path) {
            try FileManager.default.removeItem(at: installedDirectory)
        }
        publish(.idle)
    }

    func importFolder(_ source: URL) async throws {
        try beginWork()
        defer { finishWork() }
        publish(.working(.importCopy, 0))
        let staging = try makeStaging()
        do {
            try copyFolder(source, to: staging)
            publish(.working(.verify, 0))
            try WhisperCaptionModelVerifier.verify(directory: staging, files: files, vocabSize: vocabSize, shouldCancel: { [weak self] in
                self?.isCancelled() ?? true
            }) { [weak self] fraction in
                self?.publish(.working(.verify, fraction))
            }
            try writeMarker(in: staging)
            try publishStaging(staging)
            publish(.idle)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            publish(.failed(error.localizedDescription))
            throw error
        }
    }

    #if !OFFLINE
    /// Explicit download of the pinned Base model. Never called by transcription.
    func download() async throws {
        try beginWork()
        defer { finishWork() }
        let staging = try makeStaging()
        do {
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            var completed: Int64 = 0
            let total = max(Int64(1), files.reduce(0) { $0 + $1.byteCount })
            for file in files {
                try throwIfCancelled()
                let destination = staging.appendingPathComponent(file.relativePath)
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                let remote = file.remoteURL
                guard remote.scheme == "https" else { throw WhisperCaptionModelError.downloadFailed("refused a non-https URL") }
                let (temp, response) = try await session.download(from: remote)
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                guard (200...299).contains(status) else {
                    throw WhisperCaptionModelError.downloadFailed("HTTP \(status) for \(file.relativePath)")
                }
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.moveItem(at: temp, to: destination)
                completed += file.byteCount
                publish(.working(.download, Double(completed) / Double(total)))
            }
            publish(.working(.verify, 0))
            try WhisperCaptionModelVerifier.verify(directory: staging, files: files, vocabSize: vocabSize, shouldCancel: { [weak self] in
                self?.isCancelled() ?? true
            }) { [weak self] fraction in
                self?.publish(.working(.verify, fraction))
            }
            try writeMarker(in: staging)
            try publishStaging(staging)
            publish(.idle)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            publish(.failed(error.localizedDescription))
            throw error
        }
    }
    #endif

    private func beginWork() throws {
        lock.lock()
        defer { lock.unlock() }
        if useCount > 0 || busy { throw WhisperCaptionModelError.inUse }
        busy = true
        cancelRequested = false
    }

    private func finishWork() {
        lock.lock()
        busy = false
        cancelRequested = false
        lock.unlock()
    }

    private func isCancelled() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelRequested
    }

    private func throwIfCancelled() throws {
        if isCancelled() { throw WhisperCaptionModelError.cancelled }
    }

    private func expectedMarker() -> Marker {
        Marker(modelRevision: modelRevision,
               tokenizerRevision: tokenizerRevision,
               fileCount: files.count,
               totalBytes: files.reduce(0) { $0 + $1.byteCount })
    }

    private func readMarker() -> Marker? {
        let url = installedDirectory.appendingPathComponent(WhisperCaptionModel.verifiedMarkerName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Marker.self, from: data)
    }

    private func writeMarker(in directory: URL) throws {
        let data = try JSONEncoder().encode(expectedMarker())
        try data.write(to: directory.appendingPathComponent(WhisperCaptionModel.verifiedMarkerName), options: .atomic)
    }

    private func makeStaging() throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        return staging
    }

    private func copyFolder(_ source: URL, to staging: URL) throws {
        for file in files {
            try throwIfCancelled()
            let from = source.appendingPathComponent(file.relativePath)
            let to = staging.appendingPathComponent(file.relativePath)
            try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                try FileManager.default.copyItem(at: from, to: to)
            } catch {
                throw WhisperCaptionModelError.missing(file.relativePath)
            }
        }
    }

    /// Replaces the installed folder only after the staging folder verified.
    private func publishStaging(_ staging: URL) throws {
        let destination = installedDirectory
        let backup = root.appendingPathComponent(folderName + ".previous", isDirectory: true)
        if FileManager.default.fileExists(atPath: backup.path) {
            try FileManager.default.removeItem(at: backup)
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.moveItem(at: destination, to: backup)
        }
        do {
            try FileManager.default.moveItem(at: staging, to: destination)
            if FileManager.default.fileExists(atPath: backup.path) {
                try? FileManager.default.removeItem(at: backup)
            }
        } catch {
            if !FileManager.default.fileExists(atPath: destination.path),
               FileManager.default.fileExists(atPath: backup.path) {
                try? FileManager.default.moveItem(at: backup, to: destination)
            }
            throw WhisperCaptionModelError.unreadable
        }
    }

    private func publish(_ phase: Phase) {
        lock.lock()
        let previous = phaseStorage
        phaseStorage = phase
        lock.unlock()
        let notify = !Self.sameVisibleStatus(previous, phase)
        DispatchQueue.main.async {
            self.onProgress?(phase)
            if notify { NotificationCenter.default.post(name: .whisperCaptionModelDidChange, object: nil) }
        }
    }

    private static func sameVisibleStatus(_ previous: Phase, _ phase: Phase) -> Bool {
        switch (previous, phase) {
        case (.idle, .idle): return true
        case (.failed(let left), .failed(let right)): return left == right
        case (.working(let left, _), .working(let right, _)): return left == right
        default: return false
        }
    }
}
