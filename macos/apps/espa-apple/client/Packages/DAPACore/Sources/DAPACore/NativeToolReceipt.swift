// SPDX-License-Identifier: MIT
import Foundation

public struct NativeToolReceipt: Decodable, Equatable, Sendable {
    public enum Status: String, Decodable, Sendable {
        case succeeded, accepted, cancelled, failed, uncertain
    }

    public let version: Int
    public let workspaceId, runId, callId, operation, effect, message: String
    public let botId, conversationId, deviceId: String?
    public let status: Status

    public func matches(workspaceID: String, botID: String?, conversationID: String?, runID: String) -> Bool {
        func sameID(_ left: String?, _ right: String?) -> Bool {
            if let left, let right, let uuid = UUID(uuidString: left) { return uuid == UUID(uuidString: right) }
            return left == right
        }
        return version == 1 && workspaceId == workspaceID && botId == botID &&
            sameID(conversationId, conversationID) && sameID(runId, runID) && !callId.isEmpty &&
            !operation.isEmpty && (effect == "read" || effect == "write")
    }
}
