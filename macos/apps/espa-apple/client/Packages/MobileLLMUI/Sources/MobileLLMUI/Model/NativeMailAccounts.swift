// SPDX-License-Identifier: MIT
import Foundation

public enum NativeMailCommand: Sendable, Equatable {
    case list, login(String), verify(String), cancel(String)
    case setDefault(String), logout(String), remove(String)
}

public struct NativeMailAccount: Identifiable, Decodable, Equatable, Sendable {
    public let id, email: String
    public let expiresAt: Int64

    public init(id: String, email: String, expiresAt: Int64) {
        self.id = id
        self.email = email
        self.expiresAt = expiresAt
    }

    public var isValid: Bool { Double(expiresAt) > Date.now.timeIntervalSince1970 * 1_000 }
}

public struct NativeMailLogin: Identifiable, Decodable, Equatable, Sendable {
    public let id, email: String
    public let expiresAt: Int64

    public init(id: String, email: String, expiresAt: Int64) {
        self.id = id
        self.email = email
        self.expiresAt = expiresAt
    }

    public var isValid: Bool { Double(expiresAt) > Date.now.timeIntervalSince1970 * 1_000 }
}

/// Webmail comes from the host. Only a local SMTP verification can set the second channel.
public struct NativeMailAccounts: Decodable, Equatable, Sendable {
    public let workspaceId: String
    public let revision: Int
    public let accounts: [NativeMailAccount]
    public let defaultId: String?
    public let login: NativeMailLogin?
    public private(set) var smtpVerificationID: String?

    private enum CodingKeys: String, CodingKey { case workspaceId, revision, accounts, defaultId, login }

    public init(workspaceId: String, revision: Int, accounts: [NativeMailAccount],
                defaultId: String? = nil, login: NativeMailLogin? = nil) {
        self.workspaceId = workspaceId
        self.revision = revision
        self.accounts = accounts
        self.defaultId = defaultId
        self.login = login
    }

    public init(workspaceId: String, revision: Int, account: NativeMailAccount, smtpVerificationID: String) {
        self.init(workspaceId: workspaceId, revision: revision, accounts: [account], defaultId: account.id)
        self.smtpVerificationID = smtpVerificationID
    }

    public static func validEmail(_ email: String) -> Bool {
        email.range(of: #"^[a-z0-9][a-z0-9._-]{0,63}@(?:126\.com|163\.com|yeah\.net)\z"#,
                    options: .regularExpression) != nil
    }

    public static func validRevision(_ number: Int) -> Bool {
        (1...9_007_199_254_740_991).contains(number)
    }

    public func matches(workspace: String) -> Bool {
        func valid(_ id: String, _ email: String, _ expiry: Int64) -> Bool {
            UUID(uuidString: id)?.uuidString.lowercased() == id &&
                (smtpVerificationID == nil ? Self.validEmail(email) : NativeServiceAccounts.smtpProvider(email) != nil) &&
                (0...9_007_199_254_740_991).contains(expiry)
        }
        let ids = Set(accounts.map(\.id))
        guard workspace == workspaceId, !workspace.isEmpty, Self.validRevision(revision),
              ids.count == accounts.count, Set(accounts.map(\.email)).count == accounts.count,
              accounts.allSatisfy({ valid($0.id, $0.email, $0.expiresAt) }),
              defaultId.map(ids.contains) ?? true else { return false }
        if let smtpVerificationID {
            return login == nil && accounts.count == 1 && defaultId == accounts.first?.id &&
                UUID(uuidString: smtpVerificationID)?.uuidString.lowercased() == smtpVerificationID &&
                accounts[0].isValid
        }
        guard let login else { return true }
        return !ids.contains(login.id) && valid(login.id, login.email, login.expiresAt)
    }
}

/// A replay can check an opaque reference without saving the sender address or login material.
public struct NativeMailBinding: Codable, Equatable, Sendable {
    public let id: String
    public let revision: Int
    public let workspaceId: String
    public let selected: Bool
    public let expiresAt: Int64
    public let smtpVerificationID: String?

    public var selectedID: String? { selected ? id : nil }
    public var isValid: Bool { Double(expiresAt) > Date.now.timeIntervalSince1970 * 1_000 }

    func current(in snapshot: NativeMailAccounts?) -> NativeMailAccount? {
        guard let snapshot, snapshot.workspaceId == workspaceId, snapshot.revision == revision,
              snapshot.smtpVerificationID == smtpVerificationID else { return nil }
        return snapshot.accounts.first { $0.id == id && $0.expiresAt == expiresAt && $0.isValid }
    }
}

/// Keep evidence across buffered progress frames. A later failure on another call cannot undo a write.
struct MailDraftRecovery {
    var retained = false
    private var submitted = false
    private var failed = false
    private var pending: Set<String> = []

    mutating func observe(_ record: ChatTransferRecord) {
        for step in record.steps where step.name == "mail_send" {
            guard let call = step.callID, !call.hasPrefix("engine/") else { continue }
            if step.isApprovalProgress == true {
                if ["submitting", "acknowledged", "running", "unconfirmed", "uncertain"].contains(step.status) {
                    pending.insert(call)
                }
            } else if step.status == "failed" {
                pending.remove(call)
                failed = true
            } else if step.status == "cancelled" {
                // Submitting a denial also marks the call pending. Only its matching
                // cancellation receipt can clear it after the host confirms the denial.
                if step.approvalReason == "denied" { pending.remove(call) }
            } else {
                submitted = true
            }
        }
    }

    @MainActor
    func mayRestore(_ access: MacRunWebAccess?) -> Bool {
        guard pending.isEmpty, !submitted else { return false }
        return retained || access?.interruptedMailReview == true || (failed && access?.mailAccountChanged == true)
    }
}
