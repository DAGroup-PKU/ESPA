// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import AgentContracts
import AppUI
import Foundation
import LLMCore
#if os(iOS)
import AgentRuntime
import AppRuntime
import CryptoKit
import CoreImage.CIFilterBuiltins
import DAPACore
import Darwin
import LLMEngineLlama
import MobileLLMUI
import SwiftUI
import UIKit
import WebKit

/// The authenticated workbench can use the selected on-device model for a single inference at a time.
/// The connection supplies model inputs and the workbench executes any resulting tool calls.
@MainActor
final class PairedPhoneCompute {
    private(set) static weak var nativeOwner: PairedPhoneCompute?

    static func forNativeApp(endpoint: ServerEndpoint, container: AppContainer, cookieStore: WKHTTPCookieStore) -> PairedPhoneCompute {
        if let current = nativeOwner, current.endpoint == endpoint, current.container === container { return current }
        let client = PairedPhoneCompute(endpoint: endpoint, container: container, cookieStore: cookieStore)
        nativeOwner = client
        return client
    }

    static func forWorkbench(endpoint: ServerEndpoint, container: AppContainer, cookieStore: WKHTTPCookieStore) -> PairedPhoneCompute {
        if let current = nativeOwner, current.endpoint == endpoint, current.container === container { return current }
        return PairedPhoneCompute(endpoint: endpoint, container: container, cookieStore: cookieStore)
    }

    private let endpoint: ServerEndpoint
    private let container: AppContainer
    private let cookieStore: WKHTTPCookieStore
    private let session: URLSession
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var generation: (id: String, socket: URLSessionWebSocketTask, task: Task<Void, Never>)?
    private var registration: Registration?
    private var samplesEnabled = false
    private var previousCPUSample: PhoneCPUSample?
    private var cpuPercent: Double?
    private var epoch = 0
    private var checking = false

    private struct Registration: Equatable {
        let model: ModelRegistration?
        let cookie: String
    }

    private struct ModelRegistration: Equatable {
        let modelID: String
        let variantID: String
        let name: String
        let context: Int
    }

    init(endpoint: ServerEndpoint, container: AppContainer, cookieStore: WKHTTPCookieStore) {
        self.endpoint = endpoint
        self.container = container
        self.cookieStore = cookieStore
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: NoInferenceRedirect(), delegateQueue: nil)
    }

    func refresh() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        let refreshEpoch = epoch
        let cookies = await cookieStore.allCookies()
        guard !Task.isCancelled, epoch == refreshEpoch else { return }
        guard let cookie = Self.authorizationCookie(cookies, host: endpoint.url.host) else {
            disconnect()
            return
        }
        let next = Registration(model: selectedModel, cookie: cookie)
        if registration == next, let socket {
            if samplesEnabled {
                do { try await publishSample(on: socket) }
                catch { if self.socket === socket { disconnect() } }
            }
            return
        }
        disconnect()
        guard var url = URLComponents(url: endpoint.url, resolvingAgainstBaseURL: false) else { return }
        url.scheme = "wss"
        url.path = "/__dapa/phone-inference"
        guard let address = url.url else { return }
        var request = URLRequest(url: address)
        request.setValue(endpoint.displayName, forHTTPHeaderField: "Origin")
        request.setValue(next.cookie, forHTTPHeaderField: "Cookie")
        request.setValue("DAPA-Phone/1", forHTTPHeaderField: "User-Agent")
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 262_144
        self.socket = socket
        registration = next
        socket.resume()
        receiveTask = Task { [weak self] in
            await self?.receive(on: socket, registration: next)
        }
    }

    func disconnect() {
        epoch &+= 1
        receiveTask?.cancel()
        receiveTask = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        registration = nil
        samplesEnabled = false
        // Retain the generation slot until its model operation drains.
        generation?.task.cancel()
    }

    func close() {
        disconnect()
        session.invalidateAndCancel()
    }

    private var selectedModel: ModelRegistration? {
        guard let active = container.models.active,
              container.isConfiguredPhoneComputeVariant(active.variant),
              active.variant.engine == .llamaCpp || active.variant.engine == .mlx else { return nil }
        let name = active.model.displayName
        let detail = active.variant.quant.displayName
        return ModelRegistration(
            modelID: active.model.id,
            variantID: active.variant.id,
            name: container.settings.unifiedSetup ? "\(name) · \(detail)" : name,
            context: ContextPolicy.taskCapacity(for: active.model, variant: active.variant)
        )
    }

    func hasPairedSession() async -> Bool {
        Self.authorizationCookie(await cookieStore.allCookies(), host: endpoint.url.host) != nil
    }

    func foregroundProcessStatus() -> [String: JSONValue] {
        var sample = processSample(running: generation != nil)
        sample["at"] = .string(Date().ISO8601Format())
        var status: [String: JSONValue] = ["sample": .object(sample)]
        if let model = selectedModel { status["displayName"] = .string(model.name) }
        return status
    }

    private static func authorizationCookie(_ cookies: [HTTPCookie], host: String?) -> String? {
        let sessionNames = ["better-auth.session_token", "__Secure-better-auth.session_token"]
        let allowed = Set(sessionNames + ["__Host-dapa_device", "CF_Authorization"])
        let selected = cookies.filter { cookie in
            allowed.contains(cookie.name) && cookie.isSecure && cookie.path == "/"
                && (cookie.expiresDate.map { $0 > Date() } ?? true)
                && cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() == host
        }
        guard selected.contains(where: { $0.name == "__Host-dapa_device" }),
              selected.contains(where: { sessionNames.contains($0.name) }),
              Set(selected.map(\.name)).count == selected.count
        else { return nil }
        return HTTPCookie.requestHeaderFields(with: selected.sorted { $0.name < $1.name })["Cookie"]
    }

    private func receive(on socket: URLSessionWebSocketTask, registration: Registration) async {
        defer { if self.socket === socket { disconnect() } }
        do {
            if let model = registration.model {
                try await send(socket, [
                    "type": .string("ready"),
                    "model": .string(model.modelID),
                    "displayName": .string(model.name),
                    "context": .integer(Int64(model.context)),
                    "tools": .bool(true),
                    "processMetrics": .bool(true)
                ])
            } else {
                try await send(socket, ["type": .string("monitor")])
            }
            var ready = false
            while !Task.isCancelled {
                let event = try await socket.receive()
                let data: Data
                switch event {
                case .string(let text): data = Data(text.utf8)
                case .data(let bytes): data = bytes
                @unknown default: throw InferenceError.invalidRequest
                }
                guard self.socket === socket else { return }
                let message = try JSONDecoder().decode(PhoneInferenceEnvelope.self, from: data)
                switch message.type {
                case "ready":
                    ready = true
                    if message.processMetrics == true, !samplesEnabled {
                        samplesEnabled = true
                        try await publishSample(on: socket)
                    }
                case "generate":
                    guard ready, let id = message.id, id.utf8.count <= 128,
                          let request = message.request, let model = registration.model
                    else { throw InferenceError.invalidRequest }
                    if generation != nil {
                        try await sendError(socket, id: id, failure: .busy)
                    } else {
                        generation = (id, socket, Task { [weak self] in
                            await self?.generate(request, id: id, on: socket, registered: model)
                        })
                    }
                case "cancel":
                    if generation?.id == message.id { generation?.task.cancel() }
                default:
                    throw InferenceError.invalidRequest
                }
            }
        } catch {
            // An expired workbench session or unreachable gateway is retried only while foregrounded.
        }
    }

    private func generate(
        _ request: PhoneInferenceRequest, id: String,
        on socket: URLSessionWebSocketTask, registered: ModelRegistration
    ) async {
        defer { generation = nil }
        var measurement: PhoneInferenceMeasurement?
        var engine: EngineKind?
        var engineEmittedOutput = false

        func failureRuntime() -> [String: JSONValue]? {
            guard engineEmittedOutput, let engine else { return nil }
            return measurement?.finish(engine: engine)
        }

        do {
            guard self.socket === socket,
                  let model = container.models.active, model.model.id == registered.modelID,
                  model.variant.id == registered.variantID
            else { throw InferenceError.modelUnavailable }

            func stream(_ delta: [String: JSONValue]) async throws {
                try await send(socket, ["type": .string("delta"), "id": .string(id), "delta": .object(delta)])
            }

            engine = model.variant.engine
            measurement = PhoneInferenceMeasurement()
            let result = try await generatePhoneRound(request, container: container,
                modelID: registered.modelID, variantID: registered.variantID, context: registered.context,
                isCurrent: { self.socket === socket }, onOutput: { engineEmittedOutput = true },
                onText: { try await stream(["content": .string($0)]) })
            let (calls, stats) = result
            let runtime = measurement?.finish(engine: model.variant.engine)
            if !calls.isEmpty {
                let payload = calls.enumerated().map { phoneToolCall($0.element, index: $0.offset) }
                try await stream(["tool_calls": .array(payload)])
            }
            let input = Int64(max(0, stats.promptTokens))
            let output = Int64(max(0, stats.genTokens))
            var done: [String: JSONValue] = [
                "type": .string("done"), "id": .string(id),
                "finishReason": .string(calls.isEmpty ? (stats.stopReason == .maxTokens ? "length" : "stop") : "tool_calls"),
                "usage": .object(["prompt_tokens": .integer(input), "completion_tokens": .integer(output),
                                  "total_tokens": .integer(input + output)])
            ]
            if let runtime { done["runtime"] = .object(runtime) }
            try await send(socket, done)
        } catch is CancellationError {
            try? await sendError(socket, id: id, failure: .interrupted, runtime: failureRuntime())
        } catch LlamaEngine.EngineError.contextWindowExceeded {
            try? await sendError(socket, id: id, failure: .contextExceeded, runtime: failureRuntime())
        } catch {
            try? await sendError(socket, id: id, failure: error as? InferenceError ?? .inferenceFailed,
                                 runtime: failureRuntime())
        }
    }

    private func publishSample(on socket: URLSessionWebSocketTask) async throws {
        let metrics = processSample(running: generation?.socket === socket)
        try await send(socket, ["type": .string("metrics"), "metrics": .object(metrics)])
    }

    private func processSample(running: Bool) -> [String: JSONValue] {
        var metrics = PhoneInferenceMeasurement.memoryAndThermal()
        metrics["running"] = .bool(running)
        let next = PhoneCPUSample()
        if let prior = previousCPUSample {
            // The WebView and socket can ask within the same measurement window.
            if next.elapsedNanoseconds(since: prior) >= 500_000_000 {
                cpuPercent = next.percent(since: prior)
                previousCPUSample = next
            }
        } else {
            previousCPUSample = next
        }
        if let cpuPercent { metrics["cpuPercent"] = .number(cpuPercent) }
        return metrics
    }

    private func sendError(
        _ socket: URLSessionWebSocketTask, id: String, failure: InferenceError,
        runtime: [String: JSONValue]? = nil
    ) async throws {
        guard self.socket === socket else { return }
        var frame: [String: JSONValue] = ["type": .string("error"), "id": .string(id),
                                         "code": .string(failure.rawValue), "message": .string(failure.message)]
        if let runtime { frame["runtime"] = .object(runtime) }
        try await send(socket, frame)
    }

    private func send(_ socket: URLSessionWebSocketTask, _ fields: [String: JSONValue]) async throws {
        guard self.socket === socket else { throw CancellationError() }
        let data = try JSONEncoder().encode(fields)
        try await socket.send(.string(String(decoding: data, as: UTF8.self)))
    }
}

private func phoneToolCall(_ call: ToolCall, index: Int? = nil) -> JSONValue {
    var value: [String: JSONValue] = [
        "id": .string("call_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"),
        "type": .string("function"),
        "function": .object(["name": .string(call.name), "arguments": .string(call.argumentsJSON)])
    ]
    if let index { value["index"] = .integer(Int64(index)) }
    return .object(value)
}

@MainActor
private func generatePhoneRound(_ request: PhoneInferenceRequest, container: AppContainer,
                                modelID: String, variantID: String, context: Int, allowInactive: Bool = false,
                                isCurrent: @escaping @MainActor @Sendable () -> Bool,
                                canStart: @escaping @MainActor @Sendable () -> Bool = { true },
                                onOutput: @escaping @MainActor () -> Void,
                                onText: @escaping @MainActor (String) async throws -> Void) async throws
    -> (calls: [ToolCall], stats: Stats) {
    let selection = allowInactive ? container.models.pairedWorkspaceModel(modelID: modelID, variantID: variantID) : container.models.active
    guard isCurrent(), let model = selection, model.model.id == modelID,
          model.variant.id == variantID else { throw InferenceError.modelUnavailable }
    let dialect = ToolDialect(model.model.architecture.promptTemplate)
    let qwenXML = ["qwen3.5-4b", "qwen3.5-9b"].contains(modelID)
    let compiled = try request.compile(dialect: dialect, context: context, qwenXML: qwenXML)
    var emittedAnswer = false

    func attempt(_ messages: [ChatTurn]) async throws -> (calls: [ToolCall], stats: Stats) {
        var parser = ToolCallProcessor(acceptsBareJSON: dialect == .deepSeek)
        var calls: [ToolCall] = []
        var stats: Stats?

        func appendCall(_ call: ToolCall) throws {
            guard compiled.tools[call.name] != nil, calls.count < 8,
                  let value = try? JSONDecoder().decode(JSONValue.self, from: Data(call.argumentsJSON.utf8)),
                  case .object = value else { throw InferenceError.invalidToolCall }
            calls.append(call)
        }

        func streamText(_ text: String) async throws {
            guard !text.isEmpty, emittedAnswer || text.contains(where: { !$0.isWhitespace }) else { return }
            emittedAnswer = true
            try await onText(text)
        }

        func consume(_ events: [ToolCallProcessor.Event], acceptsXML: Bool) async throws {
            for event in events {
                switch event {
                case .text(let text):
                    try await streamText(text)
                case .call(let call):
                    try appendCall(call)
                case .malformed(let body):
                    guard acceptsXML, let call = PhoneQwenToolCalls.parse(body, schemas: compiled.tools)
                    else { throw InferenceError.invalidToolCall }
                    try appendCall(call)
                }
            }
        }

        try await container.models.generateForPairedWorkspace(modelID: modelID, variantID: variantID,
            messages: messages, sampling: compiled.sampling, allowInactive: allowInactive, validateAccess: {
                guard isCurrent() else { throw CancellationError() }
                guard canStart() else { throw InferenceError.busy }
            }) { delta in
            switch delta {
            case .reasoning(let text):
                if !text.isEmpty { onOutput() }
            case .answer(let text):
                if !text.isEmpty { onOutput() }
                if compiled.tools.isEmpty { try await streamText(text) }
                else { try await consume(parser.feed(text), acceptsXML: qwenXML) }
            case .done(let value):
                guard value.stopReason != .cancelled else { throw CancellationError() }
                if value.genTokens > 0 { onOutput() }
                if !compiled.tools.isEmpty { try await consume(parser.finish(), acceptsXML: false) }
                stats = value
            }
        }
        guard let stats else { throw CancellationError() }
        if compiled.requiresTool && calls.isEmpty { throw InferenceError.invalidToolCall }
        return (calls, stats)
    }

    do {
        return try await attempt(compiled.messages)
    } catch InferenceError.invalidToolCall where !emittedAnswer {
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        return try await attempt(request.correctingToolSyntax(in: compiled.messages, requiresTool: compiled.requiresTool))
    }
}

struct NativePhoneWorkModel: Codable, Sendable {
    let id: String
    let model: String
    let variant: String
    let name: String
    let engine: String

    @MainActor static func choices(in container: AppContainer, includingInactive: Bool) -> [Self] {
        let models = container.models
        if !includingInactive {
            guard let active = models.active,
                  let ready = models.pairedWorkspaceModel(modelID: active.model.id, variantID: active.variant.id) else { return [] }
            return [Self(selection: ready)]
        }
        var seen = Set<String>()
        return models.allModels.flatMap { model in
            model.variants.compactMap { variant in
                models.pairedWorkspaceModel(modelID: model.id, variantID: variant.id).map(Self.init(selection:))
            }
        }.filter { seen.insert($0.id).inserted }
    }

    init(selection: LoadedModel) {
        model = selection.model.id
        variant = selection.variant.id
        let digest = SHA256.hash(data: Data((model + "\0" + variant).utf8))
            .map { String(format: "%02x", $0) }.joined()
        id = "phone:" + digest
        let label = ModelDisplayLabel.local(selection.model, variant: selection.variant).unicodeScalars
            .filter { ![.control, .format].contains($0.properties.generalCategory) }.prefix(44)
        name = String(String.UnicodeScalarView(label)) + " · 此 iPhone"
        engine = selection.variant.engine.rawValue
    }

    var wireValue: JSONValue {
        .object(["id": .string(id), "model": .string(model), "variant": .string(variant),
                 "name": .string(name), "engine": .string(engine)])
    }

    func matches(_ other: Self?) -> Bool {
        guard let other else { return false }
        return other.id == id && other.model == model && other.variant == variant && other.engine == engine
    }
}

@MainActor
enum NativePhoneWorkApproval {
    private struct Entry: Codable {
        let workspaceID: String
        let modelID: String
        let expires: Date
    }

    private static let key = "DAPA.native-phone-work-approvals.v1"

    static func record(workspaceID: String, nonce: String, modelID: String) {
        guard let id = UUID(uuidString: nonce), modelID.hasPrefix("phone:") else { return }
        var current = activeEntries()
        if current.count >= 32, let oldest = current.min(by: { $0.value.expires < $1.value.expires })?.key {
            current.removeValue(forKey: oldest)
        }
        current[id] = Entry(workspaceID: workspaceID, modelID: modelID, expires: .now.addingTimeInterval(31 * 60))
        save(current)
    }

    static func permits(workspaceID: String, nonce: String, modelID: String) -> Bool {
        guard let id = UUID(uuidString: nonce), let entry = activeEntries()[id] else { return false }
        return entry.workspaceID == workspaceID && entry.modelID == modelID
    }

    static func revoke(_ nonce: String) {
        guard let id = UUID(uuidString: nonce) else { return }
        var current = activeEntries()
        if current.removeValue(forKey: id) != nil { save(current) }
    }

    private static func activeEntries() -> [UUID: Entry] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let entries = try? JSONDecoder().decode([UUID: Entry].self, from: data) else { return [:] }
        return entries.filter { $0.value.expires > .now }
    }

    private static func save(_ entries: [UUID: Entry]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(entries), forKey: key)
    }
}

@MainActor
struct NativePhoneWorkInference {
    let container: AppContainer

    private struct Packet: Decodable, Sendable {
        let roundId: String
        let model: NativePhoneWorkModel
        let request: PhoneInferenceRequest
        let clientNonce: String?
    }

    private struct Acknowledgment: Decodable { let ok: Bool }

    func poll(workspaceID: String) async {
        let client = NativeWorkbenchClient()
        let worker = JSONValue.string(UUID().uuidString)
        while !Task.isCancelled {
            do {
                if !container.chat.isStreaming {
                    let packet: Packet? = try await client.call("phoneInference.next", workspaceID: workspaceID,
                        botID: "phone-inference", input: ["workerId": worker])
                    if let packet {
                        try Task.checkCancellation()
                        try await perform(packet, workspaceID: workspaceID, worker: worker, client: client)
                        continue
                    }
                }
            } catch is CancellationError { return }
            catch NativeWorkbenchClient.Failure.changed { return }
            catch {}
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
    }

    private func perform(_ packet: Packet, workspaceID: String, worker: JSONValue,
                         client: NativeWorkbenchClient) async throws {
        let lease: [String: JSONValue] = ["workerId": worker, "roundId": .string(packet.roundId)]
        let generation = Task { @MainActor in await compute(packet, workspaceID: workspaceID) }
        let heartbeat = Task { @MainActor in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                do {
                    let receipt: Acknowledgment = try await client.call("phoneInference.alive", workspaceID: workspaceID,
                        botID: "phone-inference", input: lease)
                    if !receipt.ok { generation.cancel(); return }
                } catch is CancellationError { return }
                catch NativeWorkbenchClient.Failure.changed { generation.cancel(); return }
                catch NativeWorkbenchClient.Failure.unpaired { generation.cancel(); return }
                catch NativeWorkbenchClient.Failure.rejected("automation_permission_required") {
                    generation.cancel()
                    return
                }
                catch {}
            }
        }
        defer { heartbeat.cancel() }
        let outcome = await withTaskCancellationHandler { await generation.value } onCancel: { generation.cancel() }
        try Task.checkCancellation()
        var input = lease.merging(outcome, uniquingKeysWith: { existing, _ in existing })
        input["modelId"] = .string(packet.model.id)
        for retry in 0..<3 {
            do {
                let _: Acknowledgment = try await client.call("phoneInference.complete", workspaceID: workspaceID,
                    botID: "phone-inference", input: input)
                return
            } catch let error where retry < 2 && error is URLError {
                try await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func compute(_ packet: Packet, workspaceID: String) async -> [String: JSONValue] {
        func failure(_ error: InferenceError) -> [String: JSONValue] { ["error": .string(error.rawValue)] }
        let container = self.container
        let allowsInactive = packet.clientNonce != nil
        let isCurrent: @MainActor @Sendable () -> Bool = {
            guard container.nativeWorkspace.workspaceID == workspaceID else { return false }
            if let nonce = packet.clientNonce {
                return NativePhoneWorkApproval.permits(workspaceID: workspaceID, nonce: nonce, modelID: packet.model.id)
            }
            guard !container.nativeWorkspace.supportsNativePhoneWorkSelections,
                  let active = container.models.active else { return false }
            return packet.model.matches(NativePhoneWorkModel(selection: active))
        }
        guard isCurrent(),
              let selection = container.models.pairedWorkspaceModel(modelID: packet.model.model, variantID: packet.model.variant),
              packet.model.matches(NativePhoneWorkModel(selection: selection)) else { return failure(.modelUnavailable) }
        var content = ""
        let context = ContextPolicy.taskCapacity(for: selection.model, variant: selection.variant)
        do {
            let result = try await generatePhoneRound(packet.request, container: container, modelID: packet.model.model,
                variantID: packet.model.variant, context: context, allowInactive: allowsInactive,
                isCurrent: isCurrent, canStart: { !container.chat.isStreaming }, onOutput: {},
                onText: { content += $0 })
            guard isCurrent() else { return failure(.modelUnavailable) }
            let reason = result.calls.isEmpty ? (result.stats.stopReason == .maxTokens ? "length" : "stop") : "tool_calls"
            return ["result": .object(["content": .string(content), "reason": .string(reason),
                "calls": .array(result.calls.map { phoneToolCall($0) })])]
        } catch is CancellationError { return failure(.interrupted) }
        catch LlamaEngine.EngineError.contextWindowExceeded { return failure(.contextExceeded) }
        catch { return failure(error as? InferenceError ?? .inferenceFailed) }
    }
}

@MainActor
final class WeixinPhoneBridge {
    static let shared = WeixinPhoneBridge()
    weak var container: AppContainer?
    private var processing = false
    private var pushToken: String?
    private var registeredToken: String?
    private let preferenceKey = "dapa.weixin.phone.v1"

    struct Status: Decodable {
        struct QR: Decodable { let status: String; let url: String }
        let connected: Bool
        let enabled: Bool
        let polling: Bool
        let qr: QR
        let phoneActive: Bool
        let otherPhoneActive: Bool
        let modelID: String?
        let pending: Int
        let pushEnabled: Bool
        let deliveryUncertain: Bool
    }

    private struct Selection: Codable {
        let origin: String
        let workspace: String
        let model: NativePhoneWorkModel
    }

    private struct Job: Decodable {
        let id: String
        let lease: String
        let model: NativePhoneWorkModel
        let request: PhoneInferenceRequest
    }

    private struct Receipt: Decodable { let ok: Bool }

    private var selection: Selection? {
        guard let data = UserDefaults.standard.data(forKey: preferenceKey),
              let saved = try? JSONDecoder().decode(Selection.self, from: data),
              saved.origin == NativeWorkbenchClient().controlOrigin else { return nil }
        return saved
    }

    func status(workspace: String, login: Bool = false) async throws -> Status {
        try await NativeWorkbenchClient().call(login ? "weixin.login" : "weixin.status",
            workspaceID: workspace, botID: "weixin")
    }

    func select(workspace: String, model: NativePhoneWorkModel) async throws -> Status {
        let client = NativeWorkbenchClient()
        guard let origin = client.controlOrigin else { throw NativeWorkbenchClient.Failure.unpaired }
        let status: Status = try await client.call("weixin.enablePhone", workspaceID: workspace,
            botID: "weixin", input: ["model": model.wireValue])
        let value = Selection(origin: origin, workspace: workspace, model: model)
        UserDefaults.standard.set(try JSONEncoder().encode(value), forKey: preferenceKey)
        registeredToken = nil
        registerForPushIfConfigured()
        return status
    }

    func useMac(workspace: String) async throws -> Status {
        let status: Status = try await NativeWorkbenchClient().call("weixin.useMac", workspaceID: workspace, botID: "weixin")
        UserDefaults.standard.removeObject(forKey: preferenceKey)
        registeredToken = nil
        return status
    }

    func discardUncertain(workspace: String) async throws -> Status {
        try await NativeWorkbenchClient().call("weixin.discardUncertain", workspaceID: workspace, botID: "weixin")
    }

    func registerForPushIfConfigured() {
        guard selection != nil, Bundle.main.object(forInfoDictionaryKey: "ESPAAPNsEnabled") as? String == "YES"
        else { return }
        UIApplication.shared.registerForRemoteNotifications()
    }

    func receivedPushToken(_ data: Data) {
        pushToken = data.map { String(format: "%02x", $0) }.joined()
        Task { await syncPushToken() }
    }

    private func syncPushToken() async {
        guard let selection, let pushToken, registeredToken != pushToken else { return }
        do {
            let _: Status = try await NativeWorkbenchClient().call("weixin.registerPush", workspaceID: selection.workspace,
                botID: "weixin", input: ["token": .string(pushToken)])
            registeredToken = pushToken
        } catch {}
    }

    func pollWhileActive() async {
        registerForPushIfConfigured()
        while !Task.isCancelled {
            await syncPushToken()
            let processed = (try? await processOne(background: false)) ?? false
            do { try await Task.sleep(for: .seconds(processed ? 1 : 5)) }
            catch { return }
        }
    }

    func handlePush() async -> UIBackgroundFetchResult {
        await withCheckedContinuation { continuation in
            var completed = false
            let processingTask = Task { @MainActor in
                let result: UIBackgroundFetchResult
                do { result = try await processOne(background: true) ? .newData : .noData }
                catch { result = .failed }
                if !completed {
                    completed = true
                    continuation.resume(returning: result)
                }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(24))
                if !completed {
                    completed = true
                    processingTask.cancel()
                    continuation.resume(returning: .failed)
                }
            }
        }
    }

    private func processOne(background: Bool) async throws -> Bool {
        guard !processing, let container, !container.chat.isStreaming, let saved = selection,
              let model = container.models.pairedWorkspaceModel(modelID: saved.model.model, variantID: saved.model.variant),
              saved.model.matches(NativePhoneWorkModel(selection: model)),
              !background || LlamaEngine.supportsBackgroundCPU(model.variant) else { return false }
        processing = true
        defer { processing = false }
        let client = NativeWorkbenchClient()
        let work: Job? = try await client.call("weixin.next", workspaceID: saved.workspace, botID: "weixin",
            input: ["short": .bool(background)])
        guard let work else { return false }
        let lease: [String: JSONValue] = ["id": .string(work.id), "lease": .string(work.lease)]
        let stillSelected: @MainActor @Sendable () -> Bool = {
            self.selection?.model.id == saved.model.id && self.selection?.workspace == saved.workspace
                && self.selection?.origin == saved.origin
        }
        do {
            guard work.model.matches(saved.model), stillSelected() else { throw CancellationError() }
            let answer: String
            if background {
                let compiled = try work.request.compile(dialect: ToolDialect(model.model.architecture.promptTemplate),
                    context: 2_048, qwenXML: false)
                guard compiled.tools.isEmpty else { throw InferenceError.invalidRequest }
                answer = try await container.models.generateShortPhoneReply(for: model,
                    using: LlamaEngine(cpuOnly: true), messages: compiled.messages, sampling: compiled.sampling)
            } else {
                var text = ""
                _ = try await generatePhoneRound(work.request, container: container, modelID: model.model.id,
                    variantID: model.variant.id, context: min(4_096, ContextPolicy.taskCapacity(for: model.model, variant: model.variant)),
                    allowInactive: true, isCurrent: stillSelected, canStart: { !container.chat.isStreaming },
                    onOutput: {}, onText: { text += $0 })
                answer = text
            }
            try Task.checkCancellation()
            guard stillSelected(), !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw InferenceError.inferenceFailed
            }
            var result = lease
            result["answer"] = .string(answer)
            let receipt: Receipt = try await client.call("weixin.complete", workspaceID: saved.workspace, botID: "weixin", input: result)
            return receipt.ok
        } catch {
            // A cancelled foreground job can leave its lease immediately when the connection still works.
            Task { @MainActor in
                let _: Receipt? = try? await client.call("weixin.releaseJob", workspaceID: saved.workspace,
                    botID: "weixin", input: lease)
            }
            throw error
        }
    }
}

@MainActor
final class WeixinPushDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        WeixinPhoneBridge.shared.receivedPushToken(deviceToken)
    }

    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        guard (userInfo["espa_weixin"] as? Int) == 1 else { return .noData }
        return await WeixinPhoneBridge.shared.handlePush()
    }
}

struct WeixinPhoneSettings: View {
    let container: AppContainer
    @Environment(\.scenePhase) private var phase
    @State private var status: WeixinPhoneBridge.Status?
    @State private var selectedID = ""
    @State private var error: String?
    @State private var working = false
    @State private var confirmPhone = false
    @State private var confirmDiscard = false

    private var models: [NativePhoneWorkModel] { NativePhoneWorkModel.choices(in: container, includingInactive: true) }
    private var workspace: String? { container.nativeWorkspace.workspaceID }

    var body: some View {
        Form {
            Section(interfaceText("微信连接")) {
                if let status {
                    Label(status.connected ? (status.polling ? "已绑定 · 接收消息中" : interfaceText("已绑定 · 接收已暂停")) : interfaceText("微信尚未绑定"),
                          systemImage: status.connected ? "checkmark.circle" : "message")
                    if !status.connected {
                        Button(interfaceText("获取绑定二维码")) { run { try await refresh(login: true) } }
                        if ["wait", "scaned"].contains(status.qr.status),
                           let code = qrImage(status.qr.url) {
                            Image(uiImage: code).interpolation(.none).resizable().scaledToFit()
                                .frame(maxWidth: 200).accessibilityLabel(interfaceText("微信绑定二维码"))
                            Text(status.qr.status == "scaned" ? interfaceText("请在微信里确认绑定。") : interfaceText("用另一台设备上的微信扫码。"))
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if let error {
                    Text(error).foregroundStyle(.secondary)
                    Button(interfaceText("重试")) { run { try await refresh() } }
                } else {
                    ProgressView(interfaceText("正在读取配对 Mac 的微信状态…"))
                }
            }
            if let status, status.connected {
                Section(interfaceText("推理设备")) {
                    if status.otherPhoneActive {
                        Text(interfaceText("另一台已配对 iPhone 正在处理微信消息。"))
                    } else {
                        if models.isEmpty { Text(interfaceText("请先在此 iPhone 安装一个本地模型。")).foregroundStyle(.secondary) }
                        else {
                            Picker(interfaceText("此 iPhone 的模型"), selection: $selectedID) {
                                Text(interfaceText("选择模型")).tag("")
                                ForEach(models, id: \.id) { model in Text(model.name).tag(model.id) }
                            }
                            Button(status.phoneActive ? interfaceText("更新 iPhone 推理模型") : interfaceText("由此 iPhone 回微信")) { confirmPhone = true }
                                .disabled(!models.contains { $0.id == selectedID } || (status.phoneActive && selectedID == status.modelID))
                        }
                        if status.phoneActive {
                            LabeledContent(interfaceText("待处理"), value: String(status.pending))
                            if status.deliveryUncertain {
                                Text(interfaceText("有一条微信回复未收到送达确认。请先到微信核对。")).foregroundStyle(.secondary)
                                Button(interfaceText("已核对，跳过这条任务"), role: .destructive) { confirmDiscard = true }
                            }
                            LabeledContent(interfaceText("锁屏尝试"), value: status.pushEnabled ? interfaceText("静默推送已配置") : interfaceText("静默推送尚未配置"))
                            Text(interfaceText("Mac 收取并保留待处理消息。打开 ESPA 时，本机自动处理。开启静默推送后，兼容的小型 GGUF 模型可在锁屏时尝试短回复。"))
                                .foregroundStyle(.secondary)
                            Button(interfaceText("切回 Mac 推理")) {
                                run {
                                    guard let workspace else { throw NativeWorkbenchClient.Failure.unpaired }
                                    self.status = try await WeixinPhoneBridge.shared.useMac(workspace: workspace)
                                }
                            }
                            .disabled(status.pending > 0)
                        } else { Text(interfaceText("当前由配对的 Mac 推理。")).foregroundStyle(.secondary) }
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
        }
        .disabled(working)
        .navigationTitle(interfaceText("微信连接"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                if !working {
                    do { try await refresh() }
                    catch where status == nil { self.error = error.localizedDescription }
                    catch {}
                }
                do { try await Task.sleep(for: .seconds(3)) }
                catch { return }
            }
        }
        .confirmationDialog(interfaceText("由这台 iPhone 回微信？"), isPresented: $confirmPhone, titleVisibility: .visible) {
            Button(interfaceText("使用此 iPhone")) {
                run {
                    guard let workspace else { throw NativeWorkbenchClient.Failure.unpaired }
                    guard let model = models.first(where: { $0.id == selectedID }) else { return }
                    status = try await WeixinPhoneBridge.shared.select(workspace: workspace, model: model)
                }
            }
        } message: {
            Text(interfaceText("只处理已绑定微信账号发来的文字。iPhone 暂时无法运行时，消息会在配对 Mac 上排队。"))
        }
        .confirmationDialog(interfaceText("跳过送达状态不明的任务？"), isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button(interfaceText("跳过任务"), role: .destructive) {
                run {
                    guard let workspace else { throw NativeWorkbenchClient.Failure.unpaired }
                    status = try await WeixinPhoneBridge.shared.discardUncertain(workspace: workspace)
                }
            }
        }
    }

    private func refresh(login: Bool = false) async throws {
        guard let workspace else { throw NativeWorkbenchClient.Failure.unpaired }
        let value = try await WeixinPhoneBridge.shared.status(workspace: workspace, login: login)
        status = value
        if selectedID.isEmpty { selectedID = value.modelID ?? "" }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        working = true
        error = nil
        Task { @MainActor in
            defer { working = false }
            do { try await action() }
            catch { self.error = error.localizedDescription }
        }
    }

    private func qrImage(_ value: String) -> UIImage? {
        guard !value.isEmpty else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(value.utf8)
        guard let code = filter.outputImage, let image = CIContext().createCGImage(code, from: code.extent) else { return nil }
        return UIImage(cgImage: image)
    }
}

/// Samples the ESPA process during a single native model invocation, including any deferred load.
/// The CPU time is summed across cores. Neither process metrics nor engine choice estimate GPU usage.
struct PhoneInferenceMeasurement {
    private let start = DispatchTime.now()
    private let cpuStart = Self.processCPUMilliseconds()

    func finish(engine: EngineKind) -> [String: JSONValue]? {
        let runtimeEngine: String
        switch engine {
        case .llamaCpp: runtimeEngine = "llama.cpp"
        case .mlx: runtimeEngine = "mlx"
        case .apple, .online: return nil
        }
        let elapsedMs = Int64((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
        var runtime = Self.memoryAndThermal()
        runtime["engine"] = .string(runtimeEngine)
        runtime["elapsedMs"] = .integer(elapsedMs)
        if let cpuStart, let cpuEnd = Self.processCPUMilliseconds(), cpuEnd >= cpuStart {
            runtime["cpuTimeMs"] = .integer(cpuEnd - cpuStart)
        }
        return runtime
    }

    fileprivate static func memoryAndThermal() -> [String: JSONValue] {
        var metrics: [String: JSONValue] = [:]
        if let footprint = Int64(exactly: MemoryProbe.residentBytes()), footprint > 0 {
            metrics["memoryFootprintBytes"] = .integer(footprint)
        }
        if let thermalState = Self.thermalName(ProcessInfo.processInfo.thermalState) {
            metrics["thermalState"] = .string(thermalState)
        }
        return metrics
    }

    fileprivate static func processCPUMilliseconds() -> Int64? {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }
        let seconds = Int64(usage.ru_utime.tv_sec) + Int64(usage.ru_stime.tv_sec)
        let microseconds = Int64(usage.ru_utime.tv_usec) + Int64(usage.ru_stime.tv_usec)
        return seconds * 1_000 + microseconds / 1_000
    }

    private static func thermalName(_ state: ProcessInfo.ThermalState) -> String? {
        switch state {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: nil
        }
    }
}

private struct PhoneCPUSample {
    private let time = DispatchTime.now().uptimeNanoseconds
    private let processMs = PhoneInferenceMeasurement.processCPUMilliseconds()

    func elapsedNanoseconds(since earlier: Self) -> UInt64 { time - earlier.time }

    func percent(since earlier: Self) -> Double? {
        let elapsed = elapsedNanoseconds(since: earlier)
        guard (500_000_000...10_000_000_000).contains(elapsed),
              let processMs, let previousMs = earlier.processMs, processMs >= previousMs
        else { return nil }
        // 100% represents a fully occupied CPU core. ESPA can use several cores.
        return Double(processMs - previousMs) * 100_000_000 / Double(elapsed)
    }
}

private final class NoInferenceRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct PhoneInferenceEnvelope: Decodable {
    let type: String
    let id: String?
    let request: PhoneInferenceRequest?
    let processMetrics: Bool?
}

private struct PhoneInferenceRequest: Decodable, Sendable {
    struct Tool: Decodable, Sendable {
        struct Function: Decodable, Sendable {
            let name: String
            let description: String?
            let parameters: JSONValue
        }
        let type: String
        let function: Function
    }
    struct Message: Decodable, Sendable {
        struct Call: Decodable, Sendable {
            struct Function: Decodable, Sendable {
                let name: String
                let arguments: String
            }
            let id: String
            let function: Function
        }
        let role: String
        let content: JSONValue?
        let tool_call_id: String?
        let tool_calls: [Call]?
    }
    let messages: [Message]
    let tools: [Tool]?
    let tool_choice: JSONValue?
    let max_tokens: Int?
    let max_completion_tokens: Int?
    let temperature: Double?
    let top_p: Double?

    func correctingToolSyntax(in messages: [ChatTurn], requiresTool: Bool) -> [ChatTurn] {
        let instruction = requiresTool
            ? "The previous function call was invalid. Emit a complete call for an available function, with its required parameters and closing markers."
            : "The previous function call was invalid. If you can answer without a function, answer in plain text. Otherwise emit a complete call for an available function, with its required parameters and closing markers."
        var messages = messages
        if let first = messages.first, first.role == .system {
            messages[0] = ChatTurn(role: .system, content: first.content + "\n\n" + instruction)
        } else {
            messages.insert(ChatTurn(role: .system, content: instruction), at: 0)
        }
        return messages
    }

    func compile(dialect: ToolDialect, context: Int, qwenXML: Bool) throws -> (
        messages: [ChatTurn], tools: [String: JSONValue], requiresTool: Bool, sampling: Sampling
    ) {
        guard !messages.isEmpty, (tools?.count ?? 0) <= 64
        else { throw InferenceError.invalidRequest }
        let requiredName: String?
        if case .object(let choice) = tool_choice, case .object(let fn) = choice["function"],
           case .string(let name) = fn["name"] { requiredName = name }
        else { requiredName = nil }
        let requiresTool = tool_choice == .string("required") || requiredName != nil
        let selected: [Tool] = tool_choice == .string("none")
            ? [] : (tools ?? []).filter { requiredName == nil || $0.function.name == requiredName }
        let functions: [LocalModelPromptRenderer.Function] = try selected.map { tool in
            guard tool.type == "function", isPhoneToolName(tool.function.name),
                  case .object = tool.function.parameters
            else { throw InferenceError.invalidRequest }
            return (tool.function.name, tool.function.description ?? "", tool.function.parameters)
        }
        let schemas = Dictionary(functions.map { ($0.name, $0.parameters) }, uniquingKeysWith: { first, _ in first })
        guard schemas.count == functions.count, !requiresTool || !schemas.isEmpty else {
            throw InferenceError.invalidRequest
        }

        var callNames: [String: String] = [:]
        var system: [String] = []
        var turns: [ChatTurn] = []
        for message in messages {
            let content = try Self.text(message.content)
            switch message.role {
            case "system", "developer":
                system.append(content)
            case "user":
                turns.append(ChatTurn(role: .user, content: content))
            case "assistant":
                var history = content
                for call in message.tool_calls ?? [] {
                    let name = call.function.name
                    let args = try JSONDecoder().decode(JSONValue.self, from: Data(call.function.arguments.utf8))
                    guard isPhoneToolName(name), case .object = args else { throw InferenceError.invalidRequest }
                    callNames[call.id] = name
                    if qwenXML, let framed = try PhoneQwenToolCalls.frame(name: name, arguments: args) {
                        if !history.isEmpty { history += "\n\n" }
                        history += framed
                    } else {
                        history += try LocalModelPromptRenderer.frameCall(name: name, arguments: args, dialect: dialect)
                    }
                }
                turns.append(ChatTurn(role: .assistant, content: history))
            case "tool":
                guard let id = message.tool_call_id, let name = callNames[id]
                else { throw InferenceError.invalidRequest }
                turns.append(ChatTurn(role: .user, content: dialect.frameResult(content, name: name)))
            default:
                throw InferenceError.invalidRequest
            }
        }
        if !functions.isEmpty {
            system.append(try LocalModelPromptRenderer.toolBlock(functions: functions, dialect: dialect,
                                                                 qwenXML: qwenXML))
        }
        if requiresTool { system.append("Call an available function now and wait for the result.") }
        if !system.isEmpty {
            turns.insert(ChatTurn(role: .system, content: system.joined(separator: "\n\n")), at: 0)
        }
        let maxTokens = min(context, max(1, max_completion_tokens ?? max_tokens ?? context))
        return (turns, schemas, requiresTool, Sampling(
            temperature: min(2, max(0, temperature ?? 0.2)), topP: min(1, max(0.01, top_p ?? 0.95)),
            maxTokens: maxTokens, thinking: false, contextTokenCap: context
        ))
    }

    private static func text(_ value: JSONValue?) throws -> String {
        switch value {
        case nil, .null: return ""
        case .string(let text): return text
        case .array(let parts):
            return try parts.map { part in
                guard case .object(let fields) = part, fields["type"] == .string("text"),
                      case .string(let text) = fields["text"]
                else { throw InferenceError.invalidRequest }
                return text
            }.joined(separator: "\n")
        default: throw InferenceError.invalidRequest
        }
    }

}

private enum InferenceError: String, Error {
    case invalidRequest = "invalid_request"
    case invalidToolCall = "invalid_tool_call"
    case modelUnavailable = "model_unavailable"
    case contextExceeded = "context_exceeded"
    case interrupted
    case inferenceFailed = "inference_failed"
    case busy

    var message: String {
        switch self {
        case .invalidRequest: "This iPhone could not read the model request."
        case .invalidToolCall: "The iPhone model returned an invalid tool call."
        case .modelUnavailable: "The selected iPhone model is unavailable."
        case .contextExceeded: "The request is too long for the selected iPhone model."
        case .interrupted: "iPhone inference was interrupted."
        case .inferenceFailed: "iPhone inference failed."
        case .busy: "iPhone model is busy."
        }
    }
}
#endif

private func isPhoneToolName(_ name: String) -> Bool {
    (1...64).contains(name.utf8.count) && name.utf8.allSatisfy {
        (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
    }
}

/// Qwen3.5's embedded template uses a function block with line-delimited parameter values.
/// Only the paired phone path opts into this format.
enum PhoneQwenToolCalls {
    private static let parameterClose = "</parameter>"
    private static let functionClose = "</function>"
    private static let reservedMarkers = ["<tool_call>", "</tool_call>", "<function=", functionClose,
                                          "<parameter=", parameterClose]

    static func frame(name: String, arguments: JSONValue) throws -> String? {
        guard isPhoneToolName(name), case .object(let fields) = arguments else { return nil }
        var lines = ["<tool_call>", "<function=\(name)>"]
        for key in fields.keys.sorted() {
            guard isPhoneToolName(key), let argument = fields[key] else { return nil }
            let value: String
            if case .string(let text) = argument { value = text }
            else { value = try CanonicalJSON(argument).string }
            guard !containsMarker(value) else { return nil }
            lines += ["<parameter=\(key)>", value, parameterClose]
        }
        lines += [functionClose, "</tool_call>"]
        return lines.joined(separator: "\n")
    }

    static func parse(_ body: String, schemas: [String: JSONValue]) -> ToolCall? {
        guard body.utf8.count <= 32 * 1_024 else { return nil }
        var rest = body[...]
        guard let name = readName("<function=", from: &rest),
              let root = schemas[name], case .object(let schema) = root,
              let document = try? JSONSchemaDocument(root: root)
        else { return nil }
        let properties: [String: JSONValue]
        if case .object(let declared) = schema["properties"] { properties = declared }
        else { properties = [:] }
        var arguments: [String: JSONValue] = [:]
        rest = rest.drop(while: \.isWhitespace)
        while !rest.hasPrefix(functionClose) {
            guard arguments.count < 64, let key = readName("<parameter=", from: &rest),
                  let property = properties[key], arguments[key] == nil,
                  let closing = rest.range(of: parameterClose)
            else { return nil }
            var raw = rest[..<closing.lowerBound]
            if raw.first?.isNewline == true { raw = raw.dropFirst() }
            if raw.last?.isNewline == true { raw = raw.dropLast() }
            let text = String(raw)
            guard !containsMarker(text) else { return nil }
            if case .object(let property) = property, property["type"] == .string("string") {
                arguments[key] = .string(text)
            } else {
                arguments[key] = (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .string(text)
            }
            rest = rest[closing.upperBound...].drop(while: \.isWhitespace)
        }
        guard rest.dropFirst(functionClose.count).allSatisfy(\.isWhitespace),
              (try? document.validates(instance: .object(arguments))) == true,
              let encoded = try? CanonicalJSON(.object(arguments))
        else { return nil }
        return ToolCall(name: name, argumentsJSON: encoded.string)
    }

    private static func readName(_ prefix: String, from rest: inout Substring) -> String? {
        guard rest.hasPrefix(prefix) else { return nil }
        let tail = rest.dropFirst(prefix.count)
        guard let end = tail.firstIndex(of: ">") else { return nil }
        let name = String(tail[..<end])
        guard isPhoneToolName(name) else { return nil }
        rest = tail[tail.index(after: end)...]
        return name
    }

    private static func containsMarker(_ value: String) -> Bool {
        reservedMarkers.contains { value.contains($0) }
    }
}
