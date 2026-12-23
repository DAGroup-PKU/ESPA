// SPDX-License-Identifier: MIT
import Foundation

public struct NativeAgentManifest: Codable, Sendable {
    public let version: Int
    public let workspaceId: String
    public let engine: String?
    public let inference, replay, approvals, browser, projects, mail, robots, resourceMonitor: Bool
    public let webTools: [String]
}
