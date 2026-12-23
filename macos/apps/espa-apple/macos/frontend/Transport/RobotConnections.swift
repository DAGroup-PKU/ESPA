// SPDX-License-Identifier: MIT
#if os(macOS)
import AppUI
import DAPACore
import Foundation

struct RobotConnection: Codable, Identifiable {
    struct Capability: Codable {
        private enum CodingKeys: String, CodingKey { case id, description }
        let rowID = UUID()
        var id = ""
        var description = ""
    }

    struct Authentication: Codable {
        enum Kind: String, Codable { case none, bearer, header }
        var type = Kind.none
        var name: String?
    }

    var id: String?
    var name = ""
    var baseUrl = ""
    var auth = Authentication()
    var capabilities = [Capability()]
    var allowPrivate = false
    var allowBots = false
    var enabled = false

    var validCapabilities: Bool {
        let ids = capabilities.map { $0.id.trimmingCharacters(in: .whitespacesAndNewlines) }
        return (1...40).contains(ids.count) && Set(ids).count == ids.count &&
            ids.allSatisfy { $0.wholeMatch(of: #/[a-z][a-z0-9_.-]{0,63}/#) != nil } &&
            capabilities.allSatisfy { $0.description.utf16.count <= 500 }
    }

    var validAddress: Bool {
        guard let url = URLComponents(string: baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.host?.isEmpty == false, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, baseUrl.utf16.count <= 2048 else { return false }
        return url.scheme?.lowercased() == "https" || (allowPrivate && url.scheme?.lowercased() == "http")
    }
}

struct RobotConnections: Decodable {
    let workspaceId: String
    let revision: Int
    let connections: [RobotConnection]

    enum Command {
        case save(RobotConnection)
        case enable(String, credential: String)
        case disable(String)
        case remove(String)
    }

    struct Request: Encodable {
        let workspaceId: String
        let action: String
        var revision: Int?
        var id: String?
        var config: RobotConnection?
        var credential: String?
    }

    enum Failure: LocalizedError {
        case unsupported, changed, invalid, credential, duplicate, limit, unconfirmed

        var errorDescription: String? {
            switch self {
            case .unsupported: interfaceText("请更新本机 ESPA 服务以管理机器人连接。")
            case .changed: interfaceText("工作区或连接已变更，请刷新后重试。")
            case .invalid: interfaceText("请检查地址、认证方式和任务类型，私网地址需单独授权。")
            case .credential: interfaceText("请输入 1 至 4096 个不含空格的可打印 ASCII 字符。")
            case .duplicate: interfaceText("此机器人名称已存在。")
            case .limit: interfaceText("最多可添加 16 个机器人连接。")
            case .unconfirmed: interfaceText("未收到本机服务的有效回执，请刷新并核对连接状态。")
            }
        }
    }

    func request(_ command: Command) throws -> Request {
        func target(_ id: String, enabled: Bool) throws -> RobotConnection {
            guard let item = connections.first(where: { $0.id == id }), item.enabled == enabled else {
                throw Failure.changed
            }
            return item
        }
        switch command {
        case .save(var item):
            let id = item.id
            if let id { _ = try target(id, enabled: false) }
            item.id = nil
            item.enabled = false
            if item.auth.type != .header { item.auth.name = nil }
            guard item.validAddress, item.validCapabilities else { throw Failure.invalid }
            return Request(workspaceId: workspaceId, action: "save", revision: revision, id: id, config: item)
        case .enable(let id, let credential):
            let requiresCredential = try target(id, enabled: false).auth.type != .none
            if requiresCredential && (!(1...4096).contains(credential.utf8.count) ||
                !credential.utf8.allSatisfy({ (33...126).contains($0) })) { throw Failure.credential }
            return Request(workspaceId: workspaceId, action: "enable", revision: revision, id: id,
                           credential: requiresCredential ? credential : nil)
        case .disable(let id):
            _ = try target(id, enabled: true)
            return Request(workspaceId: workspaceId, action: "disable", revision: revision, id: id)
        case .remove(let id):
            _ = try target(id, enabled: false)
            return Request(workspaceId: workspaceId, action: "remove", revision: revision, id: id)
        }
    }

    static func decode(_ data: Data, status: Int, for request: Request) throws -> Self {
        struct Rejection: Decodable { let error: String }
        guard status == 200 else {
            switch (try? JSONDecoder().decode(Rejection.self, from: data))?.error {
            case "robot_connection_changed", "workspace_changed": throw Failure.changed
            case "robot_connection_exists": throw Failure.duplicate
            case "robot_connection_limit": throw Failure.limit
            case "invalid_robot_config": throw Failure.invalid
            case "invalid_robot_credential": throw Failure.credential
            default: throw Failure.unconfirmed
            }
        }
        guard let snapshot = try? JSONDecoder().decode(Self.self, from: data),
              snapshot.workspaceId == request.workspaceId, snapshot.revision > 0,
              request.revision.map({ snapshot.revision - 1 == $0 }) ?? true,
              snapshot.connections.count <= 16,
              Set(snapshot.connections.compactMap(\.id)).count == snapshot.connections.count,
              snapshot.connections.allSatisfy({ UUID(uuidString: $0.id ?? "") != nil && $0.validAddress && $0.validCapabilities })
        else { throw Failure.unconfirmed }
        let item = snapshot.connections.first { $0.id == request.id }
        switch request.action {
        case "enable": guard item?.enabled == true else { throw Failure.unconfirmed }
        case "disable": guard item?.enabled == false else { throw Failure.unconfirmed }
        case "remove": guard item == nil else { throw Failure.unconfirmed }
        case "save":
            let name = request.config?.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let saved = request.id == nil ? snapshot.connections.first { $0.name == name } : item
            guard saved?.enabled == false else { throw Failure.unconfirmed }
        default: break
        }
        return snapshot
    }

    @MainActor
    static func send(_ input: Request) async throws -> Self {
        let endpoint = try ServerEndpoint(NativeWorkbenchClient.macOrigin)
        guard endpoint.isLoopback else { throw Failure.unsupported }
        let session = NativeWorkbenchClient.session(endpoint: endpoint, directLoopback: true)
        defer { session.finishTasksAndInvalidate() }
        return try await exchange(input, using: session) { path in
            try await NativeWorkbenchClient.authorizedRequest(path, endpoint: endpoint, paired: "")
        }
    }

    @MainActor
    static func exchange(_ input: Request, using session: URLSession,
                         authorize: (String) async throws -> URLRequest) async throws -> Self {
        if input.action == "list" {
            struct Catalog: Decodable {
                let workspaceId: String
                let robotConnectionsVersion: Int?
            }
            let request = try await authorize("local-catalog")
            let (data, response) = try await NativeWorkbenchClient.send(request, using: session)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let catalog = try? JSONDecoder().decode(Catalog.self, from: data),
                  catalog.robotConnectionsVersion == 1 else { throw Failure.unsupported }
            guard catalog.workspaceId == input.workspaceId else { throw Failure.changed }
        }
        var request = try await authorize("robot-connections")
        guard request.url?.host == "127.0.0.1" else { throw Failure.unsupported }
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(input)
        try Task.checkCancellation()
        let (data, response) = try await NativeWorkbenchClient.send(request, using: session)
        guard let http = response as? HTTPURLResponse, http.mimeType == "application/json" else { throw Failure.unconfirmed }
        return try decode(data, status: http.statusCode, for: input)
    }
}
#endif
