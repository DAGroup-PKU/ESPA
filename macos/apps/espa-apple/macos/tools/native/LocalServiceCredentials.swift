// SPDX-License-Identifier: MIT
#if os(macOS)
import CryptoKit
import Foundation
import Security
#if !ESPA_SYNTHETIC_CREDENTIALS
import LocalAuthentication
private typealias CredentialAuthentication = LAContext
#endif

struct LocalCredentialScope: Hashable, Sendable, CustomStringConvertible {
    fileprivate let key: String
    var description: String { "<LocalCredentialScope>" }

    init?(workspaceID: String, provider: String, accountID: String) {
        guard (1...128).contains(workspaceID.utf8.count),
              workspaceID.wholeMatch(of: /[a-zA-Z0-9._:-]+/) != nil,
              (1...64).contains(provider.utf8.count),
              provider.wholeMatch(of: /[a-z][a-z0-9._-]*/) != nil,
              UUID(uuidString: accountID)?.uuidString.lowercased() == accountID else { return nil }

        // NUL cannot occur in these identifiers. The item name contains no account label or address.
        let name = "espa.local-credential.v1\0\(workspaceID)\0\(provider)\0\(accountID)"
        key = SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

protocol LocalCredentialQueries: Sendable {
    func find(_ query: [String: Any]) -> (OSStatus, Data?)
    func add(_ attributes: [String: Any]) -> OSStatus
    func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

actor LocalServiceCredentials {
    enum Failure: Error, Equatable {
        case invalidValue, unavailable, missingEntitlement, interactionRequired

        init(status: OSStatus) {
            switch status {
            case errSecMissingEntitlement: self = .missingEntitlement
            case errSecInteractionNotAllowed: self = .interactionRequired
            default: self = .unavailable
            }
        }
    }

    static let isDevelopmentBuild = Bundle.main.bundleIdentifier == "app.espa2.dev"
        || Bundle.main.object(forInfoDictionaryKey: "ESPADevelopmentHost") != nil

    static func storageEnabled(bundleIdentifier: String?, development: Bool) -> Bool {
        #if ESPA_MAIL_ACCEPTANCE
        return !development && bundleIdentifier == "app.dapa.espa.acceptance" &&
            AcceptanceMacHost.authorized && AcceptanceMacHost.accessGroup != nil
        #else
        return !development && bundleIdentifier == "app.espa2.dev" && signedGroup != nil
        #endif
    }

    #if !ESPA_MAIL_ACCEPTANCE
    static func releaseGroup(team: String, entitlements: [String: Any]) -> String? {
        let group = team + ".app.espa2.dev"
        guard team.wholeMatch(of: /[A-Z0-9]{10}/) != nil,
              entitlements["com.apple.developer.team-identifier"] as? String == team,
              entitlements["com.apple.application-identifier"] as? String == group,
              entitlements["keychain-access-groups"] as? [String] == [group] else { return nil }
        return group
    }

    #if ESPA_SYNTHETIC_CREDENTIALS
    private static let signedGroup: String? = "TEST123456.app.espa2.dev"
    #else
    private static let signedIdentity: (group: String?, sandboxed: Bool)? = {
        var code: SecCode?
        var file: SecStaticCode?
        var result: CFDictionary?
        let flags = SecCSFlags(rawValue: 0)
        guard SecCodeCopySelf(flags, &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, flags, &file) == errSecSuccess, let file,
              SecCodeCopySigningInformation(file, SecCSFlags(rawValue: kSecCSSigningInformation), &result) == errSecSuccess,
              let values = result as? [String: Any],
              values[kSecCodeInfoIdentifier as String] as? String == "app.espa2.dev",
              let bits = values[kSecCodeInfoFlags as String] as? UInt32,
              !SecCodeSignatureFlags(rawValue: bits).contains(.adhoc),
              let team = values[kSecCodeInfoTeamIdentifier as String] as? String,
              let entitlements = values[kSecCodeInfoEntitlementsDict as String] as? [String: Any] else { return nil }
        return (releaseGroup(team: team, entitlements: entitlements),
                entitlements["com.apple.security.app-sandbox"] as? Bool == true)
    }()
    private static let signedGroup = signedIdentity?.group

    static func checkReleaseStorage() -> Int32 {
        checkReleaseStorage(bundleIdentifier: Bundle.main.bundleIdentifier,
                            development: isDevelopmentBuild, device: DeviceKeychain())
    }
    #endif

    static func checkReleaseStorage(bundleIdentifier: String?, development: Bool,
                                    device: any LocalCredentialQueries) -> Int32 {
        guard storageEnabled(bundleIdentifier: bundleIdentifier, development: development) else { return 77 }
        guard let scope = LocalCredentialScope(workspaceID: "release", provider: "storage_probe",
                                                accountID: UUID().uuidString.lowercased()),
              var item = try? query(scope) else { return 78 }
        // Never update or clean up an item unless this invocation created it in the probe service.
        item[kSecAttrService as String] = "app.espa2.dev.storage-probe.v1"
        let first = Data(UUID().uuidString.utf8)
        let second = Data(UUID().uuidString.utf8)
        let add = device.add(item.merging(attributes(first)) { _, value in value })
        guard add == errSecSuccess else { return add == errSecMissingEntitlement ? 77 : 78 }
        var lookup = item
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        func verify(_ value: Data) -> OSStatus {
            let (status, actual) = device.find(lookup)
            return status == errSecSuccess && actual != value ? errSecDecode : status
        }
        var status = verify(first)
        if status == errSecSuccess { status = device.update(item, attributes(second)) }
        if status == errSecSuccess { status = verify(second) }
        let deletion = device.delete(item)
        let final = device.find(item).0
        if [status, deletion, final].contains(errSecMissingEntitlement) { return 77 }
        return status == errSecSuccess && deletion == errSecSuccess && final == errSecItemNotFound ? 0 : 78
    }
    #endif

    // The signed development client has no Keychain group. Never downgrade a failed Keychain operation.
    static var sessionOnly: Bool {
        #if ESPA_SYNTHETIC_CREDENTIALS || ESPA_MAIL_ACCEPTANCE
        false
        #else
        Bundle.main.bundleIdentifier == "app.espa2.dev" &&
            Bundle.main.object(forInfoDictionaryKey: "ESPASessionSMTP") as? Bool == true &&
            signedIdentity?.sandboxed == true
        #endif
    }

    private var temporary: [LocalCredentialScope: Data]?
    private let queries: (any LocalCredentialQueries)?
    private struct Revision {
        let id = UUID()
        var digest: SHA256.Digest?
    }
    private var revisions: [LocalCredentialScope: Revision] = [:]

    #if ESPA_SYNTHETIC_CREDENTIALS
    static let shared = LocalServiceCredentials(testQueries: nil)
    init(testQueries: (any LocalCredentialQueries)?) { queries = testQueries }
    init(temporary: Bool) {
        queries = nil
        self.temporary = temporary ? [:] : nil
    }

    func matchesSynthetic(_ expected: Data, for scope: LocalCredentialScope) throws -> Bool {
        try credential(for: scope) == expected
    }
    #else
    static let shared = LocalServiceCredentials()
    #if ESPA_MAIL_ACCEPTANCE
    nonisolated var storageReady: Bool { queries != nil }
    #endif
    private init() {
        let enabled = Self.storageEnabled(bundleIdentifier: Bundle.main.bundleIdentifier,
                                          development: Self.isDevelopmentBuild)
        #if ESPA_MAIL_ACCEPTANCE
        let device = DeviceKeychain()
        queries = enabled && Self.probeStorage(device) ? device : nil
        #else
        queries = enabled ? DeviceKeychain() : nil
        if Self.sessionOnly && !enabled { temporary = [:] }
        #endif
    }

    private struct DeviceKeychain: LocalCredentialQueries {
        func find(_ query: [String: Any]) -> (OSStatus, Data?) {
            guard query[kSecReturnData as String] as? Bool == true else {
                return (SecItemCopyMatching(query as CFDictionary, nil), nil)
            }
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            return (status, item as? Data)
        }

        func add(_ attributes: [String: Any]) -> OSStatus {
            SecItemAdd(attributes as CFDictionary, nil)
        }

        func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus {
            SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        }

        func delete(_ query: [String: Any]) -> OSStatus {
            SecItemDelete(query as CFDictionary)
        }
    }
    #endif

    #if ESPA_MAIL_ACCEPTANCE
    // An entitlement in a signed plist alone does not demonstrate usable, non-interactive storage.
    static func probeStorage(_ device: any LocalCredentialQueries) -> Bool {
        guard let scope = LocalCredentialScope(workspaceID: "acceptance", provider: "storage_probe",
                                                accountID: UUID().uuidString.lowercased()),
              let item = try? query(scope) else { return false }
        let value = Data(UUID().uuidString.utf8)
        var attributes = item
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        attributes[kSecValueData as String] = value
        guard device.add(attributes) == errSecSuccess else { return false }
        var lookup = item
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, actual) = device.find(lookup)
        let removed = device.delete(item)
        return status == errSecSuccess && actual == value && removed == errSecSuccess &&
            device.find(item).0 == errSecItemNotFound
    }
    #endif

    private static func query(_ scope: LocalCredentialScope) throws -> [String: Any] {
        // Enforce non-interactive access per operation without touching process-wide Keychain settings.
        let context = CredentialAuthentication()
        context.interactionNotAllowed = true
        guard context.interactionNotAllowed else { throw Failure.unavailable }
        var item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: scope.key,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false,
            kSecUseAuthenticationContext as String: context,
        ]
        #if ESPA_MAIL_ACCEPTANCE
        guard AcceptanceMacHost.authorized, let group = AcceptanceMacHost.accessGroup,
              group.hasSuffix(".app.dapa.espa.acceptance") else { throw Failure.unavailable }
        item[kSecAttrService as String] = "app.dapa.espa.acceptance.pa-credentials.v1"
        item[kSecAttrAccessGroup as String] = group
        #else
        guard let signedGroup else { throw Failure.missingEntitlement }
        item[kSecAttrAccessGroup as String] = signedGroup
        item[kSecAttrService as String] = "app.espa2.dev.pa-credentials.v1"
        #endif
        return item
    }

    func contains(_ scope: LocalCredentialScope) throws -> Bool {
        if let temporary { return temporary[scope] != nil }
        guard let queries else { throw Failure.unavailable }
        var lookup = try Self.query(scope)
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        switch queries.find(lookup).0 {
        case errSecSuccess: return true
        case errSecItemNotFound: return false
        case let status: throw Failure(status: status)
        }
    }

    private static func attributes(_ value: Data) -> [String: Any] {
        [
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: value,
        ]
    }

    func replace(_ value: Data, for scope: LocalCredentialScope) throws {
        guard (1...4096).contains(value.count) else { throw Failure.invalidValue }
        if temporary != nil {
            guard value.count == 16, value.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                (48...57).contains($0) }) else { throw Failure.invalidValue }
            temporary?[scope] = value
            revisions.removeValue(forKey: scope)
            return
        }
        guard let queries else { throw Failure.unavailable }
        let item = try Self.query(scope)
        let attributes = Self.attributes(value)
        // A failed replacement must leave the previous credential usable.
        switch queries.update(item, attributes) {
        case errSecSuccess: break
        case errSecItemNotFound:
            let status = queries.add(item.merging(attributes) { _, updated in updated })
            guard status == errSecSuccess else { throw Failure(status: status) }
        case let status: throw Failure(status: status)
        }
        revisions.removeValue(forKey: scope)
    }

    func remove(_ scope: LocalCredentialScope) throws {
        if temporary != nil {
            temporary?.removeValue(forKey: scope)
            revisions.removeValue(forKey: scope)
            return
        }
        guard let queries else { throw Failure.unavailable }
        switch queries.delete(try Self.query(scope)) {
        case errSecSuccess, errSecItemNotFound: revisions.removeValue(forKey: scope)
        case let status: throw Failure(status: status)
        }
    }

    func revision(for scope: LocalCredentialScope) throws -> UUID {
        if let revision = revisions[scope] { return revision.id }
        guard try contains(scope) else { throw Failure.unavailable }
        let revision = Revision()
        revisions[scope] = revision
        return revision.id
    }

    func current(_ revision: UUID, for scope: LocalCredentialScope, recheckItem: Bool) -> Bool {
        guard let entry = revisions[scope], entry.id == revision else { return false }
        if !recheckItem { return true }
        // Another instance can replace a Keychain item without advancing this process's generation.
        guard let digest = entry.digest, let code = try? credential(for: scope),
              SHA256.hash(data: code) == digest else {
            revisions.removeValue(forKey: scope)
            return false
        }
        return true
    }

    private func verifiedCredential(for scope: LocalCredentialScope, revision: UUID) throws -> Data {
        guard let entry = revisions[scope], entry.id == revision else { throw Failure.unavailable }
        let code = try credential(for: scope)
        let digest = SHA256.hash(data: code)
        if let bound = entry.digest, bound != digest {
            revisions.removeValue(forKey: scope)
            throw Failure.unavailable
        }
        revisions[scope]?.digest = digest
        return code
    }

    private func credential(for scope: LocalCredentialScope) throws -> Data {
        if let temporary {
            guard let value = temporary[scope] else { throw Failure.unavailable }
            return value
        }
        guard let queries else { throw Failure.unavailable }
        var lookup = try Self.query(scope)
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        lookup[kSecReturnData as String] = true
        let (status, value) = queries.find(lookup)
        guard status == errSecSuccess else { throw Failure(status: status) }
        guard let value, (1...4096).contains(value.count) else { throw Failure.unavailable }
        return value
    }
}

// Keep each credential consumer concrete. An arbitrary caller-provided callback could export the secret.
extension LocalServiceCredentials {
    func authenticate(_ session: NativeSMTPTool.Session, scope: LocalCredentialScope, revision: UUID) async throws {
        let method = try await session.negotiate()
        let code = try verifiedCredential(for: scope, revision: revision)
        try await session.authenticate(code: code, method: method)
    }
}
#endif
