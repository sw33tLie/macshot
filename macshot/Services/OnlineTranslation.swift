import Foundation

nonisolated enum TranslationSource: String {
    case auto
    case english = "en"
}

nonisolated enum DeepSeekModel: String, CaseIterable {
    case flash = "deepseek-flash"
    case pro = "deepseek-v4-pro"
}

nonisolated enum OnlineTranslationError: LocalizedError, Equatable {
    case http(String, Int)
    case invalidResponse(String)
    case network(String, URLError.Code)
    case missingKey(String)
    case keychain(String, Int32)
    case unsupportedTarget

    var errorDescription: String? { message { $0 } }

    func message(_ localize: (String) -> String) -> String {
        switch self {
        case .http(let service, 429):
            return String(format: localize("%@ rate limit reached (HTTP 429). Try again later."), service)
        case .http("Qwen-MT", 401):
            return localize("Qwen-MT rejected the key (HTTP 401). Check the API key and region in Settings > Capture.")
        case .http("Qwen-MT", 404):
            return localize("Qwen-MT model unavailable (HTTP 404). Check the model and region.")
        case .http("DeepSeek", 401):
            return localize("DeepSeek rejected the API key (HTTP 401). Check Settings > Capture.")
        case .http("DeepSeek", 402):
            return localize("Insufficient DeepSeek balance (HTTP 402).")
        case .http(let service, 403):
            return String(format: localize("%@ denied access (HTTP 403)."), service)
        case .http(let service, let code):
            return String(format: localize("%@ request failed (HTTP %d)."), service, code)
        case .network(let service, .timedOut):
            return String(format: localize("%@ request timed out. Check your connection."), service)
        case .network(_, .notConnectedToInternet):
            return localize("No internet connection. Check your network.")
        case .network(let service, let code):
            return String(format: localize("%@ network error (%d). Check your connection."), service, code.rawValue)
        case .invalidResponse(let service):
            return String(format: localize("%@ returned an invalid or incomplete translation."), service)
        case .missingKey(let name):
            return String(format: localize("Save a %@ API key in Settings > Capture > Translation."), name)
        case .keychain(let name, let status):
            return String(format: localize("Could not access the %@ API key in Keychain (%d)."), name, status)
        case .unsupportedTarget:
            return localize("Unsupported translation target. Choose a language in Settings > Capture.")
        }
    }
}

/// All providers handle user text. Never persist responses or forward a request to a redirect.
private nonisolated final class TranslationSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

nonisolated struct OnlineTranslation: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: TranslationSessionDelegate(), delegateQueue: nil)
    }()

    let source: TranslationSource
    let target: String
    var send: Transport = { try await session.data(for: $0) }

    func response(_ request: URLRequest, service: String) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await send(request)
        } catch {
            // Never surface raw network errors: they can contain a URL with OCR text.
            throw OnlineTranslationError.network(service, (error as? URLError)?.code ?? .unknown)
        }
        guard let http = response as? HTTPURLResponse else {
            throw OnlineTranslationError.invalidResponse(service)
        }
        guard (200...299).contains(http.statusCode) else {
            throw OnlineTranslationError.http(service, http.statusCode)
        }
        return data
    }

    typealias BatchHandler = @Sendable ([Int: String]) -> Void

    private struct Completion: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { let content: String }
            let message: Message
            let finish_reason: String
        }
        let choices: [Choice]
    }

    func chatCompletion(url: URL, body: [String: Any], key: String, service: String) async throws -> String {
        try Task.checkCancellation()
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data = try await response(request, service: service)
        let decoder = JSONDecoder()
        guard let choice = try? decoder.decode(Completion.self, from: data).choices.first,
              choice.finish_reason == "stop",
              !choice.message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OnlineTranslationError.invalidResponse(service)
        }
        return choice.message.content
    }

    func translateBatches<Batch: Sendable>(_ batches: [Batch], texts: [String], limit: Int,
                                          onBatch: BatchHandler?,
                                          translate: @escaping @Sendable (Batch) async throws -> [Int: String]) async throws -> [String] {
        var results = texts
        try await withThrowingTaskGroup(of: [Int: String].self) { group in
            var next = batches.makeIterator()
            func scheduleNext() throws {
                try Task.checkCancellation()
                guard let batch = next.next() else { return }
                group.addTask { try await translate(batch) }
            }
            for _ in 0..<min(limit, batches.count) { try scheduleNext() }
            while let translations = try await group.next() {
                for (index, value) in translations { results[index] = value }
                try scheduleNext()
                // Only publish validated, non-final batches. The normal return delivers
                // the last batch together with the complete, ordered result.
                if !group.isEmpty { onBatch?(translations) }
            }
        }
        return results
    }

    // Keep at most two active children per batch and stop scheduling on the first failure.
    func google(_ texts: [String]) async throws -> [String] {
        var results = texts
        var indices = texts.indices.filter { !texts[$0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.makeIterator()
        try await withThrowingTaskGroup(of: (Int, String).self) { group in
            func scheduleNext() {
                guard let i = indices.next() else { return }
                group.addTask {
                    let text = texts[i].trimmingCharacters(in: .whitespacesAndNewlines)
                    return try await (i, googleText(text))
                }
            }
            scheduleNext()
            scheduleNext()
            while let (index, translation) = try await group.next() {
                results[index] = translation
                scheduleNext()
            }
        }
        return results
    }

    // Google chooses one source language per request. Isolate different scripts
    // on mixed lines while keeping same-script phrases together for context.
    private static let scriptRuns = try! NSRegularExpression(pattern:
        #"(?i:https?://\S+)|([\p{Latin}\p{Inherited}]+)|([\p{Han}\p{Hiragana}\p{Katakana}ー]+)|(\p{Hangul}+)|(\p{Cyrillic}+)|(\p{Arabic}+)|(\p{Thai}+)|(\p{Devanagari}+)|(\p{Greek}+)|(\p{Hebrew}+)"#)
    private static let han = try! NSRegularExpression(pattern: #"\p{Han}"#)

    private func googleText(_ text: String) async throws -> String {
        var runs: [(script: Int, range: Range<String.Index>)] = []
        let matches = Self.scriptRuns.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in matches {
            guard let range = Range(match.range, in: text) else { continue }
            let script = (1..<match.numberOfRanges).first { match.range(at: $0).location != NSNotFound } ?? 0
            if let last = runs.last, last.script == script && script != 0 {
                runs[runs.count - 1].range = last.range.lowerBound..<range.upperBound
            } else {
                runs.append((script, range))
            }
        }
        let automatic = OnlineTranslation(source: .auto, target: target, send: send)
        // Keep the existing single request for ordinary text. Do not let a long
        // alternating sequence turn into an unbounded number of network calls.
        if runs.count > 12 {
            return try await GoogleRequestPool.shared.translate(text, using: automatic)
        }
        if runs.count <= 1 {
            let script = runs.first?.script ?? 1
            if script == 0 || (script == 2 && alreadyChinese(text)) { return text }
            return try await GoogleRequestPool.shared.translate(text, using: script == 1 ? self : automatic)
        }
        var result = ""
        var position = text.startIndex
        for run in runs {
            result += text[position..<run.range.lowerBound]
            position = run.range.upperBound
            let part = String(text[run.range])
            if run.script == 0 || (run.script == 2 && alreadyChinese(part)) {
                result += part
            } else {
                let client = run.script == 1 ? self : automatic
                result += try await GoogleRequestPool.shared.translate(part, using: client)
            }
        }
        return result + text[position...]
    }

    private func alreadyChinese(_ text: String) -> Bool {
        guard target == "zh-CN" || target == "zh-TW" else { return false }
        let other = Self.han.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        guard !other.contains(where: \.isLetter) else { return false }
        return text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: target == "zh-TW") == text
    }

    fileprivate func googleLine(_ text: String) async throws -> String {
        var components = URLComponents(string: "https://translate.googleapis.com/translate_a/single")!
        components.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: source.rawValue),
            URLQueryItem(name: "tl", value: target),
            URLQueryItem(name: "dt", value: "t"),
            URLQueryItem(name: "q", value: text),
        ]
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw OnlineTranslationError.invalidResponse("Google") }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let data = try await response(request, service: "Google")
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [Any],
              let segments = json.first as? [[Any]] else {
            throw OnlineTranslationError.invalidResponse("Google")
        }
        let translated = segments.compactMap { $0.first as? String }.joined()
        guard !translated.isEmpty else { throw OnlineTranslationError.invalidResponse("Google") }
        return translated
    }
}

/// The OCR window and the overlay can translate at the same time. Share the limit across both.
private actor GoogleRequestPool {
    static let shared = GoogleRequestPool()
    private var slots = 2
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func translate(_ text: String, using client: OnlineTranslation) async throws -> String {
        if slots == 0 {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            slots -= 1
        }
        defer {
            if waiting.isEmpty { slots += 1 }
            else { waiting.removeFirst().resume() }
        }
        try Task.checkCancellation()
        return try await client.googleLine(text)
    }
}
