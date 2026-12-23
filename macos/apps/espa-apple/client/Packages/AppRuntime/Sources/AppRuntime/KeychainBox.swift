// SPDX-License-Identifier: MIT

import Foundation
import Security

/// A minimal generic-password Keychain store (A2.9): save / read / delete a small secret by account key.
///
/// Items are pinned to THIS device (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`) — never synced to
/// iCloud, and readable while the device is unlocked. `service` scopes the items so
/// several boxes (or the test suite) don't collide on the same account name. No UI and no app dependency;
/// the Settings migration that moves secrets off `UserDefaults` wires this in a later wave.
public struct KeychainBox: Sendable {

    /// The `kSecAttrService` all this box's items share (e.g. a reverse-DNS app id).
    public let service: String
    private let allowsUserInteraction: Bool

    public init(service: String, allowsUserInteraction: Bool = true) {
        self.service = service
        self.allowsUserInteraction = allowsUserInteraction
    }

    #if os(macOS)
    private static let interactionLock = NSLock()
    #endif

    /// A non-success Keychain status. `errSecItemNotFound` is modeled as `nil`/no-op, not an error.
    public enum KeychainError: Error, Equatable, LocalizedError {
        case unexpectedStatus(OSStatus)
        public var errorDescription: String? {
            switch self {
            case .unexpectedStatus(let status):
                let explanation = SecCopyErrorMessageString(status, nil) as String? ?? "Unknown Security framework error"
                return "Keychain operation failed (\(status)): \(explanation)"
            }
        }
    }

    private func baseQuery(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private func access<Value>(_ operation: () throws -> Value) throws -> Value {
        #if os(macOS)
        return try Self.interactionLock.withLock {
            guard !allowsUserInteraction else { return try operation() }
            // macOS file-based keychains can ignore the per-query authentication UI option.
            // This API affects the calling process only. Serialize touches and restore its state.
            var previous = DarwinBoolean(true)
            var status = SecKeychainGetUserInteractionAllowed(&previous)
            guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
            status = SecKeychainSetUserInteractionAllowed(false)
            guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
            defer { SecKeychainSetUserInteractionAllowed(previous.boolValue) }
            return try operation()
        }
        #else
        return try operation()
        #endif
    }

    /// Store `secret` for `account`, replacing any existing value.
    public func save(_ secret: Data, account: String) throws {
        try access {
            let query = baseQuery(account: account)
            let update = [kSecValueData as String: secret]
            let updated = SecItemUpdate(query as CFDictionary, update as CFDictionary)
            if updated == errSecSuccess { return }
            guard updated == errSecItemNotFound else { throw KeychainError.unexpectedStatus(updated) }
            var attributes = query.merging(update) { _, fresh in fresh }
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            var status = SecItemAdd(attributes as CFDictionary, nil)
            if status == errSecDuplicateItem {
                status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
            }
            guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
        }
    }

    /// Convenience: store a UTF-8 string.
    public func save(_ string: String, account: String) throws {
        try save(Data(string.utf8), account: account)
    }

    /// The stored secret for `account`, or `nil` when there is none.
    public func read(account: String) throws -> Data? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return try access {
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            switch status {
            case errSecSuccess:      return item as? Data
            case errSecItemNotFound: return nil
            default:                 throw KeychainError.unexpectedStatus(status)
            }
        }
    }

    /// Check an item's existence without decrypting its secret.
    public func contains(account: String) throws -> Bool {
        var query = baseQuery(account: account)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return try access {
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            switch status {
            case errSecSuccess:      return true
            case errSecItemNotFound: return false
            default:                 throw KeychainError.unexpectedStatus(status)
            }
        }
    }

    /// The stored secret decoded as a UTF-8 string, or `nil` when absent / not valid UTF-8.
    public func readString(account: String) throws -> String? {
        try read(account: account).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Delete the stored secret for `account` (a no-op when there is none).
    public func delete(account: String) throws {
        try access {
            let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw KeychainError.unexpectedStatus(status)
            }
        }
    }

    /// Delete every generic-password item owned by this service. The full-app erase path uses the service
    /// boundary rather than only the currently configured account ids, so a token orphaned by an edited
    /// MCP URL cannot survive a user-requested wipe.
    public func deleteAll() throws {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        #if os(macOS)
        // The file-based Mac keychain defaults to one match. The iOS data-protection
        // keychain already deletes all matches and rejects this search-only attribute.
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        #endif
        try access {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw KeychainError.unexpectedStatus(status)
            }
        }
    }
}
