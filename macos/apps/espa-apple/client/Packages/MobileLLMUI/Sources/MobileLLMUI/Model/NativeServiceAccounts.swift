// SPDX-License-Identifier: MIT
import Foundation

public enum NativeServiceCommand: Equatable, Sendable {
    case list, add(provider: String, identifier: String)
    case disable(String), enable(String), remove(String), setDefault(String), clearDefault(String)
}

// Use dynamic keys so a newer host cannot silently add credential fields to a v1 snapshot.
private struct MetadataKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

private enum MetadataError: Error { case invalid }

private struct ServiceDefinition: Sendable {
    let identifierPattern: String
    let operations: [String]

    static let registry = [
        "gmail": ServiceDefinition(identifierPattern: #"^[a-z0-9][a-z0-9._-]{0,63}@(?:gmail\.com|googlemail\.com)\z"#,
                                   operations: ["mail_send"]),
        "qq": ServiceDefinition(identifierPattern: #"^[a-z0-9][a-z0-9._-]{0,63}@(?:qq\.com|vip\.qq\.com|foxmail\.com)\z"#,
                                operations: ["mail_send"]),
        "netease": ServiceDefinition(identifierPattern: #"^[a-z0-9][a-z0-9._-]{0,63}@(?:163\.com|126\.com|yeah\.net)\z"#,
                                     operations: ["mail_send"])
    ]

    func accepts(_ identifier: String) -> Bool {
        identifier.range(of: identifierPattern, options: .regularExpression) != nil
    }
}

private extension Decoder {
    func metadata<Keys: CodingKey & CaseIterable>(_ keys: Keys.Type) throws -> KeyedDecodingContainer<Keys> {
        let actual = try container(keyedBy: MetadataKey.self).allKeys
        guard Set(actual.map(\.stringValue)) == Set(Keys.allCases.map(\.stringValue)) else {
            throw MetadataError.invalid
        }
        return try container(keyedBy: keys)
    }
}

public struct NativeServiceAccount: Identifiable, Decodable, Equatable, Sendable {
    public let id, provider, identifier: String
    public let enabled: Bool
    public let operations: [String]

    private enum Keys: String, CodingKey, CaseIterable { case id, provider, identifier, enabled, operations }

    public init(from decoder: Decoder) throws {
        let values = try decoder.metadata(Keys.self)
        id = try values.decode(String.self, forKey: .id)
        provider = try values.decode(String.self, forKey: .provider)
        identifier = try values.decode(String.self, forKey: .identifier)
        enabled = try values.decode(Bool.self, forKey: .enabled)
        operations = try values.decode([String].self, forKey: .operations)
        guard UUID(uuidString: id)?.uuidString.lowercased() == id,
              let service = ServiceDefinition.registry[provider], service.accepts(identifier),
              operations == service.operations else { throw MetadataError.invalid }
    }
}

/// Local preferences only. An enabled account or default does not authorize a tool.
public struct NativeServiceAccounts: Decodable, Equatable, Sendable {
    public let workspaceId: String
    public let revision: Int
    public let accounts: [NativeServiceAccount]
    public let defaults: [String: String]

    private enum Keys: String, CodingKey, CaseIterable { case workspaceId, revision, accounts, defaults }

    public static func smtpProvider(_ identifier: String) -> String? {
        ["netease", "qq", "gmail"].first { validIdentifier(identifier, provider: $0) }
    }

    public static func validIdentifier(_ identifier: String, provider: String) -> Bool {
        ServiceDefinition.registry[provider]?.accepts(identifier) == true
    }

    public static func validWorkspaceID(_ id: String) -> Bool {
        id.range(of: #"^[a-zA-Z0-9._:-]{1,128}\z"#, options: .regularExpression) != nil
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.metadata(Keys.self)
        workspaceId = try values.decode(String.self, forKey: .workspaceId)
        revision = try values.decode(Int.self, forKey: .revision)
        accounts = try values.decode([NativeServiceAccount].self, forKey: .accounts)
        defaults = try values.decode([String: String].self, forKey: .defaults)
        guard Self.validWorkspaceID(workspaceId), (1...9_007_199_254_740_991).contains(revision),
              accounts.count <= 32, Set(accounts.map(\.id)).count == accounts.count,
              Set(accounts.map { [$0.provider, $0.identifier] }).count == accounts.count else {
            throw MetadataError.invalid
        }
        for (operation, id) in defaults {
            guard accounts.contains(where: { $0.id == id && $0.enabled && $0.operations.contains(operation) }) else {
                throw MetadataError.invalid
            }
        }
    }
}
