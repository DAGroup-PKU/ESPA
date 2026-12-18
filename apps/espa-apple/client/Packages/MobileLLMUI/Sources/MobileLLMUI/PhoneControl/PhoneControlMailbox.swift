// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#if os(iOS)
import Foundation
import Security

/// Messages are visible only to the two ESPA executables with this Keychain entitlement.
/// A command is removed before input is injected. Neither process retries a lost action.
enum PhoneControlMailbox {
    static let promptNotification = "app.dapa.personal.phone-control.prompt-ready"
    struct PromptResult: Codable { let id: UUID; let result: String }
    struct Prompt: Codable { let id: UUID; let text: String; let bundle: String; let expires: Date }
    struct Command: Codable {
        let id: UUID
        let deadline: Date
        let method: String
        let parameters: Data
    }
    struct Reply: Codable {
        let id: UUID
        let result: Data?
        let error: String?
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static let service = "app.dapa.personal.phone-control"
    private static func query(_ account: String) throws -> [String: Any] {
        // Only the shared group is used here. The app's existing default group retains its identity.
        let info = Bundle(for: BundleAnchor.self).object(forInfoDictionaryKey: "ESPAControlAccessGroup") as? String
        let main = Bundle.main.object(forInfoDictionaryKey: "ESPAControlAccessGroup") as? String
        guard let group = info ?? main, group.hasSuffix(".app.dapa.personal.phone-control") else {
            throw Failure(message: "此构建缺少 ESPA 手机控制签名配置。")
        }
        return [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                kSecAttrAccessGroup as String: group, kSecAttrAccount as String: account]
    }
    private final class BundleAnchor: NSObject {}

    static func write<T: Encodable>(_ item: T, to account: String) throws {
        let data = try JSONEncoder().encode(item)
        let key = try query(account)
        let update = [kSecValueData as String: data]
        let status = SecItemUpdate(key as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw failure(status) }
        var create = key
        create[kSecValueData as String] = data
        create[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let added = SecItemAdd(create as CFDictionary, nil)
        guard added == errSecSuccess else { throw failure(added) }
    }

    static func read<T: Decodable>(_ type: T.Type, from account: String) throws -> T? {
        var key = try query(account)
        key[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(key as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw failure(status) }
        return try JSONDecoder().decode(type, from: data)
    }

    static func remove(_ account: String) throws {
        let status = SecItemDelete(try query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure(status) }
    }

    private static func failure(_ status: OSStatus) -> Failure {
        Failure(message: "ESPA 控制进程无法访问本机共享钥匙串（\(status)）。")
    }
}
#endif
