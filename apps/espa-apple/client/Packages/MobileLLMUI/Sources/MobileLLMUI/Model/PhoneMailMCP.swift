// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation

/// Private in-process MCP transport. Only the confirmed phone form owns the authenticated delivery
/// closure. The JSON-RPC arguments contain the reviewed message, never a mailbox credential.
struct PhoneMailMCP {
    struct Message: Codable, Equatable {
        let recipients: [String]
        let subject: String
        let body: String
    }

    private static let tool = "send_email"
    let deliver: (Message) async throws -> Void

    func send(_ message: Message) async throws {
        let arguments = try JSONSerialization.jsonObject(with: JSONEncoder().encode(message))
        let call = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": Self.tool, "arguments": arguments]
        ])
        let response = try await handle(call)
        guard let reply = try JSONSerialization.jsonObject(with: response) as? [String: Any],
              reply["id"] as? Int == 1, let result = reply["result"] as? [String: Any],
              let receipt = result["structuredContent"] as? [String: String],
              receipt["status"] == "accepted" else { throw PhoneMailSubmission.Failure.uncertain }
    }

    func handle(_ data: Data) async throws -> Data {
        let request = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let id = request?["id"] ?? NSNull()
        func reply(_ field: String, _ value: Any) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, field: value])
        }
        guard request?["jsonrpc"] as? String == "2.0", let method = request?["method"] as? String else {
            return try reply("error", ["code": -32600, "message": "Invalid request"])
        }
        let params = request?["params"] as? [String: Any]
        switch method {
        case "initialize":
            return try reply("result", ["protocolVersion": "2025-11-25", "capabilities": ["tools": [String: Bool]()],
                                        "serverInfo": ["name": "espa-phone-mail", "version": "1"]])
        case "notifications/initialized":
            return Data()
        case "tools/list":
            let properties: [String: Any] = ["recipients": ["type": "array", "items": ["type": "string"]],
                                             "subject": ["type": "string"], "body": ["type": "string"]]
            return try reply("result", ["tools": [["name": Self.tool, "description": "Send a reviewed email from this iPhone.",
                "inputSchema": ["type": "object", "properties": properties, "required": ["recipients", "subject", "body"]]]]])
        case "tools/call":
            guard !(id is NSNull), params?["name"] as? String == Self.tool, let args = params?["arguments"] as? [String: Any],
                  let message = try? JSONDecoder().decode(Message.self, from: JSONSerialization.data(withJSONObject: args)) else {
                return try reply("error", ["code": -32602, "message": "Invalid tool call"])
            }
            try await deliver(message)
            return try reply("result", ["structuredContent": ["status": "accepted"],
                                        "content": [["type": "text", "text": "Mailbox server accepted the message."]]])
        default:
            return try reply("error", ["code": -32601, "message": "Method not found"])
        }
    }
}
