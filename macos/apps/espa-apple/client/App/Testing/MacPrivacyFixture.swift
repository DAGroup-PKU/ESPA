// SPDX-License-Identifier: MIT

#if ESPA_PRIVACY_UI_TESTS && DEBUG && os(macOS)
import AgentContracts
import AgentRuntime
import AppRuntime
import DAPACore
import Foundation
import LLMCore
import MobileLLMUI
import SwiftUI

private let fixtureReply = "Reply echo@example.test 验证码是 729035"
private let fixturePage = "https://report.invalid/latest"

@MainActor
struct MacPrivacyFixture: View {
    enum Mode: String {
        case local, cloud, mail, wechat, controls, sequential, noParallel
        case runMail, unsupportedMail, mailLogin, uncertainMail, accountMail, chooseMail, revokedMail
        case taskMail, taskClarify, taskDraft

        var taskInput: String? {
            switch self {
            case .taskMail: "请给ziyue发一封邮件，向他询问周三下午是否方便一起看复仇者联盟5，并给他附上一份复仇者联盟5的主角角色名单。他的邮箱是xvziyue@example.test"
            case .taskClarify: "请发邮件给小林，问他周五是否有空。"
            case .taskDraft: "给 a@example.org 拟一封音乐会邀请邮件，只写草稿，不要发送。"
            default: nil
            }
        }
    }

    static var mode: Mode? {
        ProcessInfo.processInfo.environment["MOBILELLM_MAC_PRIVACY_FIXTURE"].flatMap(Mode.init(rawValue:))
    }

    let container: AppContainer
    let mode: Mode
    @State private var ready = false
    @State private var failed = false

    static func container(in storage: UITestStorageScope) -> AppContainer {
        let settings = AppSettings(defaults: storage.defaults, keychain: nil, localOnly: true, unifiedSetup: true)
        settings.toolsEnabled = false
        settings.publicWebSearchEnabled = false
        return AppContainer(
            engine: MockLLMEngine(), downloadBase: storage.root,
            downloader: { _, _, _, _ in throw URLError(.notConnectedToInternet) },
            settings: settings,
            conversationStore: ConversationStore(directory: storage.root.appending(path: "conversations")),
            openAICredentials: EphemeralOpenAICredentialStore(),
            mcpDiscovery: MCPDiscoveryCache(defaults: storage.defaults)
        )
    }

    var body: some View {
        Group {
            if ready {
                RootView(container: container).macNativeTaskActions()
            } else if failed {
                Text("Privacy fixture unavailable")
            } else {
                ProgressView()
            }
        }
        .task {
            guard !ready, !failed else { return }
            await container.bootstrap()
            do {
                if mode == .cloud { try prepareCloud() }
                else { try prepareHost() }
                container.chat.draft = "Email privacy@example.test 验证码是 482619"
                ready = true
            } catch {
                failed = true
            }
        }
    }

    private func prepareHost() throws {
        let workspace = container.nativeWorkspace
        let bot = NativeChatBot(id: "privacy-ui-bot", name: "Privacy fixture")
        let model = NativeHostModel(id: "lumi-managed:fixture", name: "Fixture", location: "local",
                                    source: "lumi", weightFormat: "SafeTensors", availability: "prepared")
        workspace.workspaceID = "privacy-ui-workspace"
        workspace.online = true
        workspace.bots = [bot]
        workspace.models = [model]
        workspace.privacyMaskingVersion = 1
        workspace.supportsApprovalModes = true
        workspace.chatApprovalVersion = 1
        let taskInput = mode.taskInput
        let boundMail = taskInput != nil || [.accountMail, .chooseMail, .revokedMail].contains(mode)
        let ordinaryMail = boundMail || [.runMail, .unsupportedMail, .mailLogin, .uncertainMail].contains(mode)
        let testsControls = ordinaryMail || [.controls, .sequential, .noParallel].contains(mode)
        if testsControls {
            workspace.supportsMacChatRuns = true
            workspace.supportsMacChatWebPolicy = true
            workspace.supportsMacParallelSearch = !ordinaryMail && mode != .noParallel
            if ordinaryMail && mode != .unsupportedMail { workspace.chatOperations = ["mail_send"] }
            if mode == .sequential { container.settings.publicWebSearchEnabled = true }
            workspace.supportsCoding = true
            workspace.projectApprovalVersion = 1
            workspace.coding = { action in
                guard case .changes = action else { throw URLError(.unsupportedURL) }
                return NativeCodingResult(directory: "/fixture", files: [])
            }
        }
        let channel = FixtureChannel()
        if taskInput != nil {
            workspace.chatTaskVersion = 1
            workspace.chatTaskSourcesVersion = 1
            workspace.chatTaskOperations = ["mail_send"]
            channel.workspace = workspace
        }
        if boundMail {
            workspace.chatMailAccountsVersion = 1
            let accounts = FixtureMailAccounts(seed: mode != .accountMail)
            let chat = container.chat
            let settings = container.settings
            workspace.manageMailAccounts = { [weak chat] command in
                let encoded = try NativeHostClient.MailAccountRequest(
                    command, workspaceID: "privacy-ui-workspace", snapshot: chat?.nativeWorkspace.mailAccounts,
                    webEnabled: settings.macRunWebEnabled
                )
                let online = encoded.action == "login" || encoded.action == "verify"
                guard encoded.webNetworkMode == (online ? "follow" : nil),
                      encoded.publicWebSearchEnabled == (online ? true : nil) else { throw URLError(.badServerResponse) }
                let state = try accounts.handle(command)
                chat?.updateMailAccounts(state)
                return state
            }
            chat.updateMailAccounts(try accounts.handle(.list))
            if mode == .revokedMail, let id = workspace.mailAccounts?.defaultId {
                channel.removeAccount = { [weak workspace] in
                    _ = try? await workspace?.manageMailAccounts?(.remove(id))
                }
            }
        }
        workspace.generate = { [mode] request in
            AsyncThrowingStream { output in
                let task = Task { @MainActor in
                    let input = request.messages.last?.content ?? ""
                    var masker = PrivacyMasker(destination: .local)
                    let protected = masker.mask(input, source: .message)
                    let expected = taskInput ?? (boundMail ? "给 a@example.org 发邮件，主题测试，正文你好"
                        : ordinaryMail ? "从 fixture@126.com 给 a@example.org 发邮件，主题测试，正文你好" : "privacy@example.test")
                    guard mode != .unsupportedMail, boundMail ? protected == expected : protected.contains(expected),
                          !protected.contains("482619"),
                          channel.validBody(request, ordinaryMail: ordinaryMail, task: taskInput != nil),
                          testsControls || request.approvalMode == (mode == .wechat ? "ask" : "auto") else {
                        output.finish(throwing: URLError(.cannotParseResponse))
                        return
                    }
                    var record = ChatTransferRecord(id: request.id, model: model.name)
                    record.executedOn = .mac
                    record.privacyInspection = PrivacyDetector.scan(input, source: .message).summary
                    record.masking = masker.receipt
                    record.state = .generating
                    output.yield(.progress(record))
                    let answer: String
                    if taskInput != nil {
                        do {
                            answer = try await channel.runTask(request, mode: mode, record: &record, output: output)
                        } catch {
                            output.finish(throwing: error)
                            return
                        }
                    } else if ordinaryMail {
                        let runID = UUID().uuidString
                        guard let receipt = await channel.ordinaryMail(request, runID: runID, mode: mode),
                              mode == .revokedMail || record.applyToolReceipt(receipt, for: request, runID: runID) else {
                            output.finish(throwing: URLError(.cannotParseResponse))
                            return
                        }
                        if mode == .mailLogin { output.yield(.mailDraftRetained) }
                        answer = receipt.message
                    } else if mode == .sequential || mode == .noParallel {
                        if let allowed = await channel.sequentialLookup(request, query: "Orchid") {
                            answer = allowed ? "Sequential approval received" : "Sequential approval denied"
                        } else { answer = "Invalid request" }
                    } else if testsControls {
                        answer = "mode=\(request.approvalMode ?? "none") coding=\(request.coding?.mode.rawValue ?? "none") "
                            + "web=\(request.publicWebSearchEnabled) network=\(request.webNetworkMode ?? "none") "
                            + "parallel=\(request.webParallelSearch.map(String.init) ?? "omitted")"
                    } else {
                        answer = mode == .local ? fixtureReply : await channel.review(mode)
                    }
                    guard !Task.isCancelled else { output.finish(); return }
                    output.yield(.answer(answer))
                    record.state = .completed
                    output.yield(.progress(record))
                    output.yield(.finished(modelID: model.id, modelName: model.name, engine: "LUMI"))
                    output.finish()
                }
                output.onTermination = { _ in task.cancel() }
            }
        }
        if testsControls {
            guard container.chat.newConversation() != nil, container.chat.selectHostModel(model) else {
                throw URLError(.cannotCreateFile)
            }
        } else {
            guard container.chat.newConversation(bot: bot) != nil else { throw URLError(.cannotCreateFile) }
        }
    }

    private func prepareCloud() throws {
        let service = OnlineService(id: "privacy-ui", name: "Fixture Cloud", baseURL: "https://fixture.test/v1",
                                    modelID: "fixture-cloud", apiProtocol: .responses)
        container.settings.upsertOnlineService(service)
        try container.openAICredentials.saveAPIKey("synthetic", serviceID: service.id)
        let builder = FixtureCloudBuilder(container: container, baseURL: service.baseURL)
        container.chat.attachAgentRuntime(AgentRunStore(executor: FixtureCloudExecutor(), requestBuilder: builder))
        guard container.chat.selectAPIService(service) else { throw URLError(.badURL) }
    }
}

@MainActor
private final class FixtureMailAccounts {
    private var revision = 1
    private var accounts: [NativeMailAccount] = []
    private var login: NativeMailLogin?
    private var defaultID: String?
    private var expiry: Int64 { Int64(Date.now.addingTimeInterval(300).timeIntervalSince1970 * 1_000) }

    init(seed: Bool) {
        if seed {
            accounts = [
                .init(id: UUID().uuidString.lowercased(), email: "fixture@126.com", expiresAt: expiry),
                .init(id: UUID().uuidString.lowercased(), email: "another@163.com", expiresAt: 0)
            ]
            defaultID = accounts.first?.id
        }
    }

    func handle(_ command: NativeMailCommand) throws -> NativeMailAccounts {
        switch command {
        case .list: break
        case .login(let email):
            guard login == nil, ["fixture@126.com", "another@163.com"].contains(email) else { throw URLError(.badURL) }
            login = .init(id: UUID().uuidString.lowercased(), email: email, expiresAt: expiry)
        case .cancel(let id):
            guard login?.id == id else { throw URLError(.badServerResponse) }
            login = nil
        case .verify(let id):
            guard let login, login.id == id, login.isValid else { throw URLError(.badServerResponse) }
            if let index = accounts.firstIndex(where: { $0.email == login.email }) {
                accounts[index] = .init(id: accounts[index].id, email: login.email, expiresAt: expiry)
            } else {
                accounts.append(.init(id: UUID().uuidString.lowercased(), email: login.email, expiresAt: expiry))
            }
            self.login = nil
        case .setDefault(let id):
            guard accounts.contains(where: { $0.id == id && $0.isValid }) else { throw URLError(.badServerResponse) }
            defaultID = id
        case .logout(let id):
            guard let index = accounts.firstIndex(where: { $0.id == id }) else { throw URLError(.badServerResponse) }
            accounts[index] = .init(id: id, email: accounts[index].email, expiresAt: 0)
        case .remove(let id):
            accounts.removeAll { $0.id == id }
            if defaultID == id { defaultID = nil }
        }
        if command != .list { revision += 1 }
        return .init(workspaceId: "privacy-ui-workspace", revision: revision, accounts: accounts,
                     defaultId: defaultID, login: login)
    }
}

@MainActor
private final class FixtureChannel {
    private var submissions = 0
    var removeAccount: (() async -> Void)?
    weak var workspace: NativeChatWorkspace?

    func validBody(_ turn: NativeChatRequest, ordinaryMail: Bool, task: Bool) -> Bool {
        guard let (body, _) = try? NativeHostClient.encodeChatBody(
            turn, localActions: ["chat-app"], publicWebSearchEnabled: turn.publicWebSearchEnabled, approvalVersion: 1
        ), let fields = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
        if task {
            guard turn.task != nil, turn.mail == nil, turn.botID == nil, turn.coding == nil,
                  turn.publicWebSearchEnabled, turn.webParallelSearch == nil,
                  fields["chatTaskVersion"] as? Int == 1,
                  fields["chatTaskSourcesVersion"] as? Int == 1,
                  fields["chatTaskOperations"] as? [String] == ["mail_send"],
                  fields["chatMailAccountVersion"] as? Int == 1, fields["chatMailRevision"] as? Int == 1,
                  fields["chatMailAccountId"] == nil, fields["localActions"] as? [String] == ["chat-app"],
                  fields["chatOperations"] == nil, turn.usesMacChatRun, turn.webNetworkMode == "follow" else { return false }
        } else if fields["chatTaskVersion"] != nil || fields["chatTaskOperations"] != nil { return false }
        else if ordinaryMail {
            guard turn.usesMacChatRun, turn.botID == nil, turn.coding == nil, turn.publicWebSearchEnabled,
                  turn.webNetworkMode == "follow", turn.webParallelSearch == nil,
                  fields["chatOperations"] as? [String] == ["mail_send"],
                  fields["localActions"] as? [String] == ["chat-app"] else { return false }
            if let binding = turn.mail?.binding {
                guard fields["chatMailAccountVersion"] as? Int == 1,
                      fields["chatMailRevision"] as? Int == binding.revision,
                      fields["chatMailAccountId"] as? String == binding.selectedID else { return false }
            } else if fields["chatMailAccountVersion"] != nil || fields["chatMailAccountId"] != nil ||
                        fields["chatMailRevision"] != nil { return false }
        } else if fields["chatOperations"] != nil { return false }
        return fields["approvalMode"] as? String == turn.approvalMode &&
            fields["chatApprovalVersion"] as? Int == (turn.coding == nil ? 1 : nil) &&
            fields["projectApprovalVersion"] as? Int == (turn.coding == nil ? nil : 1) &&
            fields["botId"] as? String == turn.botID &&
            fields["webNetworkMode"] as? String == turn.webNetworkMode &&
            fields["publicWebSearchEnabled"] as? Bool == turn.publicWebSearchEnabled &&
            (turn.webParallelSearch == true ? fields["webParallelSearch"] as? Bool == true : fields["webParallelSearch"] == nil)
    }

    func runTask(_ turn: NativeChatRequest, mode: MacPrivacyFixture.Mode, record: inout ChatTransferRecord,
                 output: AsyncThrowingStream<NativeChatEvent, Error>.Continuation) async throws -> String {
        func step(_ id: UUID, _ operation: String, _ status: String) throws {
            try ChatTaskStep(taskVersion: 1, taskRevision: 1, taskStepId: id, operation: operation, status: status)
                .apply(to: &record)
            output.yield(.progress(record))
        }
        let runID = UUID().uuidString
        let understand = UUID()
        try step(understand, "understand", "running")
        var mail = turn.task?.mail
        if mode == .taskClarify {
            let question = MacNativeToolState.Proposal(
                id: UUID(), kind: "chat-app", command: nil, url: nil, detail: "请补充一个收件邮箱。此步不会发送邮件。",
                operation: "understand", mode: nil, title: "补充收件人", allowsAlways: false,
                confirmLabel: "继续拟稿", cancelLabel: "取消", fields: [.init(key: "to", label: "收件人", value: "")]
            )
            guard question.matchesClarification(), mail == nil else { throw URLError(.cannotParseResponse) }
            let reply = await MacNativeToolState.shared.resolve(question)
            guard !reply.attemptedNetwork, submissions == 0 else { throw URLError(.cannotParseResponse) }
            if reply.status == "未获确认" {
                try step(understand, "understand", "cancelled")
                output.yield(.taskDraftRetained)
                return "已取消补充收件人，原输入已保留。"
            }
            let prefix = "allow-app-action-edited\n"
            guard reply.output.hasPrefix(prefix),
                  let fields = try? JSONDecoder().decode([String: String].self, from: Data(reply.output.dropFirst(prefix.count).utf8)),
                  fields == ["to": "lin@example.org"], let address = fields["to"],
                  let clarified = turn.task?.clarifying(recipient: address, accounts: workspace?.mailAccounts) else {
                throw URLError(.cannotParseResponse)
            }
            mail = clarified
        }
        try step(understand, "understand", "completed")
        if mode == .taskMail {
            for (operation, target) in [("web_search", "复仇者联盟5 官方 主要角色"), ("web_fetch", fixturePage)] {
                let read = UUID()
                try step(read, operation, "running")
                if turn.approvalMode == "ask" {
                    guard let allowed = await sequentialLookup(turn, query: target, operation: operation) else {
                        throw URLError(.cannotParseResponse)
                    }
                    if !allowed {
                        try step(read, operation, "blocked")
                        return "未同意查询，模拟邮箱未提交。"
                    }
                }
                guard let lookup = toolReceipt(turn, runID: runID, callID: read, operation: operation,
                                               status: "succeeded", message: "模拟查询已完成。"),
                      record.applyToolReceipt(lookup, for: turn, runID: runID) else { throw URLError(.cannotParseResponse) }
                try step(read, operation, "completed")
            }
        }
        let compose = UUID()
        try step(compose, "compose", "running")
        try step(compose, "compose", "completed")
        if mode == .taskDraft { return "音乐会邀请草稿已拟好，未提交。" }
        let send = UUID()
        try step(send, "mail_send", "running")
        guard let receipt = await ordinaryMail(turn, runID: runID, mode: mode, planned: mail, callID: send),
              record.applyToolReceipt(receipt, for: turn, runID: runID) else { throw URLError(.cannotParseResponse) }
        try step(send, "mail_send", receipt.status == .cancelled ? "cancelled" : "completed")
        return receipt.message
    }

    private func toolReceipt(_ turn: NativeChatRequest, runID: String, callID: UUID,
                             operation: String, status: String, message: String) -> NativeToolReceipt? {
        let fixture: [String: Any] = [
            "version": 1, "workspaceId": turn.workspaceID, "conversationId": turn.conversationID.uuidString,
            "deviceId": "local-mac", "runId": runID, "callId": callID.uuidString,
            "operation": operation, "effect": operation == "mail_send" ? "write" : "read",
            "status": status, "message": message
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: fixture) else { return nil }
        return try? JSONDecoder().decode(NativeToolReceipt.self, from: data)
    }

    func ordinaryMail(_ turn: NativeChatRequest, runID: String, mode: MacPrivacyFixture.Mode,
                      planned: NativeChatMail? = nil, callID: UUID = UUID()) async -> NativeToolReceipt? {
        let sender = mode == .chooseMail ? "another@163.com" : "fixture@126.com"
        let (recipient, subject, body) = switch mode {
        case .taskMail: ("xvziyue@example.test", "观影邀请", "ziyue，周三下午一起看《复仇者联盟5》吗？\n主要角色：\n合成角色甲")
        case .taskClarify: ("lin@example.org", "周五见面", "小林，你周五有空吗？")
        default: ("a@example.org", "测试", "你好")
        }
        guard let mail = planned ?? turn.mail else { return nil }
        var card: [String: Any] = [
            "id": UUID().uuidString, "kind": "chat-app", "operation": "mail_send", "channel": "webmail",
            "sender": sender, "target": recipient, "detail": "ESPA 请求发送邮件", "title": "确认发送邮件",
            "heading": "确认发送这封邮件？可以先修改内容", "confirmLabel": "确认无误，发送", "cancelLabel": "取消",
            "preview": "发件人：\(sender)\n收件人：\(recipient)\n主题：\(subject)\n\n\(body)",
            "allowsAlways": false, "fields": [
                ["key": "to", "label": "收件人", "value": recipient],
                ["key": "subject", "label": "主题", "value": subject],
                ["key": "body", "label": "正文", "value": body, "multiline": true]
            ]
        ]
        if mode == .taskMail {
            card["sources"] = [["title": "《复仇者联盟5》主要角色", "url": fixturePage,
                                "checkedAt": Int64(Date.now.timeIntervalSince1970 * 1_000), "claims": ["合成角色甲"]]] as [[String: Any]]
        }
        if planned != nil || [.accountMail, .chooseMail, .revokedMail].contains(mode) {
            guard let binding = mail.binding, binding.selected == (mode == .chooseMail) else { return nil }
            card["chatMailAccountId"] = binding.id
            card["chatMailRevision"] = binding.revision
        }
        guard let data = try? JSONSerialization.data(withJSONObject: card),
              let proposal = try? JSONDecoder().decode(MacNativeToolState.Proposal.self, from: data),
              proposal.matchesMail(sender: mail.sender, recipient: mail.recipient, binding: mail.binding) else { return nil }
        func receipt(_ status: String, _ message: String) -> NativeToolReceipt? {
            toolReceipt(turn, runID: runID, callID: callID, operation: "mail_send", status: status, message: message)
        }
        turn.macRunWebAccess?.reviewingMail = mail.binding != nil
        defer { turn.macRunWebAccess?.reviewingMail = false }
        if mode == .revokedMail {
            guard let grant = turn.macRunWebAccess, !grant.revoked, let removeAccount else { return nil }
            let reply = await MacNativeToolState.shared.resolveChatApproval(
                proposal, expiresAt: mail.binding?.expiresAt, checkEvery: .seconds(3)
            ) {
                await removeAccount()
                return !grant.revoked
            }
            guard reply == nil, grant.revoked, grant.mailAccountChanged, submissions == 0 else { return nil }
            return receipt("failed", "模拟发件账号已移除，邮件未提交。")
        }
        let reply = await MacNativeToolState.shared.resolve(proposal, expiresAt: mail.binding?.expiresAt)
        guard !reply.attemptedNetwork else { return nil }
        if turn.approvalMode == "ask" || planned != nil, reply.status == "未获确认", submissions == 0 {
            return receipt("cancelled", "模拟邮件已取消。")
        }
        let prefix = "allow-app-action-edited\n"
        guard turn.approvalMode == "auto" || planned != nil, reply.output.hasPrefix(prefix),
              let values = try? JSONDecoder().decode([String: String].self, from: Data(reply.output.dropFirst(prefix.count).utf8))
        else { return nil }
        if mode == .mailLogin {
            guard submissions == 0, values == ["to": recipient, "subject": "测试", "body": "你好"] else { return nil }
            return receipt("failed", "请本人登录网页邮箱。邮件未提交，草稿已保留。")
        }
        let expected = mode == .accountMail ? ["to": recipient, "subject": subject, "body": body]
            : ["to": "b@example.org", "subject": "Final", "body": "Approved\nFinal line"]
        guard values == expected else { return nil }
        submissions += 1
        guard submissions == 1 else { return nil }
        return mode == .uncertainMail ? receipt("uncertain", "模拟提交结果待核实，不会自动补发。")
                                      : receipt("accepted", "模拟邮箱已受理一次提交，送达情况未知。")
    }

    func sequentialLookup(_ turn: NativeChatRequest, query: String, operation: String = "web_search") async -> Bool? {
        guard turn.approvalMode == "ask", turn.webNetworkMode == "follow",
              turn.webParallelSearch == nil, turn.publicWebSearchEnabled else { return nil }
        let sites = ["api.tavily.com", "mcp.exa.ai", "search.parallel.ai", "mcp.firecrawl.dev"]
        let fetch = operation == "web_fetch"
        let proposal = MacNativeToolState.Proposal(
            id: UUID(), kind: "chat-app", command: nil, url: nil, detail: "Synthetic search",
            webLookup: true, target: query, sites: fetch ? nil : sites, mode: nil, title: "确认联网",
            preview: query + (fetch ? "\n读取原文" : "\n搜索服务　" + sites.joined(separator: "、")), allowsAlways: false,
            heading: fetch ? "允许读取原文？" : "允许依次发送给以下搜索服务？"
        )
        guard proposal.matches(operation, approvalMode: "ask", parallelSearch: false) else { return nil }
        let decision = await MacNativeToolState.shared.resolve(proposal)
        guard !decision.attemptedNetwork else { return nil }
        if decision.output == "allow-app-action" { return true }
        return decision.status == "未获确认" ? false : nil
    }

    func review(_ mode: MacPrivacyFixture.Mode) async -> String {
        let mail = mode == .mail
        let fields: [MacNativeToolState.EditableField] = mail ? [
            .init(key: "to", label: "收件人", value: "[邮箱1]"),
            .init(key: "subject", label: "主题", value: "Fixture"),
            .init(key: "body", label: "正文", value: "Draft", multiline: true)
        ] : [
            .init(key: "contact", label: "发给", value: "Fixture"),
            .init(key: "text", label: "消息", value: "Synthetic message", multiline: true)
        ]
        let proposal = MacNativeToolState.Proposal(
            id: UUID(), kind: "chat-app", command: nil, url: nil, detail: "Synthetic fixture",
            reuseConsent: true, mode: nil, title: mail ? "确认发送邮件" : "微信消息",
            heading: mail ? "确认发送这封邮件？可以先修改内容" : "确认在微信发送这条消息？可以先修改内容",
            confirmLabel: mail ? "确认无误，发送" : "确认发送", cancelLabel: "取消", fields: fields
        )
        let receipt = await MacNativeToolState.shared.resolve(proposal)
        let prefix = "allow-app-action-edited\n"
        if !mail, receipt.status == "未获确认", submissions == 0 { return "Fixture cancelled" }
        guard mail, receipt.output.hasPrefix(prefix),
              let values = try? JSONDecoder().decode([String: String].self, from: Data(receipt.output.dropFirst(prefix.count).utf8)),
              values == ["to": "final@example.test", "subject": "Fixture", "body": "Approved"]
        else { return "Fixture rejected" }
        submissions += 1
        return submissions == 1 ? "Fixture approved once" : "Fixture duplicate"
    }
}

// Explicit API selection bypasses workspace.generate. Use the app's snapshot builder with an in-memory executor.
@MainActor
private final class FixtureCloudBuilder: AgentRunRequestBuilding {
    private weak var container: AppContainer?
    private let configuration: OpenAIOnlineConfigurationBox

    init(container: AppContainer, baseURL: String) {
        self.container = container
        configuration = OpenAIOnlineConfigurationBox(baseURL: baseURL, modelID: nil, credentials: container.openAICredentials)
    }

    func prepareSubmission(conversationID: UUID, userTurnID: UUID, assistantMessageID: UUID, text: String,
                           imageRefs: [ImageRef]) throws -> AgentRunSubmissionPreparation {
        guard let container, imageRefs.isEmpty, let version = SemanticVersion("1.0.0"),
              let snapshot = makeAgentSnapshot(container: container, conversationID: conversationID, userTurnID: userTurnID,
                                               text: text, imageRefs: [], downloadBase: container.conversationStore.directory,
                                               onlineConfigBox: configuration), AppFrozenInputBuilder.isOnline(snapshot: snapshot)
        else { throw URLError(.badURL) }
        let builder = AppFrozenInputBuilder(capabilityVersion: version)
        return AgentRunSubmissionPreparation {
            try AgentRunSubmission(
                request: builder.request(snapshot: snapshot, artifactReferences: [], responseMessageID: assistantMessageID),
                frozenInputs: builder.frozenInputs(snapshot: snapshot, artifactReferences: [], suppressModelTools: true)
            )
        }
    }
}

private actor FixtureCloudExecutor: AgentExecutor {
    private var pending: [AgentExecutionHandleID: FixtureCloudHandle] = [:]

    func submit(_ request: AgentRequest, commandID: AgentCommandID) async throws -> AgentExecutionHandleID {
        let handle = try FixtureCloudHandle(request: request)
        pending[handle.id] = handle
        return handle.id
    }

    func attach(to id: AgentExecutionHandleID) async throws -> any AgentExecutionHandle {
        guard let handle = pending.removeValue(forKey: id) else { throw AgentExecutionError.executionNotFound(id) }
        return handle
    }
}

private struct FixtureCloudHandle: AgentExecutionHandle {
    let id: AgentExecutionHandleID
    private let records: [AgentEventEnvelope]
    private let completed: AgentResult

    init(request: AgentRequest) throws {
        var masker = PrivacyMasker(destination: .cloud)
        let input = masker.mask(request.instruction, source: .message)
        guard !input.contains("privacy@example.test"), !input.contains("482619"),
              input.contains("[邮箱1]"), input.contains("[验证码已移除]") else { throw URLError(.cannotParseResponse) }
        let handleID = AgentExecutionHandleID()
        id = handleID
        let answer = try AgentAnswer(text: fixtureReply)
        let usage = try AgentModelUsage(inputTokens: 0, outputTokens: 0, activeMilliseconds: 0, peakMemoryBytes: 0)
        let completion = try AgentModelCompletion(action: .finalAnswer(answer), usage: usage)
        let generating = try AgentRunStatus(state: .generating, stateVersion: 1)
        let done = try AgentRunStatus(state: .completed, stateVersion: 3, terminalReason: .completed)
        completed = try AgentResult(requestID: request.id, executionHandleID: handleID, runID: request.runID,
                                    status: done, answer: answer, usage: .zero)
        let inspection = PrivacyDetector.scan(request.instruction, source: .message).summary
        var events: [AgentEventEnvelope] = []
        for (state, event) in [(AgentRunState.generating, AgentEvent.statusChanged(generating)),
                               (.generating, .modelAttemptOutcome(.completed(completion))), (.completed, .terminal(completed))] {
            let sequence = UInt64(events.count + 1)
            let record = try AgentEventRecord(
                eventID: AgentEventID(), requestID: request.id, executionHandleID: handleID, runID: request.runID,
                sequence: sequence, runStateVersion: sequence, runState: state,
                timestamp: AgentTimestamp(rawValue: Int64(Date.now.timeIntervalSince1970 * 1000)), event: event,
                privacy: sequence == 1 ? inspection : nil, masking: sequence == 2 ? masker.receipt : nil,
                redaction: RedactionMetadata(classification: .publicMetadata, policyVersion: 1),
                cumulativeUsage: .zero, previousRecordDigest: events.last?.payload.recordDigest
            )
            events.append(try AgentEventEnvelope(payload: record))
        }
        records = events
    }

    func events(after cursor: AgentEventCursor?) -> AsyncThrowingStream<AgentEventEnvelope, Error> {
        AsyncThrowingStream { output in
            for event in records { output.yield(event) }
            output.finish()
        }
    }

    func ephemeralEvents() async -> AsyncThrowingStream<AgentEphemeralEventEnvelope, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func status() async throws -> AgentRunStatus { completed.status }
    func result() async throws -> AgentResult? { completed }
    func send(_ command: AgentCommandEnvelope) async throws -> AgentCommandReceipt {
        throw AgentExecutionError.invalidRecoveryBoundary
    }
}
#endif
