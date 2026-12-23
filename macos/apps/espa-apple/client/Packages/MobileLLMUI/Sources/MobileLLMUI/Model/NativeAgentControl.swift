// SPDX-License-Identifier: MIT
#if os(macOS)
import Foundation

public struct NativeAgentControl: Decodable, Sendable {
    public struct Skill: Decodable, Identifiable, Sendable {
        public let id, text: String
        public let version: Int
        public let enabled, canRollback: Bool
    }

    public struct Rule: Decodable, Identifiable, Sendable {
        public let id, effect: String
        public let choices: [String]
    }

    public struct Review: Decodable, Identifiable, Sendable {
        public let id, workspaceId, revision, runId, conversationId, requestId, operation, preview, digest: String
        public let version: Int?
        public let expiresAt: Int64

        public var deadline: Date { Date(timeIntervalSince1970: Double(expiresAt) / 1000) }

        func decide(_ allow: Bool) -> AgentControlRequest {
            .init(workspaceId: workspaceId, action: "decide", revision: revision, id: id, runId: runId,
                  conversationId: conversationId, digest: digest, allow: allow)
        }
    }

    public struct Activity: Decodable, Identifiable, Sendable {
        public let id, at, operation, status: String
        public let runId: String?
    }

    public let version: Int
    public let workspaceId, revision, profile: String
    public let registered, connected: Bool
    public let tools: [String]
    public let skills: [Skill]
    public let rules: [Rule]
    public let pending: [Review]
    public let history: [Activity]
    public let execution: NativeExecutionCenter?

    public func matches(_ workspace: String) -> Bool {
        version == 1 && workspaceId == workspace && UUID(uuidString: revision) != nil &&
        (execution?.version ?? 1) == 1 && pending.allSatisfy { $0.revision == revision && $0.workspaceId == workspace && UUID(uuidString: $0.runId) != nil }
    }
}

public struct AgentControlRequest: Encodable, Sendable {
    public let workspaceId, action: String
    public var revision: String?
    public var id, text, effect: String?
    public var runId, conversationId, digest: String?
    public var allow: Bool?
}

public struct AgentStep: Decodable, Sendable {
    public let workspaceId: String
    public let runId, requestId, conversationId: UUID
    public let name, status: String

    public func matches(workspace: String, run: UUID?, request: UUID, conversation: UUID) -> Bool {
        workspace == workspaceId && run == runId && request == requestId && conversation == conversationId &&
        ["awaiting_approval", "running", "done", "failed", "denied", "revoked"].contains(status) &&
        name.range(of: #"^(?:skill|mcp)\.[a-z][a-z0-9_-]{0,39}\z"#, options: .regularExpression) != nil
    }
}
#endif
