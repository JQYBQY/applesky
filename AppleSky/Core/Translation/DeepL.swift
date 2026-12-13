import Foundation

/// DeepL with a key the reader supplies themselves.
///
/// Optional throughout: with no key the app uses Apple's on-device translation instead. There is
/// no shared or bundled key — one key in a shipped app is extracted within minutes, burns a single
/// account's quota for everyone, and gets that account terminated.
enum DeepL {
    enum Failure: Error, Equatable {
        case badKey
        case quotaExceeded
        case rateLimited
        case unsupportedLanguage
        case server(Int)
    }

    struct Result: Sendable {
        var text: String
        /// What DeepL detected the original to be ("ja"), lowercased.
        var detected: String?
    }

    /// Free keys end in `:fx` and live on a different host.
    private static func host(for key: String) -> URL {
        key.hasSuffix(":fx")
            ? URL(string: "https://api-free.deepl.com")!
            : URL(string: "https://api.deepl.com")!
    }

    static func translate(_ text: String, to target: String, key: String) async throws -> Result {
        guard let targetCode = targetCode(for: target) else { throw Failure.unsupportedLanguage }

        var request = URLRequest(url: host(for: key).appending(path: "/v2/translate"))
        request.httpMethod = "POST"
        request.setValue("DeepL-Auth-Key \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 20
        request.httpBody = try JSONEncoder().encode(Request(text: [text], target_lang: targetCode))

        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch code {
        case 200: break
        case 403: throw Failure.badKey
        case 429: throw Failure.rateLimited
        case 456: throw Failure.quotaExceeded
        default: throw Failure.server(code)
        }

        guard let first = try JSONDecoder().decode(Response.self, from: data).translations.first else {
            throw Failure.server(code)
        }
        return Result(text: first.text, detected: first.detected_source_language?.lowercased().prefix(2).description)
    }

    /// Checks a key and reports what it has left, for the "Check key" button in settings.
    /// Returns the share of the monthly character allowance already used, when DeepL reports one.
    static func verify(key: String) async throws -> Double? {
        var request = URLRequest(url: host(for: key).appending(path: "/v2/usage"))
        request.setValue("DeepL-Auth-Key \(key)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: break
        case 403: throw Failure.badKey
        case let code: throw Failure.server(code)
        }
        let usage = try JSONDecoder().decode(Usage.self, from: data)
        guard let limit = usage.character_limit, limit > 0, let used = usage.character_count else { return nil }
        return Double(used) / Double(limit)
    }

    // MARK: Target languages

    /// DeepL names a handful of targets by region, and rejects a bare code for those.
    private static let regional = ["en": "EN-US", "pt": "PT-BR", "zh": "ZH-HANS"]

    /// Every target DeepL accepts. A reader whose language isn't here falls back to nothing
    /// translated rather than a confusing error on every post.
    private static let supported: Set<String> = [
        "ar", "bg", "cs", "da", "de", "el", "en", "es", "et", "fi", "fr", "he", "hu", "id", "it",
        "ja", "ko", "lt", "lv", "nb", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "th", "tr",
        "uk", "vi", "zh",
    ]

    static func supportsTarget(_ code: String) -> Bool { supported.contains(code) }

    private static func targetCode(for code: String) -> String? {
        guard supported.contains(code) else { return nil }
        return regional[code] ?? code.uppercased()
    }

    // MARK: Wire types

    private struct Request: Encodable {
        var text: [String]
        var target_lang: String
    }

    private struct Response: Decodable {
        struct Item: Decodable {
            var text: String
            var detected_source_language: String?
        }
        var translations: [Item]
    }

    private struct Usage: Decodable {
        var character_count: Int?
        var character_limit: Int?
    }

    // MARK: Key storage

    private static let service = "art.purplesky.applesky.translation"
    private static let account = "deepl"

    /// The Keychain is the key's primary home; this file stands behind it for the re-sign
    /// case. A sideloaded update re-signed by a different team can't read the old team's
    /// Keychain items, but files in the app container travel with an update install — the
    /// same role `SessionBackup` plays for accounts. The key is a reader's own credential,
    /// tied to no account, so it must outlive sign-outs, account switches and re-signs.
    private static var backupURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appending(path: "deepl-key.json")
    }

    private struct KeyFile: Codable { var key: String? }

    static func loadKey() -> String? {
        if let fromKeychain = readKeychain() { return fromKeychain }
        // Keychain empty — a new signing can't see the old items. The backup file survives
        // update installs, so restore from it and re-home it in the now-readable Keychain.
        guard let url = backupURL, let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(KeyFile.self, from: data),
              let key = stored.key, !key.isEmpty else { return nil }
        writeKeychain(key)
        return key
    }

    static func saveKey(_ key: String?) {
        guard let key, !key.isEmpty else {
            SecItemDelete(keychainQuery as CFDictionary)
            if let url = backupURL { try? FileManager.default.removeItem(at: url) }
            return
        }
        writeKeychain(key)
        guard var url = backupURL else { return }
        if let data = try? JSONEncoder().encode(KeyFile(key: key)) {
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
        }
    }

    private static var keychainQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private static func readKeychain() -> String? {
        var query = keychainQuery
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let key = String(data: data, encoding: .utf8),
              !key.isEmpty else { return nil }
        return key
    }

    private static func writeKeychain(_ key: String) {
        let data = Data(key.utf8)
        let status = SecItemUpdate(keychainQuery as CFDictionary,
                                   [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = keychainQuery
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    /// Tests simulate a re-signed install (whose Keychain copy is unreadable) with this.
    static func loseKeychainCopyForTesting() {
        SecItemDelete(keychainQuery as CFDictionary)
    }
}
