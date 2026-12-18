// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import AppRuntime
import CryptoKit
import Foundation

/// Called exclusively by the native account form after the user confirms the displayed booking.
enum PhoneTencentBooking {
    struct Receipt: Codable, Equatable {
        let code: String
        let joinURL: URL?
    }

    enum Failure: LocalizedError {
        case authorization, invalid, rejected, uncertain, offline
        var errorDescription: String? {
            switch self {
            case .authorization: "请连接腾讯会议账户或更新已失效的授权 Token。"
            case .invalid: "请核对会议主题和起止时间。"
            case .rejected: "腾讯会议拒绝了本次预约，请检查账户权限和会议时段。"
            case .uncertain: "未取得可验证的会议号。请先在腾讯会议的会议列表中核对，以免重复预约。"
            case .offline: "未能连接腾讯会议，请检查手机网络后重试。"
            }
        }
    }

    static let credential = "espa.phone.tencent-meeting.token"
    static var keychain: KeychainBox { KeychainBox(service: AppSettings.defaultKeychainService) }

    private final class FixedOrigin: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func request(subject: String, start: Date, end: Date, token: String) throws -> URLRequest {
        guard !subject.isEmpty, subject.count <= 120, !subject.contains(where: \.isNewline),
              start > .now, (60...43200).contains(end.timeIntervalSince(start)) else { throw Failure.invalid }
        guard !token.isEmpty, token.utf8.count <= 4096, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw Failure.authorization
        }
        var request = URLRequest(url: URL(string: "https://mcp.meeting.tencent.com/mcp/wemeet-open/v1")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 25
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("v1.1.1", forHTTPHeaderField: "X-Skill-Version")
        request.setValue(token, forHTTPHeaderField: "X-Tencent-Meeting-Token")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "schedule_meeting", "arguments": [
                "subject": subject, "start_time": start.ISO8601Format(), "end_time": end.ISO8601Format()
            ]]
        ], options: [.sortedKeys])
        return request
    }

    static func receipt(data: Data, status: Int) throws -> Receipt {
        if status == 401 || status == 403 { throw Failure.authorization }
        guard status == 200, data.count <= 1_048_576,
              let rpc = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              rpc["jsonrpc"] as? String == "2.0", rpc["id"] as? Int == 1 else { throw Failure.uncertain }
        let result = rpc["result"] as? [String: Any]
        if let error = (rpc["error"] ?? result?["error"]) as? [String: Any] {
            let message = (error["message"] as? String ?? "").lowercased()
            if ["鉴权失败", "token 无效", "invalid token", "unauthorized"].contains(where: message.contains) {
                throw Failure.authorization
            }
            if error["code"] as? Int == -32602 || message.contains("参数") { throw Failure.rejected }
            throw Failure.uncertain
        }
        guard let result, result["isError"] as? Bool != true else { throw Failure.uncertain }

        func find(_ object: Any?, depth: Int = 0) -> Receipt? {
            guard depth < 6 else { return nil }
            if let rows = object as? [Any] { return rows.lazy.compactMap { find($0, depth: depth + 1) }.first }
            guard let row = object as? [String: Any], row["error"] == nil else { return nil }
            if let status = row["status_code"] as? Int {
                guard (200..<300).contains(status) else { return nil }
                if let body = row["body"] as? String,
                   let payload = try? JSONSerialization.jsonObject(with: Data(body.utf8)) {
                    return find(payload, depth: depth + 1)
                }
                return find(row["body"], depth: depth + 1)
            }
            let code = row["meeting_code"] as? String ?? (row["meeting_code"] as? NSNumber)?.stringValue
            if let code, code.range(of: #"^[0-9]{9,12}$"#, options: .regularExpression) != nil {
                let link = (row["join_url"] as? String).flatMap(URL.init(string:))
                let trusted = link?.scheme == "https" && ["meeting.tencent.com", "wemeet.qq.com", "voovmeeting.com"].contains(link?.host ?? "")
                return Receipt(code: code, joinURL: trusted ? link : nil)
            }
            for field in ["data", "meeting_info_list", "meeting_info", "meeting"] {
                if let value = find(row[field], depth: depth + 1) { return value }
            }
            return nil
        }
        if let value = find(result["structuredContent"]) { return value }
        for part in result["content"] as? [[String: Any]] ?? [] where part["type"] as? String == "text" {
            guard let text = part["text"] as? String else { continue }
            if let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)), let value = find(json) { return value }
        }
        throw Failure.uncertain
    }

    @MainActor static func book(subject: String, start: Date, end: Date) async throws -> Receipt {
        guard let token = try keychain.readString(account: credential) else { throw Failure.authorization }
        let request = try request(subject: subject, start: start, end: end, token: token)
        // Persist a write-ahead marker so losing a reply or closing the sheet cannot resend the same booking.
        let fingerprint = SHA256.hash(data: Data(token.utf8) + (request.httpBody ?? Data())).map { String(format: "%02x", $0) }.joined()
        let account = "espa.phone.meeting." + fingerprint
        if let saved = try keychain.read(account: account) {
            guard let receipt = try? JSONDecoder().decode(Receipt.self, from: saved) else { throw Failure.uncertain }
            return receipt
        }
        try keychain.save("pending", account: account)
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config, delegate: FixedOrigin(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(for: request)
            let receipt = try receipt(data: data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
            try keychain.save(JSONEncoder().encode(receipt), account: account)
            return receipt
        } catch let error as Failure {
            switch error {
            case .authorization, .rejected: try keychain.delete(account: account)
            default: break
            }
            throw error
        } catch let error as URLError where [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost].contains(error.code) {
            try keychain.delete(account: account)
            throw Failure.offline
        } catch { throw Failure.uncertain }
    }
}
