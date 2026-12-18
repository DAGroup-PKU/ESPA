// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#if os(iOS)
import Foundation

@MainActor final class PhoneRunnerClient {
    private static var outstanding: UUID?

    func call(_ method: String, _ parameters: [String: Any] = [:]) async throws -> [String: Any] {
        try Task.checkCancellation()
        guard Self.outstanding == nil else { throw PhoneControlMailbox.Failure(message: "另一个手机动作正在执行。") }
        let id = UUID()
        Self.outstanding = id
        defer { Self.outstanding = nil }
        let request = PhoneControlMailbox.Command(id: id, deadline: Date.now.addingTimeInterval(18),
            method: method, parameters: try JSONSerialization.data(withJSONObject: parameters))
        try PhoneControlMailbox.write(request, to: "command")
        defer { try? PhoneControlMailbox.remove("command") }
        while Date.now < request.deadline {
            try Task.checkCancellation()
            if let reply = try PhoneControlMailbox.read(PhoneControlMailbox.Reply.self, from: "reply"), reply.id == id {
                try PhoneControlMailbox.remove("reply")
                if let error = reply.error { throw PhoneControlMailbox.Failure(message: error) }
                guard let bytes = reply.result,
                      let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
                    throw PhoneControlMailbox.Failure(message: "手机控制返回了无效结果。")
                }
                return object
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw PhoneControlMailbox.Failure(message: "ESPA 控制进程未在时限内回应。请在手机上启动控制进程，并核对是否已执行上一步。")
    }
}
#endif
