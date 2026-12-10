// SPDX-License-Identifier: MIT
// Adapted from rounak/PhoneAgent 4f0e201. See client/ThirdParty/PhoneAgent/LICENSE.
import Foundation
import Network

final class SimulatorRPCServer {
    static let defaultPort: UInt16 = 45678

    typealias CommandHandler = (_ method: String, _ params: [String: Any]) async throws -> (result: Any, shouldStop: Bool)

    private let token: String
    private let listener: NWListener
    private let onStop: () -> Void
    private let commandHandler: CommandHandler
    private var connections: [NWConnection] = []
    private var startup: CheckedContinuation<Void, Error>?
    private var executing = false
    private var stopped = false
    private let queue = DispatchQueue(label: "com.phoneagent.rpc")

    init(
        token: String,
        onStop: @escaping () -> Void,
        commandHandler: @escaping CommandHandler
    ) throws {
        self.token = token
        let port = NWEndpoint.Port(rawValue: Self.defaultPort)!
        // CoreDevice can use an IPv6 ULA over a Wi-Fi-backed tunnel. Peer filtering
        // keeps loopback and tunnel traffic compatible; the token authenticates requests.
        self.listener = try NWListener(using: .tcp, on: port)
        self.onStop = onStop
        self.commandHandler = commandHandler
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                startup = continuation
                listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.finishStartup(.success(()))
                    case .failed(let error):
                        self.finishStartup(.failure(error))
                        self.close()
                        self.onStop()
                    case .cancelled:
                        self.finishStartup(.failure(RPCServerError.unavailable))
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    guard let self, !self.stopped, self.connections.count < 8,
                          Self.isLocalConnection(connection.endpoint) else {
                        connection.cancel()
                        return
                    }
                    self.connections.append(connection)
                    connection.start(queue: self.queue)
                    self.receive(on: connection, buffer: Data())
                }
                listener.start(queue: queue)
                queue.asyncAfter(deadline: .now() + .seconds(5)) { [weak self] in
                    guard let self, self.startup != nil else { return }
                    self.finishStartup(.failure(RPCServerError.unavailable))
                    self.close()
                }
            }
        }
    }

    func stop() {
        queue.async { [self] in close() }
    }

    private func finishStartup(_ result: Result<Void, Error>) {
        let pending = startup
        startup = nil
        pending?.resume(with: result)
    }

    private func close() {
        stopped = true
        finishStartup(.failure(RPCServerError.unavailable))
        for connection in connections { connection.cancel() }
        connections.removeAll()
        listener.cancel()
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        var buffer = buffer
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }

            if let data, !data.isEmpty {
                buffer.append(data)
                guard buffer.count <= 1_048_576 else { connection.cancel(); self.removeConnection(connection); return }
                self.processBufferedLines(&buffer, on: connection)
            }

            if isComplete || error != nil {
                self.removeConnection(connection)
                connection.cancel()
                return
            }

            self.receive(on: connection, buffer: buffer)
        }
    }

    private func processBufferedLines(_ buffer: inout Data, on connection: NWConnection) {
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[..<newline])
            buffer.removeSubrange(...newline)
            if line.isEmpty {
                continue
            }
            handleLine(line, on: connection)
        }
    }

    private func handleLine(_ line: Data, on connection: NWConnection) {
        let request: RPCRequest
        do {
            request = try RPCRequest(data: line)
        } catch {
            sendResponse(["id": NSNull(), "error": ["message": error.localizedDescription]], on: connection)
            return
        }
        guard !stopped, request.token == token else {
            sendResponse(["id": request.id, "error": ["message": RPCServerError.unauthorized.localizedDescription]], on: connection)
            return
        }
        guard !executing else {
            sendResponse(["id": request.id, "error": ["message": RPCServerError.busy.localizedDescription]], on: connection)
            return
        }
        executing = true
        Task { [weak self] in
            guard let self else { return }
            do {
                let outcome = try await self.commandHandler(request.method, request.params)
                self.queue.async {
                    if outcome.shouldStop { self.stopped = true }
                    self.executing = false
                    self.sendResponse(["id": request.id, "result": outcome.result], on: connection) {
                        if outcome.shouldStop {
                            self.stop()
                            self.onStop()
                        }
                    }
                }
            } catch {
                self.queue.async {
                    self.executing = false
                    self.sendResponse(["id": request.id, "error": ["message": error.localizedDescription]], on: connection)
                }
            }
        }
    }

    private func sendResponse(
        _ object: [String: Any],
        on connection: NWConnection,
        completion: (() -> Void)? = nil
    ) {
        guard JSONSerialization.isValidJSONObject(object),
              let payload = try? JSONSerialization.data(withJSONObject: object)
        else {
            completion?()
            return
        }

        var framed = payload
        framed.append(0x0A)

        connection.send(content: framed, completion: .contentProcessed { _ in
            completion?()
        })
    }

    private func removeConnection(_ connection: NWConnection) {
        connections.removeAll { $0 === connection }
    }

    private static func isLocalConnection(_ endpoint: NWEndpoint) -> Bool {
        // Defense-in-depth: only accept:
        // - loopback peers (simulator / same-host workflows)
        // - IPv6 Unique Local Addresses (CoreDevice tunnel on paired physical devices)
        guard case .hostPort(let host, _) = endpoint else { return false }

        switch host {
        case .ipv4(let addr):
            return addr == IPv4Address.loopback
        case .ipv6(let addr):
            if addr == IPv6Address.loopback {
                return true
            }
            // ULA = fc00::/7 (addresses starting with 0xfc or 0xfd)
            return addr.rawValue.first == 0xFC || addr.rawValue.first == 0xFD
        case .name(let name, _):
            return name == "localhost"
        @unknown default:
            return false
        }
    }
}

private enum RPCServerError: Swift.Error, LocalizedError {
    case unauthorized
    case unavailable
    case busy
    case invalidJSON
    case missingMethod
    case invalidMethod
    case invalidParams

    var errorDescription: String? {
        switch self {
        case .unauthorized: "Invalid ESPA session token"
        case .unavailable: "The ESPA bridge listener did not become ready."
        case .busy: "An ESPA command is already in progress."
        case .invalidJSON:
            "Invalid JSON payload"
        case .missingMethod:
            "Missing 'method' field"
        case .invalidMethod:
            "Field 'method' must be a string"
        case .invalidParams:
            "Field 'params' must be an object"
        }
    }
}

private struct RPCRequest {
    let token: String?
    let id: Any
    let method: String
    let params: [String: Any]

    init(data: Data) throws {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RPCServerError.invalidJSON
        }
        let objectParams = object["params"] as? [String: Any]
        guard let methodValue = object["method"] else {
            throw RPCServerError.missingMethod
        }
        guard let method = methodValue as? String else {
            throw RPCServerError.invalidMethod
        }
        if let params = object["params"], !(params is [String: Any]) {
            throw RPCServerError.invalidParams
        }

        self.token = object["token"] as? String
        self.id = object["id"] ?? NSNull()
        self.method = method
        self.params = objectParams ?? [:]
    }
}
