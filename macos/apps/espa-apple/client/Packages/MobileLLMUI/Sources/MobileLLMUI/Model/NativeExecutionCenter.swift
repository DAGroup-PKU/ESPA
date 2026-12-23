// SPDX-License-Identifier: MIT
#if os(macOS)
import Foundation

public struct NativeExecutionCenter: Decodable, Sendable {
    public struct Job: Decodable, Identifiable, Sendable {
        public let id, status, createdAt: String
        public let routine: Bool
        public let conversation: String?
    }

    public struct Receipt: Decodable, Identifiable, Sendable {
        public let id, startedAt: Int64
        public let run, operation, effect, status: String
        public let conversation: String?
        var needsReview: Bool { status == "uncertain" || (effect == "write" && status == "pending") }
    }

    public let version, takeovers: Int
    public let browser, smtp, webmail, project, workbench: Bool
    public let mailAccounts, robots, enabledRobots: Int?
    public let running, finished: [Job]
    public let receipts: [Receipt]
}
#endif
