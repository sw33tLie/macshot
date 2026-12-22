import Foundation

nonisolated enum QwenMTRegion: String, CaseIterable {
    case beijing
    case singapore

    var endpoint: URL {
        switch self {
        case .beijing: return URL(string: "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions")!
        case .singapore: return URL(string: "https://dashscope-intl.aliyuncs.com/compatible-mode/v1/chat/completions")!
        }
    }
}

nonisolated enum QwenMTModel: String, CaseIterable {
    case flash = "qwen-mt-flash"
    case lite = "qwen-mt-lite"

    // Intersection of macshot's target list and each model's language table.
    // https://help.aliyun.com/zh/model-studio/machine-translation/
    func languageCode(for target: String) -> String? {
        switch target {
        case "zh-CN": return "zh"
        case "zh-TW": return "zh_tw"
        case "en", "es", "fr", "de", "it", "pt", "nl", "pl", "ru", "ja", "ko", "ar",
             "tr", "sv", "da", "fi", "cs", "hu", "id", "hi", "th", "vi": return target
        case "nb", "uk", "ro", "sk", "bg", "hr": return self == .flash ? target : nil
        default: return nil
        }
    }
}

/// Qwen-MT accepts one user message. Number its entries locally so reordering,
/// blank lines and duplicate labels cannot move a translation to a different box.
private nonisolated struct QwenMTBatch: Sendable {
    let lines: [String]

    static func split(_ lines: [String]) -> [QwenMTBatch] {
        var remaining = lines[...]
        var batches: [QwenMTBatch] = []
        while !remaining.isEmpty {
            // A small first batch gives an early preview. Balance the rest across
            // requests of up to ten lines, without splitting long OCR lines.
            let count = remaining.count
            let parts = (count + 9) / 10
            let limit = batches.isEmpty && count > 3
                ? min(3, max(2, count / 3))
                : (count + parts - 1) / parts
            var bytes = 0
            var batch: [String] = []
            for line in remaining.prefix(limit) {
                bytes += line.utf8.count
                if !batch.isEmpty && bytes > 1200 { break }
                batch.append(line)
            }
            batches.append(QwenMTBatch(lines: batch))
            remaining = remaining.dropFirst(batch.count)
        }
        return batches
    }

    func translated(using send: (String) async throws -> String) async throws -> [String] {
        if lines.count == 1 { return [try await send(lines[0])] }
        let entries = Dictionary(uniqueKeysWithValues: lines.indices.map { (String($0), lines[$0]) })
        let data = try JSONSerialization.data(withJSONObject: entries, options: .sortedKeys)
        let response = try await send(String(decoding: data, as: UTF8.self))
        if let values = try? JSONDecoder().decode([String: String].self, from: Data(response.utf8)),
           let ordered = orderedValues(values) {
            return ordered
        }

        // Structured output isn't guaranteed. Retry just this batch once with
        // explicit line prefixes. Never retry transport errors or guess by position.
        try Task.checkCancellation()
        let numbered = lines.indices.map { "[\($0)] \(lines[$0])" }.joined(separator: "\n")
        let retry = try await send(numbered)
        var values: [String: String] = [:]
        for row in retry.split(whereSeparator: \.isNewline) {
            let text = row.trimmingCharacters(in: .whitespaces)
            guard text.first == "[", let end = text.firstIndex(of: "]") else {
                throw OnlineTranslationError.invalidResponse("Qwen-MT")
            }
            let id = String(text[text.index(after: text.startIndex)..<end])
            guard values[id] == nil else { throw OnlineTranslationError.invalidResponse("Qwen-MT") }
            values[id] = String(text[text.index(after: end)...])
        }
        guard let ordered = orderedValues(values) else { throw OnlineTranslationError.invalidResponse("Qwen-MT") }
        return ordered
    }

    private func orderedValues(_ values: [String: String]) -> [String]? {
        guard values.count == lines.count else { return nil }
        let ordered = lines.indices.compactMap { values[String($0)]?.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard ordered.count == lines.count, !ordered.contains("") else { return nil }
        return ordered
    }
}

extension OnlineTranslation {
    func qwenMT(_ texts: [String], model: QwenMTModel, region: QwenMTRegion,
                credentials: any TranslationCredentials, onBatch: BatchHandler? = nil) async throws -> [String] {
        guard let targetCode = model.languageCode(for: target) else { throw OnlineTranslationError.unsupportedTarget }
        var indices: [String: [Int]] = [:]
        var lines: [String] = []
        for (index, raw) in texts.enumerated() {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if indices[line] == nil { lines.append(line) }
            indices[line, default: []].append(index)
        }
        guard !lines.isEmpty else { return texts }
        try Task.checkCancellation()
        let key = try TranslationKeychain.qwenMT(region).validated(credentials.read())
        let options = ["source_lang": source.rawValue, "target_lang": targetCode]
        let batches = QwenMTBatch.split(lines)
        return try await translateBatches(batches, texts: texts, limit: 3, onBatch: onBatch) { [indices] batch in
            let translations = try await batch.translated { input in
                let body: [String: Any] = [
                    "model": model.rawValue,
                    "messages": [["role": "user", "content": input]],
                    "translation_options": options
                ]
                let content = try await chatCompletion(url: region.endpoint, body: body, key: key, service: "Qwen-MT")
                return content.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            var results: [Int: String] = [:]
            for (line, text) in zip(batch.lines, translations) {
                for index in indices[line, default: []] { results[index] = text }
            }
            return results
        }
    }
}
