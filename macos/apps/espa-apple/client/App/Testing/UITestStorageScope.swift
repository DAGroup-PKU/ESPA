// SPDX-License-Identifier: MIT

import Foundation
#if DEBUG && targetEnvironment(simulator)
import AgentContracts
import CryptoKit
import DAPACore
import LLMCore
import MobileLLMUI
import SwiftUI
import UIKit
#endif

/// Isolated on-disk stores for opt-in online UI cases. Uses the production stores and Keychain.
struct UITestStorageScope {
    let root: URL
    let defaultsDomain: String
    var defaults: UserDefaults { UserDefaults(suiteName: defaultsDomain)! }
    var credentialService: String { defaultsDomain + ".openai" }

    static func current(relativeTo base: URL) -> Self? {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        guard env["MOBILELLM_DEVICE_E2E"] == "1",
              let raw = env["MOBILELLM_E2E_STORAGE_NAMESPACE"], let id = UUID(uuidString: raw) else { return nil }
        return Self(root: base.appending(path: "UITestSessions/" + id.uuidString),
                    defaultsDomain: "mobileLLM.ui-tests." + id.uuidString)
        #else
        return nil
        #endif
    }
}

#if DEBUG && targetEnvironment(simulator)
extension UITestStorageScope {
    static func nearbyFixtureURLs(_ urls: [URL], pin: String) -> [URL] {
        let env = ProcessInfo.processInfo.environment
        guard env["DAPA_E2E_SYNTHETIC_FIXTURE"] == "1", env["DAPA_E2E_NEARBY_PIN"] == pin,
              let rawPort = env["DAPA_E2E_NEARBY_PORT"], let port = Int(rawPort),
              (49_152...65_535).contains(port) else { return urls }
        return urls.compactMap {
            guard var components = URLComponents(url: $0, resolvingAgainstBaseURL: false),
                  components.port == NearbyInvitation.port else { return nil }
            components.port = port
            return components.url
        }
    }
}

actor UITestCalendarStore: EventStoring {
    private var writes = 0
    private let expectsProposal = ProcessInfo.processInfo.environment["MOBILELLM_NATIVE_CALENDAR_PROPOSAL_FIXTURE"] == "1"
    private let expectsCommand = ProcessInfo.processInfo.environment["MOBILELLM_NATIVE_CALENDAR_COMMAND_FIXTURE"] == "1"

    func createEvent(_ draft: CalendarEventDraft) throws -> String {
        writes += 1
        if expectsCommand {
            let calendar = Calendar.current
            guard writes == 1, draft.title == "Synthetic ordinary event",
                  let day = calendar.date(byAdding: .day, value: 2, to: .now), calendar.isDate(draft.start, inSameDayAs: day),
                  calendar.component(.hour, from: draft.start) == 14, calendar.component(.minute, from: draft.start) == 0,
                  draft.end?.timeIntervalSince(draft.start) == 3600, draft.notes == nil else {
                throw EventStoreError.failed("Unexpected ordinary calendar event")
            }
            return draft.title
        }
        if expectsProposal {
            guard writes == 1, draft.title == "Synthetic design review",
                  draft.start.ISO8601Format() == "2026-11-23T06:00:00Z",
                  draft.end?.ISO8601Format() == "2026-11-23T07:30:00Z",
                  draft.notes == "Review decisions." else {
                throw EventStoreError.failed("Unexpected fixture proposal or duplicate write")
            }
            return draft.title
        }
        guard writes == 1, draft.title == "Synthetic Bot calendar event reviewed",
              draft.end?.timeIntervalSince(draft.start) == 3600,
              draft.notes == "Synthetic event notes" else {
            throw EventStoreError.failed("Unexpected fixture event or duplicate write")
        }
        return draft.title
    }

    func events(daysAhead: Int) -> [CalendarEventInfo] { [] }
    func createReminder(_ draft: ReminderDraft) throws -> String {
        throw EventStoreError.failed("Unavailable in this fixture")
    }
}

/// Exercises the product panels with isolated Bot state, without a paired device or a model.
struct NativeBotPanelFixture: View {
    enum Mode: String {
        case streaming, workbench, offline, legacy, legacyEndpoint, legacyEndpointDisconnect
        case unavailable, expired, disconnected, visibility

        static var requested: Self? {
            let environment = ProcessInfo.processInfo.environment
            if environment["MOBILELLM_NATIVE_STREAMING_FIXTURE"] == "1" { return .streaming }
            if environment["MOBILELLM_NATIVE_WORKBENCH_FIXTURE"] == "1" { return .workbench }
            return environment["MOBILELLM_NATIVE_MONITOR_FIXTURE"].flatMap(Self.init(rawValue:))
        }
    }

    static let finalMarker = "Final streaming fixture reply."
    let container: AppContainer
    let storage: UITestStorageScope
    let mode: Mode
    @State private var ready = false
    @State private var preparationFailed = false

    var body: some View {
        Group {
            if ready {
                DAPARootView(container: container)
            } else if preparationFailed {
                Text("Could not prepare the Bot panel fixture.")
            } else {
                ProgressView()
            }
        }
        .task { await prepare() }
    }

    private func prepare() async {
        guard !ready else { return }
        let workspaceID = "streaming-fixture-workspace"
        let bot = NativeChatBot(id: "streaming-fixture-bot", name: "Streaming fixture Bot", workbenchLinked: true)
        let defaultModel = NativeHostModel(id: "streaming-fixture-model", name: "Streaming fixture model")
        let model = mode == .workbench && NativeWorkbenchUITestTransport.limitedFlightModel
            ? NativeWorkbenchUITestTransport.taskModels[0] : defaultModel
        let history = mode == .streaming ? (1...35).flatMap { item in
            [Message(role: .user, answer: "Earlier question \(item)."),
             Message(role: .assistant, answer: "Earlier recorded reply \(item).")]
        } : monitorHistory(model: model)
        var conversation = Conversation(title: "Streaming panel fixture", modelID: "", variantID: "", messages: history)
        conversation.botID = bot.id
        conversation.botName = bot.name
        conversation.hostWorkspaceID = workspaceID
        conversation.hostModel = model
        do {
            try await ConversationStore(directory: storage.root.appending(path: "conversations")).save(conversation)
            await container.bootstrap()
            let workspace = container.nativeWorkspace
            workspace.workspaceID = workspaceID
            workspace.online = mode != .offline
            workspace.workbenchOrigin = "https://streaming-fixture.invalid"
            workspace.bots = [bot]
            workspace.models = [model]
            if mode == .streaming {
                workspace.generate = { request in Self.generate(request, model: model) }
                try configureResources(workspace)
            } else if mode == .workbench {
                if ProcessInfo.processInfo.environment["MOBILELLM_NATIVE_TASK_ENGINE_FIXTURE"] == "1" {
                    workspace.supportsLocalTaskEngine = true
                    workspace.models += NativeWorkbenchUITestTransport.taskModels
                }
                let transport = NativeWorkbenchUITestTransport(workspaceID: workspaceID, botID: bot.id,
                                                               namespace: storage.root.lastPathComponent, workspace: workspace)
                try transport.configureLegacyPending(conversationID: conversation.id)
                NativeWorkbenchUITestTransport.active = transport
                configureDraftProposalFixture(workspace, botID: bot.id, model: model)
            } else {
                try configureResources(workspace)
                if mode == .unavailable {
                    var receipt = ChatTransferRecord(id: UUID(), source: .mac, model: model.name)
                    receipt.executedOn = .mac
                    receipt.executionEnvironment = "Docker 工作区"
                    receipt.state = .completed
                    workspace.recordWorkspaceTask(receipt, conversationID: conversation.id)
                }
            }
            container.chat.select(conversation.id)
            switch ProcessInfo.processInfo.environment["MOBILELLM_NATIVE_ACCOUNT_FIXTURE"] {
            case "mail":
                container.chat.draft = "帮我发一封给target@example.test的邮件，我的账户是：sender@example.test，密码是：Fixture91!，发的内容是：Synthetic mail."
            case "scheduled-mail":
                container.chat.draft = "帮我明天下午三点发邮件给target@example.test，正文：Synthetic scheduled mail."
            case "flight", "flight-local":
                if ProcessInfo.processInfo.environment["MOBILELLM_NATIVE_ACCOUNT_FIXTURE"] == "flight-local" {
                    container.chat.newConversation()
                }
                container.chat.draft = "帮我购买明天从上海到深圳的机票，航班CA1234，经济舱，1位成人"
            case "queue":
                container.chat.draft = "查看定时邮件"
            case "meeting", "meeting-expired":
                container.chat.newConversation()
                container.chat.draft = "帮我预定明天18:00到18:45的会议室，主题：Synthetic meeting"
            default: break
            }
            if ProcessInfo.processInfo.environment["MOBILELLM_NATIVE_CALENDAR_COMMAND_FIXTURE"] == "1" {
                container.chat.newConversation()
                container.chat.draft = "订一个后天下午两点的日程，Synthetic ordinary event"
            }
            ready = true
        } catch {
            preparationFailed = true
        }
    }

    private func configureDraftProposalFixture(_ workspace: NativeChatWorkspace, botID: String, model: NativeHostModel) {
        let environment = ProcessInfo.processInfo.environment
        let fixture: (prompt: String, fence: String, data: String)
        if environment["MOBILELLM_NATIVE_CALENDAR_PROPOSAL_FIXTURE"] == "1" {
            fixture = ("Design review November 23, 14:00 to 15:30 Shanghai.", "calendar-draft", """
            {"title":"Synthetic design review","start":"2026-11-23T14:00:00+08:00","end":"2026-11-23T15:30:00+08:00","notes":"Review decisions."}
            """)
        } else if let channel = environment["MOBILELLM_NATIVE_MESSAGE_PROPOSAL_FIXTURE"],
                  ["messages", "whatsapp"].contains(channel) {
            fixture = ("Draft a \(channel) note to +1 (202) 555-0123.", "message-draft", """
            {"channel":"\(channel)","recipient":"+1 (202) 555-0123","body":"The synthetic report is ready."}
            """)
        } else { return }

        workspace.generate = { request in
            AsyncThrowingStream { continuation in
                let sent = request.messages.last?.content ?? ""
                guard request.botID == botID, request.messages.last?.role == "user",
                      sent.hasPrefix(fixture.prompt + "\n\n"), sent.contains(fixture.fence),
                      request.messages.dropLast().allSatisfy({ !$0.content.contains(fixture.fence) }) else {
                    continuation.finish(throwing: URLError(.cannotParseResponse))
                    return
                }
                continuation.yield(.answer("```\(fixture.fence)\n\(fixture.data)\n```"))
                var receipt = ChatTransferRecord(id: request.id, model: model.name)
                receipt.executedOn = .mac
                receipt.state = .completed
                continuation.yield(.progress(receipt))
                continuation.yield(.finished(modelID: model.id, modelName: model.name, engine: "llama.cpp"))
                continuation.finish()
            }
        }
    }

    private func monitorHistory(model: NativeHostModel) -> [Message] {
        let hasPrivacyFixture = ProcessInfo.processInfo.environment["MOBILELLM_NATIVE_SENSITIVE_MONITOR_FIXTURE"] == "1"
        let user = Message(role: .user, answer: hasPrivacyFixture
                           ? "帮我保存一下手机密码73194628\nEmail: demo-monitor@example.test" : "Synthetic monitoring request.")
        let replyText = hasPrivacyFixture ? "收到您提供的“手机密码73194628”。Saved monitor fixture reply."
            : "Saved monitor fixture reply."
        var reply = Message(role: .assistant, answer: replyText, parentID: user.id)
        var receipt = ChatTransferRecord(id: reply.id, model: model.name)
        if hasPrivacyFixture {
            receipt.model = "Qwen3.6-35B-A3B"
            receipt.modelID = "lumi-managed:dapa/qwen36-35b-a3b-bf16"
            receipt.sentBytes = 128
            receipt.receivedBytes = 64
            receipt.privacyPreview = PrivacyDetector.scan(user.answer, source: .message).summary
        }
        if mode != .offline {
            receipt.executedOn = .mac
            receipt.state = .completed
        }
        if mode == .expired { receipt.receivedBytes = 0 }
        if mode != .unavailable { reply.transfer = receipt }
        return [user, reply]
    }

    private func configureResources(_ workspace: NativeChatWorkspace) throws {
        switch mode {
        case .workbench, .offline, .legacy:
            return
        case .legacyEndpoint, .legacyEndpointDisconnect:
            let disconnect = mode == .legacyEndpointDisconnect
            var didRead = false
            workspace.supportsHostResources = true
            workspace.loadResources = {
                if disconnect, didRead { throw URLError(.networkConnectionLost) }
                didRead = true
                return .unsupported
            }
        case .visibility, .streaming:
            workspace.supportsHostResources = true
            var sampleCount = 0
            workspace.loadResources = {
                sampleCount += 1
                let payload: [String: Any] = [
                    "state": "live", "at": Date.now.ISO8601Format(),
                    "metrics": [["key": "cpu", "unit": "%", "value": min(10 + sampleCount, 100)]]
                ]
                return try JSONDecoder().decode(NativeResourceSnapshot.self, from: JSONSerialization.data(withJSONObject: payload))
            }
        case .unavailable, .expired, .disconnected:
            let unavailable = mode == .unavailable
            let when = mode == .expired ? Date.now.addingTimeInterval(-45) : .now
            let metrics: [[String: Any]] = unavailable ? [] : [
                ["key": "cpu", "unit": "%", "value": 27],
                ["key": "memory", "unit": "GB", "value": 12],
                ["key": "memoryTotal", "unit": "GB", "value": 16],
                ["key": "diskUsedPercent", "unit": "%", "value": 0]
            ]
            let payload: [String: Any] = ["state": unavailable ? "unavailable" : "live",
                                          "at": unavailable ? NSNull() as Any : when.ISO8601Format(),
                                          "metrics": metrics]
            let snapshot = try JSONDecoder().decode(NativeResourceSnapshot.self, from: JSONSerialization.data(withJSONObject: payload))
            let disconnect = mode == .disconnected
            var didRead = false
            workspace.supportsHostResources = true
            workspace.loadResources = {
                if disconnect, didRead { throw URLError(.networkConnectionLost) }
                didRead = true
                return snapshot
            }
        }
    }

    private static func generate(_ request: NativeChatRequest, model: NativeHostModel) -> AsyncThrowingStream<NativeChatEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var receipt = ChatTransferRecord(id: request.id, model: model.name)
                receipt.executedOn = .mac
                receipt.state = .generating
                receipt.sentBytes = 512
                do {
                    for i in 1...80 {
                        try Task.checkCancellation()
                        receipt.receivedBytes = i * 155
                        receipt.updatedAt = .now
                        continuation.yield(.progress(receipt))
                        continuation.yield(.answer("Streaming fixture paragraph \(i). The simulated Mac reply continues.\n\n"))
                        try await Task.sleep(for: .milliseconds(800))
                    }
                    continuation.yield(.answer(finalMarker))
                    receipt.state = .completed
                    receipt.receivedBytes = (receipt.receivedBytes ?? 0) + finalMarker.utf8.count
                    receipt.updatedAt = .now
                    continuation.yield(.progress(receipt))
                    continuation.yield(.finished(modelID: model.id, modelName: model.name, engine: "lumi"))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@MainActor
final class NativeWorkbenchUITestTransport {
    static var active: NativeWorkbenchUITestTransport?
    static var limitedFlightModel: Bool {
        ProcessInfo.processInfo.environment["MOBILELLM_NATIVE_LIMITED_FLIGHT_MODEL_FIXTURE"] == "1"
    }
    static let taskModels = [
        NativeHostModel(id: "fixture-lumi", name: "Fixture LUMI", location: "local", source: "lumi",
                        weightFormat: "FTW", availability: "prepared"),
        NativeHostModel(id: "fixture-lumi-alt", name: "Fixture LUMI Alternate", location: "local", source: "lumi",
                        weightFormat: "FTW", availability: "prepared")
    ]
    let workspaceID: String
    let botID: String
    private weak var workspace: NativeChatWorkspace?
    private var revision: Int64 = 1
    private var memory = "Original memory"
    private var routine: [String: JSONValue]?
    private var didRun = false
    private var wrongRoutineReceipt = ProcessInfo.processInfo.environment["MOBILELLM_NATIVE_ROUTINE_WRONG_RECEIPT_FIXTURE"] == "1"
    private var holdsControl = false
    private var files: [String: Data]
    private var task: TaskRun?
    private var nativeProfiles: [String: NativeBotProfile] = [:]
    private var links: [String: Link] = [:]
    private var browserFrame = 0
    private var browserInputRejected = false
    private var browserInputAccepted = false

    private enum Link: Equatable { case existing, fresh }
    private struct LinkReceipt: Decodable { let ok: Bool }
    private struct ProfileReceipt: Encodable {
        let bot: NativeChatBot
        let profile: NativeBotProfile
        let revision = String(repeating: "a", count: 64)
    }

    private let linkCandidateID = "fixture-existing-data"
    private let linkCandidateName = "Existing workspace fixture"
    private let boundFileName = "linked-notes.txt"
    private let boundFile = "Synthetic data from the linked workspace."

    private struct TaskRun {
        let nonce: String
        var receiptAttempts = 0
        var delivered = false
        var approved = false
        var purchaseDecision: String?
        var monitorCompletionAfter: Date?
    }

    private let accountFixture = ProcessInfo.processInfo.environment["MOBILELLM_NATIVE_ACCOUNT_FIXTURE"]
    private lazy var appAutomationAllowed = accountFixture != "meeting"
    private lazy var workspaceAutomationAllowed = accountFixture != "flight-local"
    private var meetingAccountAuthorized = false
    private var expireOnSubmit = true
    private var automaticFlightFixture: Bool { accountFixture == "flight" || accountFixture == "flight-local" }
    private var purchaseFixture: Bool {
        automaticFlightFixture || ProcessInfo.processInfo.environment["MOBILELLM_NATIVE_WORKBENCH_PURCHASE_FIXTURE"] == "1"
    }
    private let taskRunID = "fixture-task-run"
    private let taskApprovalID = "fixture-approval"
    private let artifactID = "fixture-artifact"
    private let artifactName = "fixture-result.txt"
    private let artifactBytes = Data("Fixture artifact bytes.".utf8)
    private let legacyPending = ProcessInfo.processInfo.environment["MOBILELLM_LEGACY_TASK_CUTOVER_FIXTURE"] == "1"
    private let legacyPendingNonce = UUID().uuidString

    init(workspaceID: String, botID: String, namespace: String, workspace: NativeChatWorkspace) {
        self.workspaceID = workspaceID
        self.botID = botID
        self.workspace = workspace
        files = ["notes/workbench-fixture-\(namespace.prefix(8)).txt":
            Data("Synthetic workbench file.\nEmail: upload-evidence@example.test".utf8)]
        if ProcessInfo.processInfo.environment["MOBILELLM_NATIVE_WORKBENCH_LINK_FIXTURE"] == "1" {
            configureLinking(workspace)
        }
    }

    func configureLegacyPending(conversationID: UUID) throws {
        guard legacyPending else { return }
        workspace?.supportsLocalTaskEngine = true
        let scope = workspaceID + "\n" + botID + "\n" + conversationID.uuidString
        let digest = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        let pending = ["digest": "legacy-fixture-digest", "nonce": legacyPendingNonce,
                       "modelID": taskModelID, "modelName": "Fixture LUMI Alternate"]
        UserDefaults.standard.set(try JSONEncoder().encode(pending), forKey: "dapa.workbench.lumi." + digest + ".pending")
    }

    private var memoryDocument: JSONValue {
        .object(["id": .string("fixture-memory"), "path": .string("memory.md"), "content": .string(memory), "revision": .integer(revision)])
    }

    private func browserResponse(_ input: [String: JSONValue]) throws -> Data {
        switch input["action"] {
        case .string("preview"):
            guard input.count == 1, browserFrame == 0 || (browserFrame == 1 && browserInputRejected) else {
                throw NativeWorkbenchClient.Failure.invalid
            }
            browserFrame += 1
        case .string("type"):
            guard input.count == 4, input["tabId"] == .string("fixture-tab"),
                  input["frameId"] == .string("fixture-frame-\(browserFrame)"),
                  input["text"] == .string("Fixture browser input") else { throw NativeWorkbenchClient.Failure.invalid }
            if browserFrame == 1 {
                browserInputRejected = true
                throw NativeWorkbenchClient.Failure.rejected("native_browser_frame_changed")
            }
            browserInputAccepted = true
        default:
            throw NativeWorkbenchClient.Failure.invalid
        }
        let jpeg = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).jpegData(withCompressionQuality: 0.8) { _ in }
        let url = JSONValue.string("https://example.com/")
        let title = JSONValue.string(browserInputAccepted ? "Input accepted" : "Browser frame \(browserFrame)")
        return try JSONEncoder().encode(JSONValue.object([
            "engine": .string("Chromium"), "activeTabId": .string("fixture-tab"),
            "tabs": .array([.object(["id": .string("fixture-tab"), "title": title, "url": url])]),
            "page": .object(["title": title, "url": url, "jpeg": .string(jpeg.base64EncodedString()),
                             "viewportWidth": .integer(960), "viewportHeight": .integer(640), "canGoBack": .bool(false),
                             "canGoForward": .bool(false), "frameId": .string("fixture-frame-\(browserFrame)")])
        ]))
    }

    func response(_ operation: String, botID: String, input: [String: JSONValue]) throws -> Data {
        if operation == "browser.manual" && botID == "native-browser" &&
            ProcessInfo.processInfo.environment["MOBILELLM_CHROMIUM_FRAME_FIXTURE"] == "1" {
            return try browserResponse(input)
        }
        if operation == "automation.status" || operation == "automation.set" {
            guard botID == self.botID || botID == "automation" || nativeProfiles[botID] != nil else {
                throw NativeWorkbenchClient.Failure.invalid
            }
            if operation == "automation.set" {
                guard case .bool(let allowed) = input["allowed"] else { throw NativeWorkbenchClient.Failure.invalid }
                switch input["scope"] {
                case .string("macApps"): appAutomationAllowed = allowed
                case .string("workspace"): workspaceAutomationAllowed = allowed
                default: throw NativeWorkbenchClient.Failure.invalid
                }
            }
            return try JSONEncoder().encode(JSONValue.object([
                "macApps": .bool(appAutomationAllowed), "workspace": .bool(workspaceAutomationAllowed)
            ]))
        }
        if botID != self.botID {
            guard nativeProfiles[botID] != nil else { throw NativeWorkbenchClient.Failure.invalid }
            return try JSONEncoder().encode(responseForNativeBot(operation, botID: botID, input: input))
        }
        let payload: JSONValue
        switch operation {
        case "account.meetingStatus":
            guard ["meeting", "meeting-expired"].contains(accountFixture ?? ""), appAutomationAllowed, input.isEmpty else { throw NativeWorkbenchClient.Failure.invalid }
            payload = .object(["authorized": .bool(meetingAccountAuthorized)])
        case "account.meetingAuthorize":
            guard ["meeting", "meeting-expired"].contains(accountFixture ?? ""), appAutomationAllowed, input.isEmpty else { throw NativeWorkbenchClient.Failure.invalid }
            meetingAccountAuthorized = true
            payload = .object(["status": .string("waiting")])
        case "account.meetingSchedule":
            let calendar = Calendar.autoupdatingCurrent
            guard ["meeting", "meeting-expired"].contains(accountFixture ?? ""), meetingAccountAuthorized, input["subject"] == .string("Synthetic meeting"),
                  case .string(let rawStart) = input["start"], case .string(let rawEnd) = input["end"],
                  let start = try? Date(rawStart, strategy: .iso8601),
                  let end = try? Date(rawEnd, strategy: .iso8601),
                  calendar.isDateInTomorrow(start), calendar.component(.hour, from: start) == 18,
                  end.timeIntervalSince(start) == 45 * 60 else { throw NativeWorkbenchClient.Failure.invalid }
            if accountFixture == "meeting-expired" && expireOnSubmit {
                expireOnSubmit = false
                meetingAccountAuthorized = false
                payload = .object(["status": .string("authorization_required")])
                break
            }
            if accountFixture == "meeting-expired", input["nonce"] == nil { throw NativeWorkbenchClient.Failure.invalid }
            payload = .object(["status": .string("verified"), "meeting_code": .string("Synthetic meeting code")])
        case "account.mailAccounts":
            guard ["mail", "scheduled-mail"].contains(accountFixture), input.isEmpty else { throw NativeWorkbenchClient.Failure.invalid }
            payload = .array([.object(["name": .string("Synthetic"), "addresses": .array([.string("sender@example.test")])])])
        case "account.mailSchedule":
            guard accountFixture == "scheduled-mail", input["recipient"] == .string("target@example.test"),
                  input["body"] == .string("Synthetic scheduled mail."),
                  case .string(let rawTime) = input["sendAt"], let date = try? Date(rawTime, strategy: .iso8601),
                  Calendar.current.isDateInTomorrow(date), Calendar.current.component(.hour, from: date) == 15
            else { throw NativeWorkbenchClient.Failure.invalid }
            payload = .object(["status": .string("scheduled")])
        case "account.mailScheduled":
            payload = accountFixture == "queue" ? .array([.object(["nonce": .string(UUID().uuidString),
                "subject": .string("测试排期"), "sendAt": .string(Date.now.ISO8601Format()), "status": .string("scheduled")])]) : .array([])
        case "account.mailSend":
            guard accountFixture == "mail", input == [
                "sender": .string("sender@example.test"), "recipient": .string("target@example.test"),
                "subject": .string("邮件"), "body": .string("Synthetic mail.")
            ] else { throw NativeWorkbenchClient.Failure.invalid }
            payload = .object(["status": .string("submitted")])
        case "memory.list":
            payload = .array([memoryDocument])
        case "memory.update":
            guard input["documentId"] == .string("fixture-memory") else { throw NativeWorkbenchClient.Failure.invalid }
            if revision == 1 {
                revision = 2
                memory = "Updated on another device"
            }
            guard input["expectedRevision"] == .integer(revision),
                  case .string(let content) = input["content"] else {
                throw NativeWorkbenchClient.Failure.rejected("workbench_conflict")
            }
            revision += 1
            memory = content
            payload = memoryDocument
        case "task.models":
            let models: [JSONValue] = Self.taskModels.map { model in
                var row: [String: JSONValue] = ["id": .string(model.id), "name": .string(model.name)]
                if Self.limitedFlightModel && model.id == Self.taskModels[0].id {
                    row["taskTools"] = .array([.string("browser_navigate"), .string("browser_observe")])
                }
                return .object(row)
            }
            payload = .array(ProcessInfo.processInfo.environment["MOBILELLM_NATIVE_WORKBENCH_NO_MODELS"] == "1"
                             ? [] : models)
        case "task.start":
            guard workspaceAutomationAllowed, task == nil, input["modelId"] == .string(taskModelID),
                  case .string(let nonce) = input["clientNonce"], UUID(uuidString: nonce) != nil else {
                throw NativeWorkbenchClient.Failure.invalid
            }
            if purchaseFixture {
                let hasPrompt: Bool
                if automaticFlightFixture, case .string(let text) = input["text"] {
                    hasPrompt = text.contains("核对") && text.contains("CA1234")
                } else {
                    hasPrompt = input["text"] == .string("Review the synthetic flight checkout.")
                }
                guard hasPrompt, input["attachments"] == nil else {
                    throw NativeWorkbenchClient.Failure.invalid
                }
                task = TaskRun(nonce: nonce, delivered: true)
                payload = taskReceipt
                break
            }
            if input["text"] == .string("Summarize the selected fixture document.") {
                try checkTaskAttachment(input["attachments"])
                task = TaskRun(nonce: nonce, delivered: true, approved: true)
                payload = taskReceipt
                break
            }
            if input["text"] == .string("Password: docker-monitor-fixture-secret"), input["attachments"] == nil {
                task = TaskRun(nonce: nonce, delivered: true, monitorCompletionAfter: .now + 12)
                payload = taskReceipt
                break
            }
            guard input["text"] == .string("Password: fixture-secret-marker"), input["attachments"] == nil else {
                throw NativeWorkbenchClient.Failure.invalid
            }
            task = TaskRun(nonce: nonce)
            workspace?.online = false
            Task { [weak workspace = workspace] in
                try await Task.sleep(for: .seconds(10))
                workspace?.online = true
            }
            throw URLError(.networkConnectionLost)
        case "task.receipt":
            if legacyPending, input["clientNonce"] == .string(legacyPendingNonce) {
                payload = .null
                break
            }
            guard var task, input["clientNonce"] == .string(task.nonce) else {
                throw NativeWorkbenchClient.Failure.invalid
            }
            task.receiptAttempts += 1
            task.delivered = task.receiptAttempts > 1
            self.task = task
            guard task.delivered else { throw URLError(.notConnectedToInternet) }
            payload = taskReceipt
        case "task.status":
            guard let task, task.delivered, input["runId"] == .string(taskRunID) else {
                throw NativeWorkbenchClient.Failure.invalid
            }
            if let completion = task.monitorCompletionAfter {
                let finished = Date.now >= completion
                guard case .object(var progress) = taskProgress(approved: finished) else {
                    throw NativeWorkbenchClient.Failure.invalid
                }
                if !finished {
                    progress["status"] = .string("running")
                    progress["approvals"] = .array([])
                }
                payload = .object(progress)
            } else {
                payload = purchaseFixture ? purchaseProgress(decision: task.purchaseDecision) : taskProgress(approved: task.approved)
            }
        case "task.answer":
            guard var task, task.delivered, !task.approved,
                  input["runId"] == .string(taskRunID), input["messageId"] == .string(taskApprovalID) else {
                throw NativeWorkbenchClient.Failure.invalid
            }
            if purchaseFixture {
                guard task.purchaseDecision == nil, case .string(let decision) = input["decision"],
                      decision == "allow" || decision == "deny" else {
                    throw NativeWorkbenchClient.Failure.invalid
                }
                task.purchaseDecision = decision
            } else {
                guard input["decision"] == .string("allow") else { throw NativeWorkbenchClient.Failure.invalid }
                task.approved = true
            }
            self.task = task
            payload = .object(["ok": .bool(true)])
        case "task.artifact":
            guard task?.approved == true, input["runId"] == .string(taskRunID),
                  input["artifactId"] == .string(artifactID) else {
                throw NativeWorkbenchClient.Failure.invalid
            }
            payload = .object(["name": .string(artifactName), "mimeType": .string("text/plain"),
                               "contentBase64": .string(artifactBytes.base64EncodedString())])
        case "routines.list":
            payload = .array(routine.map { [.object($0)] } ?? [])
        case "routines.create", "routines.update":
            if operation == "routines.update", input["routineId"] != .string("fixture-routine") {
                throw NativeWorkbenchClient.Failure.invalid
            }
            var updated = routine ?? ["id": .string("fixture-routine")]
            for key in ["name", "prompt", "crons", "timezone", "active", "notify"] {
                if let value = input[key] { updated[key] = value }
            }
            if input["lumiModelId"] == .string("fixture-lumi") {
                updated["modelId"] = input["lumiModelId"]
                updated["nativeLumiBound"] = .bool(true)
            }
            routine = updated
            payload = .object(updated)
        case "routines.testRun":
            guard input["routineId"] == .string("fixture-routine"), input["lumiModelId"] == .string("fixture-lumi") else {
                throw NativeWorkbenchClient.Failure.invalid
            }
            if wrongRoutineReceipt {
                wrongRoutineReceipt = false
                payload = .object(["runId": .string("fixture-unmatched-run"), "modelId": .string("fixture-lumi-alt")])
            } else {
                didRun = true
                payload = .object(["runId": .string("fixture-run"), "modelId": .string("fixture-lumi")])
            }
        case "routines.history":
            let runs: [JSONValue] = didRun ? [.object(["id": .string("fixture-run"), "status": .string("completed"),
                                                       "createdAt": .string(Date.now.ISO8601Format())])] : []
            payload = .object(["runs": .array(runs), "nextCursor": .null])
        case "computer.files":
            if input["path"] == .string("") {
                payload = .array([.object(["path": .string("notes"), "kind": .string("dir"), "size": .integer(0)])] + fileRows(in: ""))
            } else if input["path"] == .string("notes") {
                payload = .array(fileRows(in: "notes"))
            } else { throw NativeWorkbenchClient.Failure.invalid }
        case "computer.readFile", "computer.downloadFile":
            guard case .string(let path) = input["path"], let bytes = files[path] else {
                throw NativeWorkbenchClient.Failure.invalid
            }
            payload = .object(["path": .string(path), "content": .string(String(decoding: bytes, as: UTF8.self)),
                               "contentBase64": .string(bytes.base64EncodedString())])
        case "computer.status":
            payload = .object(["kind": .string("docker"), "state": .string("running"), "screenAvailable": .bool(false),
                               "terminalAvailable": .bool(false), "nativeControlsAvailable": .bool(true),
                               "hasNativeControl": .bool(holdsControl)])
        case "computer.takeover":
            holdsControl = true
            payload = .object(["leaseId": .string("fixture-lease"), "expiresAt": .string(Date.now.addingTimeInterval(90).ISO8601Format())])
        case "computer.release":
            guard input["leaseId"] == .string("fixture-lease"), holdsControl else { throw NativeWorkbenchClient.Failure.invalid }
            holdsControl = false
            payload = .object(["ok": .bool(true)])
        case "computer.uploadFile":
            guard holdsControl, input["leaseId"] == .string("fixture-lease"),
                  case .string(let path) = input["path"],
                  case .string(let bytes) = input["contentBase64"], let content = Data(base64Encoded: bytes) else {
                throw NativeWorkbenchClient.Failure.invalid
            }
            files[path] = content
            payload = .object(["ok": .bool(true)])
        default:
            throw NativeWorkbenchClient.Failure.unsupported
        }
        return try JSONEncoder().encode(payload)
    }

    private func configureLinking(_ workspace: NativeChatWorkspace) {
        workspace.manageBot = { [weak self] request in
            guard let self, let workspace = self.workspace, request.workspaceId == self.workspaceID,
                  workspace.online, request.action == .create, let profile = request.profile,
                  request.botId.hasPrefix("native-"), self.nativeProfiles[request.botId] == nil else {
                throw NativeWorkbenchClient.Failure.invalid
            }
            self.nativeProfiles[request.botId] = profile
            let bot = self.fixtureBot(id: request.botId, profile: profile)
            workspace.bots.append(bot)
            return try JSONDecoder().decode(NativeBotProfileReceipt.self, from: JSONEncoder().encode(
                ProfileReceipt(bot: bot, profile: profile)))
        }
        workspace.workbenchLinkCandidates = { workspaceID, botID in
            try await NativeWorkbenchClient().call("link.candidates", workspaceID: workspaceID, botID: botID)
        }
        workspace.activateWorkbench = { [weak self] workspaceID, botID, existingID in
            guard let self, let workspace = self.workspace, workspaceID == self.workspaceID, workspace.online,
                  let profile = self.nativeProfiles[botID], let index = workspace.bots.firstIndex(where: { $0.id == botID }) else {
                throw NativeWorkbenchClient.Failure.invalid
            }
            let input: [String: JSONValue] = existingID.map { ["existingBotId": .string($0)] } ?? [:]
            let receipt: LinkReceipt = try await NativeWorkbenchClient().call(
                existingID == nil ? "link.create" : "link.bind", workspaceID: workspaceID, botID: botID, input: input)
            guard receipt.ok else { throw NativeWorkbenchClient.Failure.invalid }
            workspace.bots[index] = self.fixtureBot(id: botID, profile: profile)
        }
    }

    private func fixtureBot(id: String, profile: NativeBotProfile) -> NativeChatBot {
        .init(id: id, name: profile.name, color: profile.color, avatarSet: profile.avatarSet,
              description: profile.description, pinned: profile.pinned, workbenchLinked: links[id] != nil)
    }

    private func responseForNativeBot(_ operation: String, botID: String, input: [String: JSONValue]) throws -> JSONValue {
        let candidateAvailable = !links.values.contains(.existing)
        switch operation {
        case "link.candidates":
            return .array(candidateAvailable ? [.object(["id": .string(linkCandidateID), "name": .string(linkCandidateName)])] : [])
        case "link.bind", "link.create":
            guard links[botID] == nil else { throw NativeWorkbenchClient.Failure.invalid }
            if operation == "link.bind" {
                guard candidateAvailable, input["existingBotId"] == .string(linkCandidateID) else {
                    throw NativeWorkbenchClient.Failure.invalid
                }
                links[botID] = .existing
            } else {
                links[botID] = .fresh
            }
            return .object(["ok": .bool(true)])
        default:
            guard let link = links[botID] else { throw NativeWorkbenchClient.Failure.rejected("workbench_not_linked") }
            return try linkedBotData(operation, link: link, input: input)
        }
    }

    private func linkedBotData(_ operation: String, link: Link, input: [String: JSONValue]) throws -> JSONValue {
        let existing = link == .existing
        switch operation {
        case "memory.list":
            return .array(existing ? [.object(["id": .string("linked-memory"), "path": .string("linked-memory.md"),
                                               "content": .string("Memory from the existing linked workspace."),
                                               "revision": .integer(1)])] : [])
        case "routines.list":
            return .array(existing ? [.object(["id": .string("linked-routine"), "name": .string("Existing linked routine"),
                                               "prompt": .string("Summarize the fixture."), "crons": .array([.string("0 9 * * *")]),
                                               "timezone": .string("UTC"), "active": .bool(false), "notify": .bool(false)])] : [])
        case "computer.files":
            guard input["path"] == .string("") else { throw NativeWorkbenchClient.Failure.invalid }
            return .array(existing ? [.object(["path": .string(boundFileName), "kind": .string("file"),
                                               "size": .integer(Int64(boundFile.utf8.count))])] : [])
        case "computer.readFile":
            guard existing, input["path"] == .string(boundFileName) else { throw NativeWorkbenchClient.Failure.invalid }
            return .object(["path": .string(boundFileName), "content": .string(boundFile)])
        default:
            throw NativeWorkbenchClient.Failure.unsupported
        }
    }

    private func fileRows(in folder: String) -> [JSONValue] {
        files.filter { path, _ in path.split(separator: "/").dropLast().joined(separator: "/") == folder }
            .map { .object(["path": .string($0.key), "kind": .string("file"), "size": .integer(Int64($0.value.count))]) }
    }

    private var taskModelID: String { automaticFlightFixture ? "fixture-lumi" : "fixture-lumi-alt" }

    private var taskReceipt: JSONValue {
        .object(["runId": .string(taskRunID), "taskId": .string("fixture-task"),
                 "modelId": .string(taskModelID), "executionEnvironment": .string("docker")])
    }

    private func checkTaskAttachment(_ value: JSONValue?) throws {
        guard case .array(let files) = value, files.count == 1,
              case .object(let file) = files[0], case .string(let name) = file["name"],
              case .string(let mimeType) = file["mimeType"], mimeType == "text/plain",
              case .string(let encoded) = file["contentBase64"],
              let expected = self.files["notes/" + name], Data(base64Encoded: encoded) == expected else {
            throw NativeWorkbenchClient.Failure.invalid
        }
    }

    private func taskProgress(approved: Bool) -> JSONValue {
        let steps: [JSONValue] = [
            .object(["id": .string("fixture-tool-start"), "type": .string("agent.tool.called"),
                     "tool": .string("read_file"), "at": .string("2026-11-21T09:30:00Z")])
        ]
        let toolFinished: JSONValue = .object([
            "id": .string("fixture-tool-finished"), "type": .string("agent.tool.completed"),
            "tool": .string("read_file"), "at": .string("2026-11-21T09:30:01Z")
        ])
        let approval: JSONValue = .object(["id": .string(taskApprovalID), "title": .string("Inspect the synthetic file"),
                                          "detail": .string("Read a synthetic file from the fixture workspace.")])
        let artifact: JSONValue = .object(["id": .string(artifactID), "name": .string(artifactName),
                                          "mimeType": .string("text/plain"), "size": .integer(Int64(artifactBytes.count))])
        return .object([
            "runId": .string(taskRunID), "status": .string(approved ? "completed" : "waiting_input"),
            "model": .string("Fixture LUMI Alternate"), "modelId": .string(taskModelID), "executionEnvironment": .string("docker"),
            "steps": .array(approved ? steps + [toolFinished] : steps),
            "transfer": .object(["state": .string(approved ? "completed" : "running"), "location": .string("local"),
                                 "confirmedDevice": .string("mac"), "confirmedEngine": .string("lumi"),
                                 "sentBytes": .integer(27), "receivedBytes": .integer(43)]),
            "approvals": .array(approved ? [] : [approval]),
            "artifacts": .array(approved ? [artifact] : []),
            "output": approved ? .string("Finished synthetic task.") : .null
        ])
    }

    private func purchaseProgress(decision: String?) -> JSONValue {
        let detail = """
        Button: "Pay ¥850.50"
        CA1234 · Beijing to Shenzhen · Economy: ¥810.50
        Amount on the button: ¥850.50
        Total on the page: ¥880.50
        Review these checkout details before authorizing payment.
        """
        let approval: JSONValue = .object(["id": .string(taskApprovalID), "title": .string("Pay on flight.example.test?"),
                                          "kind": .string("purchase"), "detail": .string(detail)])
        return .object([
            "runId": .string(taskRunID), "status": .string(decision == nil ? "waiting_input" : "completed"),
            "model": .string("Fixture LUMI Alternate"), "modelId": .string(taskModelID),
            "executionEnvironment": .string("docker"), "steps": .array([]),
            "approvals": .array(decision == nil ? [approval] : []), "artifacts": .array([]),
            "output": decision.map { .string($0 == "allow" ? "One synthetic payment authorized." : "Synthetic purchase declined.") } ?? .null,
        ])
    }
}
#endif
