import Foundation
import Security

nonisolated protocol TranslationCredentials: Sendable {
    func read() throws -> String
    func save(_ value: String) throws
}

nonisolated enum TranslationKeychain: TranslationCredentials, Equatable {
    case deepSeek
    case qwenMT(QwenMTRegion)

    var name: String {
        switch self {
        case .deepSeek: return "DeepSeek"
        case .qwenMT: return "Qwen-MT"
        }
    }

    var service: String {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.sw33tlie.macshot.macshot"
        let suffix: String
        switch self {
        case .deepSeek: suffix = "deepseek"
        case .qwenMT(let region): suffix = "qwenmt." + region.rawValue
        }
        #if DEBUG
        return bundleID + ".translation." + suffix + ".development"
        #else
        return bundleID + ".translation." + suffix
        #endif
    }

    private var query: [String: Any] {
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: "apiKey"]
    }

    func read() throws -> String {
        var attributes = query
        attributes[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { throw OnlineTranslationError.missingKey(name) }
        guard status == errSecSuccess, let data = result as? Data,
              let key = String(data: data, encoding: .utf8) else {
            throw OnlineTranslationError.keychain(name, status)
        }
        return key
    }

    func save(_ value: String) throws {
        let key = try validated(value)
        let change = [kSecValueData as String: Data(key.utf8)]
        var status = SecItemUpdate(query as CFDictionary, change as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = query
            attributes[kSecValueData as String] = Data(key.utf8)
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw OnlineTranslationError.keychain(name, status) }
    }

    func validated(_ value: String) throws -> String {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw OnlineTranslationError.missingKey(name)
        }
        return key
    }
}
