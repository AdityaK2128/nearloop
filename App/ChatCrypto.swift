import CommonCrypto
import CryptoKit
import Foundation
import Security

/// Which key a chat's file (or an attachment's) is sealed with.
enum ChatSeal: UInt8 {
    /// This Mac's chat key, kept in the login keychain: the file can't be read anywhere else, nor by anything that
    /// can't use that keychain item, but opens here without a password.
    case device = 1
    /// The locked-chats key, which exists only while someone who knows the password has unlocked them.
    case vault = 2
}

/// Sealing chats on disk: AES-256-GCM, each file bound to its own ID and kind of seal, so a file can't be swapped
/// for another's or relabelled. A sealed file is "NLC1", one byte of `ChatSeal`, then the nonce, ciphertext and tag.
enum ChatCrypto {
    static let magic = Data("NLC1".utf8)

    struct Failure: LocalizedError { var errorDescription: String? }

    static func seal(_ plain: Data, id: UUID, as seal: ChatSeal, key: SymmetricKey) throws -> Data {
        let header = magic + Data([seal.rawValue])
        guard let combined = try AES.GCM.seal(plain, using: key, authenticating: header + Data(id.uuidString.utf8)).combined else {
            throw Failure(errorDescription: "The chat couldn’t be encrypted.")
        }
        return header + combined
    }

    static func open(_ sealed: Data, id: UUID, key: SymmetricKey) throws -> Data {
        guard let seal = seal(of: sealed) else { throw Failure(errorDescription: "This isn’t an encrypted Nearloop chat.") }
        let header = magic + Data([seal.rawValue])
        let box = try AES.GCM.SealedBox(combined: sealed.dropFirst(header.count))
        return try AES.GCM.open(box, using: key, authenticating: header + Data(id.uuidString.utf8))
    }

    /// The kind of seal on these bytes; nil when they aren't sealed (a chat saved before encryption).
    static func seal(of data: Data) -> ChatSeal? {
        guard data.count > magic.count + 1, data.prefix(magic.count) == magic else { return nil }
        return ChatSeal(rawValue: data[data.startIndex + magic.count])
    }

    /// The kind of seal on a file, from its first bytes.
    static func seal(at url: URL) -> ChatSeal? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: magic.count + 2)).flatMap(seal(of:))
    }

    // MARK: This Mac's key

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cachedDeviceKey: SymmetricKey?
    private static let service = "Nearloop Chats"
    private static let account = "chat-encryption-key"

    /// This Mac's chat key, from the login keychain; made the first time. Throws when the keychain can't be used
    /// (it is locked, or access was refused): a new key is made only when there is none, never in place of one
    /// that can't be read, which would leave every chat sealed with it unreadable.
    static func deviceKey() throws -> SymmetricKey {
        lock.lock(); defer { lock.unlock() }
        if let cachedDeviceKey { return cachedDeviceKey }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account, kSecReturnData as String: true]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data, data.count == 32 {
            let key = SymmetricKey(data: data)
            cachedDeviceKey = key
            return key
        }
        guard status == errSecItemNotFound else {
            throw Failure(errorDescription: "Nearloop couldn’t read its chat key from the keychain (\(status)). Chats stay as they are until it can.")
        }
        let key = SymmetricKey(size: .bits256)
        let add: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                  kSecAttrAccount as String: account,
                                  kSecAttrLabel as String: "Nearloop chat encryption key",
                                  kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
                                  kSecValueData as String: key.withUnsafeBytes { Data($0) }]
        let added = SecItemAdd(add as CFDictionary, nil)
        guard added == errSecSuccess else {
            throw Failure(errorDescription: "Nearloop couldn’t keep its chat key in the keychain (\(added)).")
        }
        cachedDeviceKey = key
        return key
    }

    // MARK: The locked-chats key

    /// What Chats/vault.json keeps: the locked-chats key, sealed with a key made from the password. Nothing else
    /// about the password is kept, so it can't be recovered or reset, only replaced by erasing the locked chats.
    struct Vault: Codable {
        var version = 1
        var salt: Data
        var rounds: UInt32
        /// The locked-chats key sealed (AES-GCM) with the password's key.
        var wrapped: Data
    }

    /// The key a password makes: PBKDF2 with HMAC-SHA512, over as many rounds as take about a second on the Mac
    /// that set it, and never fewer than 600,000.
    static func passwordKey(_ password: String, salt: Data, rounds: UInt32) throws -> SymmetricKey {
        let secret = Array(password.precomposedStringWithCanonicalMapping.utf8)
        var derived = [UInt8](repeating: 0, count: 32)
        let status = secret.withUnsafeBufferPointer { pass in
            salt.withUnsafeBytes { saltBytes in
                pass.baseAddress!.withMemoryRebound(to: Int8.self, capacity: pass.count) { passPointer in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), passPointer, pass.count,
                                         saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512), rounds, &derived, derived.count)
                }
            }
        }
        guard status == kCCSuccess else { throw Failure(errorDescription: "The password couldn’t be used (\(status)).") }
        defer { for index in derived.indices { derived[index] = 0 } }
        return SymmetricKey(data: derived)
    }

    static func calibratedRounds(passwordLength: Int) -> UInt32 {
        let measured = CCCalibratePBKDF(CCPBKDFAlgorithm(kCCPBKDF2), max(passwordLength, 8), 32,
                                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512), 32, 1000)
        return min(max(measured, 600_000), 20_000_000)
    }

    /// A new vault for this password, and the key it holds.
    static func makeVault(password: String) throws -> (Vault, SymmetricKey) {
        let key = SymmetricKey(size: .bits256)
        return (try wrap(key, password: password), key)
    }

    static func wrap(_ key: SymmetricKey, password: String) throws -> Vault {
        var salt = Data(count: 32)
        let status = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard status == errSecSuccess else { throw Failure(errorDescription: "No random bytes for the password’s salt.") }
        let rounds = calibratedRounds(passwordLength: password.utf8.count)
        let sealed = try AES.GCM.seal(key.withUnsafeBytes { Data($0) }, using: try passwordKey(password, salt: salt, rounds: rounds),
                                      authenticating: Data("nearloop-vault-1".utf8))
        guard let wrapped = sealed.combined else { throw Failure(errorDescription: "The locked-chats key couldn’t be sealed.") }
        return Vault(salt: salt, rounds: rounds, wrapped: wrapped)
    }

    /// The key a vault holds, when the password is right; nil when it isn't.
    static func unwrap(_ vault: Vault, password: String) throws -> SymmetricKey? {
        let key = try passwordKey(password, salt: vault.salt, rounds: vault.rounds)
        guard let box = try? AES.GCM.SealedBox(combined: vault.wrapped),
              let data = try? AES.GCM.open(box, using: key, authenticating: Data("nearloop-vault-1".utf8)) else { return nil }
        return SymmetricKey(data: data)
    }
}
