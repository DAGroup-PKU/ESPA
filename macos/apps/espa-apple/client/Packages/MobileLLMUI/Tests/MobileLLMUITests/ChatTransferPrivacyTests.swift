// SPDX-License-Identifier: MIT
import AgentContracts
import Foundation
import SwiftUI
import XCTest
@testable import MobileLLMUI

final class ChatTransferPrivacyTests: XCTestCase {
    func testMaskingPreviewsKeepOriginalsAndMonitorPreferenceSeparate() throws {
        let original = "给 demo@example.test 发邮件，验证码是 482619"
        let preview = PrivacyPreviewInput([(.draft, original), (.quote, "demo@example.test")]).inspect()
        let local = preview.transmissionPreview(to: .local)
        let online = preview.transmissionPreview(to: .cloud)
        XCTAssertEqual(local.components(separatedBy: "demo@example.test").count, 3)
        XCTAssertEqual(online.components(separatedBy: "[邮箱1]").count, 3)
        XCTAssertFalse(online.contains("demo@example"))
        for value in [local, online] {
            XCTAssertFalse(value.contains("482619"))
            XCTAssertTrue(value.contains("[验证码已移除]"))
        }
        for hidden in [true, false, true] {
            let visible = String(TransferPreview.render(original, limit: 12, hideSensitive: hidden).characters)
            XCTAssertEqual(visible.contains("demo@"), !hidden)
            XCTAssertEqual(visible.contains("[已隐藏]"), hidden)
            XCTAssertEqual(preview.transmissionPreview(to: .local), local)
            XCTAssertEqual(preview.transmissionPreview(to: .cloud), online)
        }
        XCTAssertEqual(preview.input.fields.first?.text, original)
        var record = ChatTransferRecord(id: UUID())
        record.privacyPreview = preview.summary
        XCTAssertEqual(MaskingReceiptLabel.description(record.masking), "处理情况未确认")
        record.masking = .init(destination: .cloud, removed: 1, replaced: 2)
        let data = try JSONEncoder().encode(record)
        XCTAssertEqual(try JSONDecoder().decode(ChatTransferRecord.self, from: data).masking, record.masking)
        for marker in ["demo@", "482619", "[邮箱1]"] {
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(marker))
        }
    }

    func testConfirmedBusinessFieldsAndPublicLookupUseDifferentDestinations() {
        XCTAssertFalse(BusinessFieldReview.needsEditing([(.recipient, "demo@example.test"), (.toolArguments, "请核对会议时间")]))
        for text in ["[邮箱1]", "[验证码已移除]", "验证码是 482619", "password: Fixture91!", "%255B邮箱1%255D"] {
            XCTAssertTrue(BusinessFieldReview.needsEditing([(.toolArguments, text)]), text)
            XCTAssertFalse(PrivacyMasker.isPublicText(text))
        }
        XCTAssertFalse(PrivacyMasker.isPublicText("https://example.test/?q=demo%2540example.test"))
        XCTAssertTrue(PrivacyMasker.isPublicText("Swift macOS"))
        let mail = NativeAccountTask.mailFields(in: "发邮件给demo@example.test，正文：验证码是 482619")
        XCTAssertFalse(mail.body.contains("482619"))
        XCTAssertTrue(BusinessFieldReview.needsEditing([(.toolArguments, mail.body)]))
    }

    func testHiddenMonitorWaitsForCompleteResponseAcrossFrames() {
        for state in [ChatTransferRecord.State.pending, .generating, .cancelled, .interrupted, .failed] {
            XCTAssertFalse(TransferPreview.response("demo@", state: state, hideSensitive: true).contains("demo@"))
            XCTAssertEqual(TransferPreview.response("demo@", state: state, hideSensitive: false), "demo@")
        }
        let full = TransferPreview.response("demo@example.test", state: .completed, hideSensitive: true)
        XCTAssertFalse(String(TransferPreview.render(full, limit: 200, hideSensitive: true).characters).contains("demo@"))
        XCTAssertEqual(TransferPreview.response("OK", state: .completed, hideSensitive: true), "OK")
    }

    func testStoredToolTrafficCannotBeRevealed() throws {
        var record = ChatTransferRecord(id: UUID())
        let value = "demo@example.test 验证码是 482619"
        record.appendWebsiteTraffic(upload: false, site: "example.test", title: value, text: value, bytes: 187)
        let data = try JSONEncoder().encode(record)
        let restored = try JSONDecoder().decode(ChatTransferRecord.self, from: data)
        let entry = try XCTUnwrap(restored.websiteTraffic?.entries.first)
        XCTAssertFalse(entry.title.contains("482619"))
        let shown = TransferPreview.render(try XCTUnwrap(entry.text), limit: 120, hideSensitive: false)
        XCTAssertFalse(String(shown.characters).contains("demo@"))
        XCTAssertFalse(String(shown.characters).contains("482619"))
        XCTAssertEqual(restored.networkBytes.received, 187)
    }

    #if os(macOS)
    @MainActor
    func test87BotShowsSearchDestinationsOnlyWhenAdvertised() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "bot-web-policy-\(UUID())"))
        let settings = AppSettings(defaults: defaults, keychain: nil, unifiedSetup: true)
        let workspace = NativeChatWorkspace(defaults: defaults)
        func height() throws -> Int {
            let view = BotWebAccessControl(settings: settings, supportsWebPolicy: workspace.supportsBotWebPolicy)
                .frame(width: 360).fixedSize(horizontal: false, vertical: true)
            return try XCTUnwrap(ImageRenderer(content: view).cgImage).height
        }
        let legacy = try height()
        workspace.supportsMacChatWebPolicy = true
        XCTAssertEqual(try height(), legacy)
        workspace.supportsBotWebPolicy = true
        XCTAssertGreaterThan(try height(), legacy)
        XCTAssertFalse(settings.hasWebSearchPreference)
    }

    @MainActor
    func testStaleParallelChoiceDoesNotReturnWhenSharedWebIsReenabled() throws {
        for disabled in [true, nil] as [Bool?] {
            let defaults = try XCTUnwrap(UserDefaults(suiteName: "inactive-web-\(UUID())"))
            defaults.set(disabled, forKey: "espa.publicWebSearchDisabled")
            defaults.set(false, forKey: "espa.mac.publicWebSearchDisabled")
            defaults.set(true, forKey: "espa.mac.parallelSearchConsent.v1")
            let settings = AppSettings(defaults: defaults, keychain: nil, unifiedSetup: true)
            XCTAssertFalse(settings.macRunWebEnabled)
            settings.publicWebSearchEnabled = true
            XCTAssertTrue(settings.macRunWebEnabled)
            XCTAssertFalse(settings.macParallelSearchAllowed)
        }
    }

    @MainActor
    func test861ExplicitWebPreferencePersistsIndependentlyOfApproval() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "chat-web-policy-\(UUID())"))
        let settings = AppSettings(defaults: defaults, keychain: nil, unifiedSetup: true)
        var withdrawals = 0
        settings.onWebSearchDisabled = { withdrawals += 1 }
        let options = MacRunWebOptions(settings: settings, supportsWebPolicy: true, supportsParallel: true)
        XCTAssertFalse(settings.macRunWebEnabled)
        settings.agentApprovalMode = "ask"
        XCTAssertEqual(defaults.string(forKey: "espa.agentApprovalMode"), "ask")
        XCTAssertNil(defaults.object(forKey: "espa.publicWebSearchDisabled"))
        XCTAssertNil(defaults.object(forKey: "espa.mac.parallelSearchConsent.v1"))
        XCTAssertFalse(settings.hasWebSearchPreference)
        XCTAssertFalse(options.isEnabled)
        settings.publicWebSearchEnabled = true
        XCTAssertTrue(settings.macRunWebEnabled)
        XCTAssertFalse(options.parallelAllowed)
        let loaded = AppSettings(defaults: defaults, keychain: nil, unifiedSetup: true)
        XCTAssertTrue(loaded.macRunWebEnabled)
        XCTAssertEqual(loaded.agentApprovalMode, "ask")
        settings.setMacRunWebEnabled(true, supportsParallel: options.supportsParallel)
        settings.agentApprovalMode = "auto"
        XCTAssertTrue(options.parallelAllowed)
        XCTAssertEqual(defaults.object(forKey: "espa.publicWebSearchDisabled") as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: "espa.mac.parallelSearchConsent.v1") as? Bool, true)
        XCTAssertEqual(withdrawals, 0)
        settings.publicWebSearchEnabled = false
        XCTAssertEqual(withdrawals, 1)
        XCTAssertFalse(options.parallelAllowed)
        XCTAssertNil(defaults.object(forKey: "espa.mac.parallelSearchConsent.v1"))
        XCTAssertFalse(AppSettings(defaults: defaults, keychain: nil, unifiedSetup: true).macRunWebEnabled)
    }
    #endif

    func testWorkspaceWaitingCardKeepsCallIdentityWithoutPreview() throws {
        let json = #"{"id":"event","type":"waiting_input","at":"2026-12-17T00:00:00Z","tool":"workspace_read_file","callId":"call-1","approvalId":"card-1","detail":"PRIVATE-NAME"}"#
        let event = try JSONDecoder().decode(NativeWorkspaceStep.self, from: Data(json.utf8))
        var record = ChatTransferRecord(id: UUID(), source: .mac)
        record.updateWorkspaceSteps([event], destination: "Mac")
        XCTAssertEqual(record.steps.first?.callID, "call-1")
        XCTAssertEqual(record.steps.first?.approvalID, "card-1")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(record), as: UTF8.self).contains("PRIVATE-NAME"))
    }

    @MainActor
    func testA9WorkspaceNetworkActivityRequiresARequestAndKeepsOnlyTheHost() throws {
        func step(_ type: String, _ detail: String = "") throws -> NativeWorkspaceStep {
            let event = ["id": UUID().uuidString, "type": type, "at": "2026-12-13T14:53:18Z", "detail": detail]
            return try JSONDecoder().decode(NativeWorkspaceStep.self, from: JSONEncoder().encode(event))
        }
        var record = ChatTransferRecord(id: UUID(), source: .mac)
        record.executedOn = .mac
        record.sentBytes = 738
        record.receivedBytes = 961
        let preview = try [step("tool_start"), step("waiting_input"), step("browser_query", "PRIVATE-QUERY"),
                           step("browser_page", "PRIVATE-TITLE")]
        record.updateWorkspaceSteps(preview, destination: "Mac")
        XCTAssertFalse(record.hasNetworkToolActivity)
        XCTAssertFalse(preview.map(\.label).joined().contains("PRIVATE-"))
        let request = try step("browser_request", "report.invalid")
        let invalid = try step("browser_request", "https://report.invalid/p?q=PRIVATE-QUERY")
        record.updateWorkspaceSteps(preview + [request, invalid], destination: "Mac")
        XCTAssertTrue(record.hasNetworkToolActivity)
        XCTAssertTrue(record.steps.contains { $0.name.contains("report.invalid") })
        XCTAssertNil(record.websiteTraffic)
        XCTAssertNil(record.networkBytes.sent)
        XCTAssertNil(record.networkBytes.received)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(record), as: UTF8.self).contains("PRIVATE-"))

        record.externalToolActivity = false
        let tail = try (0..<10).map { _ in try step("running") }
        record.updateWorkspaceSteps([request] + tail, destination: "Mac")
        XCTAssertTrue(record.hasNetworkToolActivity)
        XCTAssertEqual(record.steps.count, 8)
        record.updateWorkspaceSteps(tail, destination: "Mac")
        XCTAssertTrue(record.hasNetworkToolActivity)
        record.externalToolActivity = false
        record.updateWorkspaceSteps(tail, destination: "Mac", externalToolActivity: true)
        XCTAssertTrue(record.hasNetworkToolActivity)
    }

    @MainActor
    func testA9WorkspaceHistoryHidesPriorQueriesAndPageTitles() throws {
        let name = "workspace-web-history-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let conversation = UUID()
        var record = ChatTransferRecord(id: UUID(), source: .mac)
        record.workspaceStatusFinal = true
        record.steps = ["搜索", "打开", "Search", "Open"].map {
            ChatTransferRecord.Step(name: "\($0) · PRIVATE-OLD", status: "记录")
        }
        NativeChatWorkspace(defaults: defaults).recordWorkspaceTask(record, conversationID: conversation)
        let restored = try XCTUnwrap(NativeChatWorkspace(defaults: defaults).workspaceTaskRecords(conversationID: conversation).first)
        XCTAssertFalse(restored.hasNetworkToolActivity)
        XCTAssertFalse(restored.steps.map(\.name).joined().contains("PRIVATE-"))
    }

    @MainActor
    func test864SearchActivityRendersEachProviderWithoutExtraTraffic() throws {
        var record = ChatTransferRecord(id: UUID())
        var web = ChatTransferRecord.Step(name: "web_search", status: "failed")
        web.callID = "search"
        func height(_ progress: NativeWebProgress) throws -> Int {
            web.webProgress = progress
            record.steps = [web]
            let view = CodingActivityView(record: record).frame(width: 280).fixedSize(horizontal: false, vertical: true)
            return try XCTUnwrap(ImageRenderer(content: view).cgImage).height
        }
        let base = try height(.init(version: 1, sourceSites: [], transfers: 0))
        let rows: [[String: Any]] = ["tavily", "exa", "parallel", "firecrawl"].map {
            ["provider": $0, "sent": false, "state": "blocked"]
        }
        let fields: [String: Any] = ["version": 1, "sourceSites": [], "transfers": 0, "searchSteps": rows]
        let progress = try JSONDecoder().decode(NativeWebProgress.self, from: JSONSerialization.data(withJSONObject: fields))
        XCTAssertGreaterThan(try height(progress), base + 40)
        XCTAssertNil(record.websiteTraffic)
        XCTAssertNil(record.networkBytes.sent)
        XCTAssertFalse(record.hasNetworkToolActivity)
    }

    @MainActor
    func testA8MixedToolActivityShowsWebProgressAndReceiptOnlyForWebSteps() throws {
        var record = ChatTransferRecord(id: UUID())
        var browser = ChatTransferRecord.Step(name: "打开网页", status: "done")
        browser.callID = "browser"
        browser.kind = .search
        var web = ChatTransferRecord.Step(name: "web_fetch", status: "done")
        web.callID = "fetch"
        func height() throws -> Int {
            record.steps = [browser, web]
            let view = CodingActivityView(record: record).frame(width: 280).fixedSize(horizontal: false, vertical: true)
            return try XCTUnwrap(ImageRenderer(content: view).cgImage).height
        }
        let plain = try height()
        web.detail = "已取得可读正文。"
        XCTAssertEqual(try height(), plain)
        web.detail = nil
        web.webProgress = NativeWebProgress(version: 1, sourceSites: [], transfers: 2)
        let counts = try height()
        XCTAssertGreaterThan(counts, plain)
        web.detail = "已取得可读正文。"
        let receipt = try height()
        XCTAssertGreaterThan(receipt, counts)
        let sites = (1...6).map { "source-\($0).report.invalid" }
        web.webProgress = NativeWebProgress(version: 1, sourceSites: sites, transfers: 2)
        XCTAssertGreaterThan(try height(), receipt)
    }

    func testA8HostTrafficKeepsTotalsBeyondTheDetailLimit() throws {
        var record = ChatTransferRecord(id: UUID())
        for _ in 0..<46 {
            record.appendWebsiteTraffic(upload: true, site: "report.invalid", title: "上传", text: nil, bytes: 9)
            record.appendWebsiteTraffic(upload: false, site: "report.invalid", title: "下载", text: nil, bytes: 18)
        }
        let saved = try JSONDecoder().decode(ChatTransferRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(saved.websiteTraffic?.entries.count, 80)
        XCTAssertTrue(saved.websiteTraffic?.omittedEntries == true)
        XCTAssertEqual(saved.networkBytes.sent, 414)
        XCTAssertEqual(saved.networkBytes.received, 828)
    }

    @MainActor
    func testWebsiteTrafficStoresSubmittedParametersAndRedactedSourcePreviews() throws {
        let target = try XCTUnwrap(URL(string: "https://example.org/search?q=actual%20query&date=2026-11-30&token=hidden-value"))
        let capture = WebsiteTrafficCapture()
        capture.request(target)
        capture.response(from: target, status: 200, bodyBytes: 342)
        capture.sources([
            .init(title: "Source", url: target.absoluteString, excerpt: "Public text. Contact: person@example.org.")
        ])
        var record = ChatTransferRecord(id: UUID())
        let old = try JSONEncoder().encode(record)
        XCTAssertNil(try JSONDecoder().decode(ChatTransferRecord.self, from: old).websiteTraffic)
        record.websiteTraffic = capture.traffic
        let stored = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(ChatTransferRecord.self, from: stored)
        XCTAssertEqual(decoded, record)
        XCTAssertEqual(capture.traffic.entries.map(\.kind), [.request, .response, .excerpt])
        XCTAssertEqual(capture.traffic.entries[0].text, "q = actual query\ndate = 2026-11-30")
        XCTAssertEqual(capture.traffic.entries[1].bytes, 342)
        XCTAssertTrue(capture.traffic.entries[2].text?.contains("[已隐藏]") == true)
        let wire = String(decoding: stored, as: UTF8.self)
        XCTAssertFalse(wire.contains("hidden-value"))
        XCTAssertFalse(wire.contains("person@example.org"))
    }

    @MainActor
    func testWebsiteTrafficBoundsRequestsAndKeepsResponsesSeparate() throws {
        let url = try XCTUnwrap(URL(string: "https://example.org/search?q=swift"))
        let capture = WebsiteTrafficCapture()
        for _ in 0..<25 { capture.request(url) }
        capture.response(from: url, status: 200)
        XCTAssertTrue(capture.traffic.omittedEntries)
        XCTAssertEqual(capture.traffic.entries.filter { $0.kind == .request }.count, 16)
        XCTAssertEqual(capture.traffic.entries.filter { $0.kind == .response }.count, 1)
    }
    func testMeetingWithEmailAndTrailingMailSubject() throws {
        let address = "291652438@qq.com"
        let request = "请你帮我预定一个腾讯会议大后天下午两点到三点，并且通知" + address
        XCTAssertEqual(NativeAccountTask.recognize(request), .meeting)
        XCTAssertEqual(PhoneAccountPlan.notificationRecipients(in: request), [address])
        XCTAssertEqual(PhoneAccountPlan.notificationRecipients(in: "订腾讯会议，不要通知" + address), [])
        let clause = try XCTUnwrap(PhoneAccountPlan.notificationClause(in: request))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-25T10:00:00+08:00"))
        let meeting = try XCTUnwrap(NativeAccountTask.meetingDraft(in: String(request[..<clause.lowerBound]), now: now, calendar: calendar))
        XCTAssertEqual(calendar.component(.day, from: meeting.start), 28)
        XCTAssertEqual(calendar.component(.hour, from: meeting.start), 14)
        XCTAssertEqual(calendar.component(.hour, from: try XCTUnwrap(meeting.end)), 15)
        let receipt = PhoneTencentBooking.Receipt(code: "123456789", joinURL: URL(string: "https://meeting.tencent.com/dw/example"))
        let invitation = PhoneAccountPlan.invitation(title: meeting.title, start: meeting.start, end: try XCTUnwrap(meeting.end), receipt: receipt)
        XCTAssertTrue(invitation.contains(receipt.code))
        XCTAssertTrue(invitation.contains(try XCTUnwrap(receipt.joinURL).absoluteString))
        let mail = "帮我给" + address + "发个邮件，告诉他要开会了，标题是组会邀请。"
        XCTAssertEqual(NativeAccountTask.recognize(mail), .mailSend)
        let fields = NativeAccountTask.mailFields(in: mail)
        XCTAssertEqual(fields.recipient, address)
        XCTAssertEqual(fields.subject, "组会邀请")
        XCTAssertEqual(fields.body, "要开会了")
    }

    func testPlannedInvitationUsesProviderReceiptInMCPMail() async throws {
        let planningOutput = #"{"calls":[{"name":"schedule_meeting","arguments":{"subject":"组会"}},{"name":"send_email","arguments":{"recipients":["review@example.test"],"body":"$meeting.meeting_code"}}]}"#
        let plan = try XCTUnwrap(PhoneAccountPlan.decodeCalls(Data(planningOutput.utf8)))
        XCTAssertEqual(plan.action, .meeting)
        XCTAssertEqual(plan.validatedRecipients(in: "请通知 other-review@example.test"), [])
        let captured = plan.validatedRecipients(in: "约腾讯会议，然后通知 review@example.test")
        let response = #"{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{\"status_code\":200,\"body\":{\"meeting_code\":\"987654321\",\"join_url\":\"https://meeting.tencent.com/dw/example\"}}"}]}}"#
        let booked = try PhoneTencentBooking.receipt(data: Data(response.utf8), status: 200)
        let invitation = PhoneAccountPlan.invitation(title: plan.subject, start: .now, end: .now.addingTimeInterval(3600), receipt: booked)
        var deliveries: [PhoneMailMCP.Message] = []
        let mail = PhoneMailMCP { deliveries.append($0) }
        try await mail.send(.init(recipients: captured, subject: "会议邀请：" + plan.subject, body: invitation))
        XCTAssertEqual(deliveries.count, 1)
        XCTAssertEqual(deliveries.first?.recipients, ["review@example.test"])
        XCTAssertTrue(deliveries.first?.body.contains("987654321") == true)
        XCTAssertTrue(deliveries.first?.body.contains("https://meeting.tencent.com/dw/example") == true)
    }

    func testImmediateMailDoesNotScheduleDatesInsideNaturalBody() {
        XCTAssertEqual(NativeAccountTask.phoneMailRecipients(in: "Send an email to ada@example.test and ben@example.test saying hi"),
                       ["ada@example.test", "ben@example.test"])
        for (command, body) in [
            ("帮我给 ada@example.test 发邮件，告诉她明天下午三点开会", "明天下午三点开会"),
            ("给 ada@example.test 发邮件：明天下午三点见", "明天下午三点见"),
            ("Email ada@example.test: tomorrow at 3 pm works", "tomorrow at 3 pm works"),
            ("Email ada@example.test saying tomorrow at 3 pm works", "tomorrow at 3 pm works")
        ] {
            XCTAssertEqual(NativeAccountTask.recognize(command), .mailSend)
            XCTAssertFalse(NativeAccountTask.isScheduledMail(in: command))
            let fields = NativeAccountTask.mailFields(in: command)
            XCTAssertEqual(fields.recipient, "ada@example.test")
            XCTAssertEqual(fields.body, body)
        }
    }

    func testPhoneMailMCPDispatchesOnlyConfirmedSendTool() async throws {
        for command in ["帮我用 Gmail 给 ada@example.test 发邮件", "发Gmail给 ada@example.test", "Send a Gmail to ada@example.test"] {
            XCTAssertEqual(NativeAccountTask.recognize(command), .mailSend)
        }
        XCTAssertEqual(PhoneMailSubmission.Provider.gmail.host, "smtp.gmail.com")
        var deliveries: [PhoneMailMCP.Message] = []
        let server = PhoneMailMCP { deliveries.append($0) }
        let message = PhoneMailMCP.Message(recipients: ["ada@example.test"], subject: "Review", body: "Agenda")
        for request in [
            #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"other","arguments":{}}}"#
        ] { _ = try await server.handle(Data(request.utf8)) }
        XCTAssertTrue(deliveries.isEmpty)
        try await server.send(message)
        XCTAssertEqual(deliveries, [message])
    }

    func testPhoneMailSubmitsOnlyAfterAllRecipientsAndDataAccepted() async throws {
        let account = PhoneMailSubmission.Account(provider: .enterprise, address: "from@example.test", authorizationCode: "fixture")
        let recipients = ["one@example.test", "two@example.test"]
        var replies = [220, 250, 334, 334, 235, 250, 250, 250, 354, 250]
        var commands: [String?] = []
        try await PhoneMailSubmission.send(account: account, recipients: recipients, subject: "例会", body: "明天三点") { command in
            commands.append(command)
            return replies.removeFirst()
        }
        XCTAssertTrue(replies.isEmpty)
        XCTAssertEqual(Array(commands[5...8]), ["MAIL FROM:<from@example.test>", "RCPT TO:<one@example.test>", "RCPT TO:<two@example.test>", "DATA"])
        let message = try XCTUnwrap(commands.last ?? nil)
        XCTAssertTrue(message.contains(Data("明天三点".utf8).base64EncodedString()))
        XCTAssertTrue(message.hasSuffix("\r\n."))
        XCTAssertFalse(message.contains("fixture"))
        for (sequence, expected) in [([220,250,334,334,535], PhoneMailSubmission.Failure.authorization),
                                     ([220,250,334,334,235,250,250,550], .rejected),
                                     ([220,250,334,334,235,250,250,250,354], .uncertain)] {
            var replies = sequence
            do {
                try await PhoneMailSubmission.send(account: account, recipients: recipients, subject: "Test", body: "Message") { _ in
                    guard !replies.isEmpty else { throw URLError(.networkConnectionLost) }
                    return replies.removeFirst()
                }
                XCTFail("Unexpected success")
            } catch let failure as PhoneMailSubmission.Failure { XCTAssertEqual(failure, expected) }
            XCTAssertTrue(replies.isEmpty)
        }
    }

    func testTencentBookingRequestAndProviderReceipt() throws {
        let start = Date.now.addingTimeInterval(3600)
        let request = try PhoneTencentBooking.request(subject: "Review", start: start, end: start.addingTimeInterval(1800), token: "fixture")
        XCTAssertEqual(request.url?.host, "mcp.meeting.tencent.com")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let params = try XCTUnwrap(json["params"] as? [String: Any])
        XCTAssertEqual(params["name"] as? String, "schedule_meeting")
        XCTAssertEqual((params["arguments"] as? [String: String])?["start_time"], start.ISO8601Format())
        let nested = #"{"meeting_info_list":[{"meeting_code":"123456789","join_url":"https://meeting.tencent.com/dw/fixture"}]}"#
        let data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1,
            "result": ["content": [["type": "text", "text": nested]]]])
        XCTAssertEqual(try PhoneTencentBooking.receipt(data: data, status: 200).code, "123456789")
        for status in [200, 403] {
            let envelope = try JSONSerialization.data(withJSONObject: ["status_code": status, "body": nested])
            let rpc = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1,
                "result": ["content": [["type": "text", "text": String(decoding: envelope, as: UTF8.self)]]]])
            if status == 200 {
                XCTAssertEqual(try PhoneTencentBooking.receipt(data: rpc, status: 200).code, "123456789")
            } else {
                XCTAssertThrowsError(try PhoneTencentBooking.receipt(data: rpc, status: 200))
            }
        }
        XCTAssertThrowsError(try PhoneTencentBooking.receipt(data: Data(), status: 401))
        XCTAssertThrowsError(try PhoneTencentBooking.receipt(data: Data("{}".utf8), status: 200))
    }

    func testReturnsOnlyLabelsAcrossAllPreparedTurns() throws {
        let request = [
            NativeChatTurn(role: "user", content: "密码是 fixture-password"),
            NativeChatTurn(role: "assistant", content: "请联系 demo@example.test。"),
            NativeChatTurn(role: "user", content: """
                引用：家庭住址为虚构地址。
                文档：电话 １３８ ００００ ００００
                """, jpegImages: [Data([0x01, 0x02])])
        ]
        let summary = HostPrivacyPreview.inspect(request)
        XCTAssertEqual(summary.categories, ["credential": 1, "privateInfo": 1, "email": 1, "mobile": 1])
        XCTAssertEqual(Set(summary.sources), [.history, .message, .image])
        XCTAssertEqual(summary.coverage, .partial)
        XCTAssertEqual(summary.unchecked, 1)
        XCTAssertEqual(HostPrivacyPreview.inspect(Array(request.dropLast())).coverage, .checked)

        let encoded = try JSONEncoder().encode(summary)
        let persisted = String(decoding: encoded, as: UTF8.self)
        for fixture in ["fixture-password", "demo@example.test", "虚构地址", "００００"] {
            XCTAssertFalse(persisted.contains(fixture))
        }
    }

    func testLargeRequestFlagsPartialScanAndIncludesNewestTurn() {
        let history = String(repeating: "sample ", count: 40_000) + "密码是 ignored"
        let preview = PrivacyPreviewInput([(.message, "demo@example.test"), (.history, history)]).inspect()
        XCTAssertEqual(preview.scans.map(\.coverage), [.checked, .partial])
        XCTAssertEqual(preview.summary.categories, ["email": 1])
        XCTAssertEqual(preview.summary.coverage, .partial)
        XCTAssertEqual(preview.summary.unchecked, 1)
        let selected = HostPrivacyPreview.inspect([
            NativeChatTurn(role: "user", content: history),
            NativeChatTurn(role: "user", content: "demo@example.test")
        ])
        XCTAssertEqual(selected.coverage, .checked)
        XCTAssertEqual(selected.categories, ["credential": 1, "email": 1])
    }

    func testOrdinaryTextAndDatesDoNotClaimSensitiveMatches() {
        let summary = HostPrivacyPreview.inspect([
            NativeChatTurn(role: "user", content: "明天讨论密码设置，日期为 2026-11-21。")
        ])
        XCTAssertTrue(summary.categories.isEmpty)
        XCTAssertEqual(summary.coverage, .checked)
        XCTAssertFalse(summary.sources.contains(.image))
    }

    private func values(in text: String, for scan: PrivacyScan) -> [String] {
        scan.hits.map { hit in
            (text as NSString).substring(with: NSRange(location: hit.start, length: hit.end - hit.start))
        }
    }

    func testDisplayRangesKeepExactOriginalSpellingAndExcludeLabels() {
        let text = """
            👩🏽‍💻 ガ：ＰＡＳＳＷＯＲＤ＝"演示 密码"。
            Authorization: Bearer fixture-token-only
            联系 demo@example.test 和 １３８ ００００ ００００。
            """
        let scan = PrivacyPreviewInput.scan(text, source: .draft)
        XCTAssertEqual(values(in: text, for: scan), [
            "演示 密码", "fixture-token-only", "demo@example.test", "１３８ ００００ ００００",
        ])
        XCTAssertEqual(scan.summary.categories, ["credential": 2, "email": 1, "mobile": 1])
    }

    func testOverlappingRulesProduceOneHighlight() {
        let text = "密码：demo@example.test"
        let scan = PrivacyPreviewInput.scan(text, source: .draft)
        XCTAssertEqual(values(in: text, for: scan), ["demo@example.test"])
        XCTAssertEqual(scan.hits.first?.categories, [.credential, .email])
        var masker = PrivacyMasker(destination: .cloud)
        XCTAssertEqual(masker.mask(text, source: .message), "密码：[凭据已移除]")
        XCTAssertEqual(masker.receipt, .init(destination: .cloud, removed: 1, replaced: 0))
    }

    func testExactCategoriesAndSensitiveAccountTaskParsing() {
        let request = "帮我发一封给target@example.test的邮件，我的账户是：sender@example.test，密码是：Fixture91!，发的内容是：请核对附件。"
        let scan = PrivacyDetector.scan(request, source: .message)
        let sensitive = ["target@example.test", "sender@example.test", "Fixture91!"]
        XCTAssertEqual(values(in: request, for: scan), sensitive)
        XCTAssertEqual(scan.hits.map(\.categories), [[.email], [.account, .email], [.credential]])
        for hidden in [false, true] {
            let preview = String(TransferPreview.render(request, limit: 240, hideSensitive: hidden).characters)
            for (value, label) in zip(sensitive, ["邮箱", "账号、邮箱", "密码、密钥或令牌"]) {
                XCTAssertEqual(preview.contains(value), !hidden)
                XCTAssertTrue(preview.contains("\(hidden ? "[已隐藏]" : value) [敏感：\(label)]"))
            }
        }
        var masker = PrivacyMasker(destination: .local)
        let safe = masker.mask(request, source: .message)
        XCTAssertFalse(safe.contains("Fixture91!"))
        XCTAssertTrue(safe.contains("target@example.test"))
        XCTAssertTrue(safe.contains("sender@example.test"))
        XCTAssertEqual(NativeAccountTask.recognize(request), .mailSend)
        let fields = NativeAccountTask.mailFields(in: request)
        XCTAssertEqual(fields.sender, "sender@example.test")
        XCTAssertEqual(fields.recipient, "target@example.test")
        XCTAssertEqual(fields.body, "请核对附件。")
        XCTAssertEqual(NativeAccountTask.recognize("发邮件给transfer@example.test，正文：你收到文件了吗？"), .mailSend)
        XCTAssertEqual(NativeAccountTask.recognize("帮我预约后天下午两点的腾讯会议，评审"), .meeting)
        XCTAssertNotNil(NativeAccountTask.meetingDraft(in: "帮我预约后天下午两点的腾讯会议，评审"))
        XCTAssertEqual(NativeAccountTask.recognize("帮我查一下明天上海到深圳的机票"), .flightSearch)
        XCTAssertEqual(NativeAccountTask.recognize("帮我购买明天上海到深圳的机票"), .flightPurchase)
        XCTAssertNil(NativeAccountTask.recognize("如何发送邮件？"))
    }

    func testTencentMeetingCommandKeepsClockAndDuration() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 23, hour: 12)))
        for request in ["帮我预定今晚18:00的腾讯会议", "在腾讯会议上订今天晚上六点的会议",
                        "你好，帮我预定一个今天晚上18点到腾讯会议"] {
            let draft = try XCTUnwrap(NativeAccountTask.meetingDraft(in: request, now: now, calendar: calendar))
            XCTAssertEqual(draft.title, "腾讯会议")
            XCTAssertEqual(calendar.component(.day, from: draft.start), 23)
            XCTAssertEqual(calendar.component(.hour, from: draft.start), 18)
            XCTAssertEqual(try XCTUnwrap(draft.end).timeIntervalSince(draft.start), 3600)
        }
        let request = "帮我预约明晚7:30的腾讯会议，主题：设计评审，时长45分钟"
        let draft = try XCTUnwrap(NativeAccountTask.meetingDraft(in: request, now: now, calendar: calendar))
        XCTAssertEqual(draft.title, "设计评审")
        XCTAssertEqual(calendar.component(.day, from: draft.start), 24)
        XCTAssertEqual(calendar.component(.hour, from: draft.start), 19)
        XCTAssertEqual(calendar.component(.minute, from: draft.start), 30)
        XCTAssertEqual(try XCTUnwrap(draft.end).timeIntervalSince(draft.start), 2700)
        XCTAssertNil(NativeAccountTask.recognize("如何预定今晚18:00的腾讯会议？"))
        XCTAssertNil(NativeAccountTask.recognize("打开 https://example.test"))
        XCTAssertEqual(NativeAccountTask.recognize("帮我打开 Mac 上的腾讯会议"), .openApp)
        XCTAssertEqual(NativeAccountTask.appName(in: "帮我打开 Mac 上的腾讯会议"), "腾讯会议")
    }

    func testEnglishSensitiveProseAndAccountFields() throws {
        let text = "My password is Example72! and my passport number is X1234567"
        var masker = PrivacyMasker(destination: .local)
        let scrubbed = masker.mask(text, source: .message)
        XCTAssertFalse(scrubbed.contains("Example72"))
        XCTAssertFalse(scrubbed.contains("X1234567"))
        let scan = PrivacyDetector.scan(text, source: .message)
        XCTAssertEqual(values(in: text, for: scan), ["Example72!", "X1234567"])
        XCTAssertTrue(PrivacyDetector.scan("My password is not working", source: .message).hits.isEmpty)
        XCTAssertNotNil(NativeAccountTask.mailSendTime(in: "send an email at 4:30 PM tomorrow"))
        XCTAssertNil(NativeAccountTask.mailSendTime(in: "send an email tomorrow at 4:30 PM PST"))
        let request = "Schedule an email to alice@example.test tomorrow at 3 PM, subject: Project review, body: See you at four."
        XCTAssertEqual(NativeAccountTask.recognize(request), .mailSend)
        XCTAssertTrue(NativeAccountTask.isScheduledMail(in: request))
        let fields = NativeAccountTask.mailFields(in: request)
        XCTAssertEqual(fields.recipient, "alice@example.test")
        XCTAssertEqual(fields.subject, "Project review")
        XCTAssertEqual(fields.body, "See you at four.")
        let date = try XCTUnwrap(NativeAccountTask.mailSendTime(in: request))
        XCTAssertEqual(Calendar.current.component(.hour, from: date), 15)
        let meeting = try XCTUnwrap(NativeAccountTask.meetingDraft(in: "Please book a Tencent meeting tomorrow at 3 pm to 4:30 pm, title: Review"))
        XCTAssertEqual(meeting.title, "Review")
        XCTAssertEqual(try XCTUnwrap(meeting.end).timeIntervalSince(meeting.start), 5400)
        XCTAssertNil(NativeAccountTask.recognize("How do I schedule an email?"))
    }

    func testRoomAliasAndScheduledMailRouting() {
        XCTAssertEqual(NativeAccountTask.recognize("帮我订明天下午三点的会议室"), .meeting)
        XCTAssertEqual(NativeAccountTask.recognize("明天下午三点帮我订会议室"), .meeting)
        XCTAssertNil(NativeAccountTask.recognize("如何预约会议室？"))
        XCTAssertNil(NativeAccountTask.recognize("预约线下会议室"))
        XCTAssertTrue(NativeAccountTask.isScheduledMail(in: "明晚六点给同事发邮件"))
        XCTAssertTrue(NativeAccountTask.isScheduledMail(in: "预约发邮件"))
        XCTAssertFalse(NativeAccountTask.isScheduledMail(in: "发邮件给同事，内容：明天下午三点开会"))
        XCTAssertEqual(NativeAccountTask.recognize("查今天发给我的邮件"), .mailRead)
    }

    func testExplicitTimeRangesAndNaturalMailInstructions() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 23, hour: 12)))
        let cases = [
            ("帮我预定18:15到19:45的腾讯会议", 23, 18, 15, 19, 45),
            ("你好，帮我预定明天下午两点到四点的腾讯会议，方案讨论", 24, 14, 0, 16, 0),
            ("帮我预约明晚从6点到7点半的腾讯会议", 24, 18, 0, 19, 30),
            ("预约明天上午11点至下午1点的腾讯会议", 24, 11, 0, 13, 0)
        ]
        for (request, day, startHour, startMinute, endHour, endMinute) in cases {
            let draft = try XCTUnwrap(NativeAccountTask.meetingDraft(in: request, now: now, calendar: calendar))
            let end = try XCTUnwrap(draft.end)
            XCTAssertEqual(calendar.component(.day, from: draft.start), day, request)
            XCTAssertEqual(calendar.component(.hour, from: draft.start), startHour, request)
            XCTAssertEqual(calendar.component(.minute, from: draft.start), startMinute, request)
            XCTAssertEqual(calendar.component(.hour, from: end), endHour, request)
            XCTAssertEqual(calendar.component(.minute, from: end), endMinute, request)
        }
        for request in ["帮我预定18:00到17:00的腾讯会议", "帮我预定12月1日18:00到19:00的腾讯会议"] {
            XCTAssertNil(NativeAccountTask.meetingDraft(in: request, now: now, calendar: calendar), request)
        }
        let mail = "请用sender@example.test给receiver@example.test发送邮件，主题是发货记录，正文为请核对。"
        XCTAssertEqual(NativeAccountTask.recognize(mail), .mailSend)
        let fields = NativeAccountTask.mailFields(in: mail)
        XCTAssertEqual(fields.sender, "sender@example.test")
        XCTAssertEqual(fields.recipient, "receiver@example.test")
        XCTAssertEqual(fields.subject, "发货记录")
        XCTAssertEqual(fields.body, "请核对。")
    }

    func testDetailedSensitiveIdentifierCategoriesAndExternalRedaction() {
        let text = """
        邮箱：demo@example.test，用户名：测试用户，账号：demo-account，护照号Ｐ００１２３４５６，
        身份证号：110101199001011236，手机号：+1 202 555 0114，固定电话：010-55558888 转 9
        银行账号：9876543210，银行卡号：4242 4242 4242 4242，验证码：852136，CVV：927
        员工编号：E-0016，学号：ST0029，税号：TAX123，医保卡号：MED-158，
        订单号：ORD1234，运单号：TRACK1357，合同编号：C-0016，发票号码：F-222，会议号：999123456
        """
        let scan = PrivacyDetector.scan(text, source: .message)
        let categories = scan.hits.flatMap(\.categories).map(\.displayName)
        XCTAssertEqual(categories, ["邮箱", "用户名", "账号", "护照号", "身份证号", "手机号", "固定电话",
                                    "银行账户号", "银行卡号", "验证码", "银行卡安全码", "工号", "学号",
                                    "税号", "医疗识别号", "订单号", "运单号", "合同号", "发票号", "会议号"])
        let hidden = String(TransferPreview.render(text, limit: 600, hideSensitive: true).characters)
        for category in categories { XCTAssertTrue(hidden.contains("[已隐藏] [敏感：\(category)]")) }
        var masker = PrivacyMasker(destination: .local)
        let safe = masker.mask(text, source: .message)
        XCTAssertEqual(masker.receipt.removed, 6)
        for value in ["Ｐ００１２３４５６", "110101199001011236", "9876543210", "4242 4242 4242 4242", "852136", "927"] {
            XCTAssertFalse(safe.contains(value))
        }
        XCTAssertTrue(safe.contains("demo@example.test"))
        XCTAssertTrue(safe.contains("ORD1234"))
    }

    func testPasswordsWithoutSeparatorsAreDetectedInRequestsAndQuotedReplies() {
        for (text, value) in [
            ("帮我保存一下手机密码73194628", "73194628"),
            ("我不会保存您提到的“手机密码73194628”。", "73194628"),
            ("手机密码　７３１９４６２８。", "７３１９４６２８"),
            ("锁屏口令 Demo49#。", "Demo49#"),
            ("密码是“演示用口令”", "演示用口令"),
            ("DB_PASSWORD=fixture-value", "fixture-value"),
        ] {
            let scan = PrivacyDetector.scan(text, source: .message)
            XCTAssertEqual(values(in: text, for: scan), [value], text)
            XCTAssertEqual(scan.summary.categories, ["credential": 1], text)
            let masked = TransferPreview.render(text, limit: 240, hideSensitive: true)
            XCTAssertEqual(String(masked.characters), text.replacingOccurrences(of: value, with: "[已隐藏] [敏感：密码、密钥或令牌]"))
        }
    }

    func testPasswordAdviceAndSpecificationsAreNotSensitiveValues() {
        let text = """
            密码是您账户安全的最后一道防线。
            请使用密码管理器来保存强密码。
            手机密码至少需要8位，密码1234位的说法有误。
            密码为账户提供保护。Update the password policy.
            tokenizer2.0 已启用。
            """
        let scan = PrivacyDetector.scan(text, source: .draft)
        XCTAssertTrue(scan.hits.isEmpty)
        XCTAssertTrue(scan.summary.categories.isEmpty)
    }

    func testMonitorMasksSensitiveValuesInPlaceBeforeTruncatingPreview() {
        let text = " Email: demo@example.test."
        let hidden = TransferPreview.render(text, limit: 15, hideSensitive: true)
        XCTAssertEqual(String(hidden.characters), " Email: [已隐藏] [敏感：邮箱]…")
        let visible = TransferPreview.render(text, limit: 240, hideSensitive: false)
        XCTAssertEqual(String(visible.characters), " Email: demo@example.test [敏感：邮箱].")
    }

    func testCombinedPrivacySummaryStillPersistsOnlyCategories() throws {
        let text = "Password: fixture-only demo@example.test"
        let summary = PrivacySummary.combine([
            PrivacyDetector.scan(text, source: .message).summary,
            PrivacyDetector.scan("13800000000", source: .attachmentText).summary,
            .missing(.attachmentText)
        ])
        XCTAssertEqual(summary.categories, ["credential": 1, "email": 1, "mobile": 1])
        XCTAssertEqual(summary.coverage, .partial)
        XCTAssertEqual(summary.unchecked, 1)
        let encoded = String(decoding: try JSONEncoder().encode(summary), as: UTF8.self)
        XCTAssertFalse(encoded.contains("fixture-only"))
        XCTAssertFalse(encoded.contains("demo@example.test"))
        XCTAssertFalse(encoded.contains("13800000000"))
    }

    func testUserAndModelFlowsAreOppositeAndNeverFabricateUnknownBytes() {
        var record = ChatTransferRecord(id: UUID(), source: .iPhone)
        XCTAssertEqual(record.userFlow, "本次无收发计量")
        record.sentBytes = 14
        XCTAssertEqual(record.userFlow, "上传 14 B")
        XCTAssertEqual(record.modelFlow, "下载 14 B")
        record.receivedBytes = 0
        XCTAssertEqual(record.userFlow, "上传 14 B · 下载 0 B")
        XCTAssertEqual(record.modelFlow, "上传 0 B · 下载 14 B")
    }

    func testModelDisplayUsesParameterCountAndExactPrecisionWithoutChangingIDs() {
        #if os(macOS)
        XCTAssertEqual(ModelDisplayLabel.formatted("GLM-5.3", id: "lumi-managed:dapa/glm-5.3"), "GLM-5.3")
        XCTAssertEqual(ModelDisplayLabel.formatted("DeepSeek V4 Pro · 1.6T - 参数未知 - 精度未知", id: "lumi-managed:dapa/deepseek-v4-pro"), "DeepSeek V4 Pro · 1.6T")
        XCTAssertEqual(ModelDisplayLabel.formatted("Qwen3.6-35B-A3B", id: "lumi-managed:dapa/qwen36-35b-a3b-bf16"),
                       "Qwen3.6-35B-A3B")
        #else
        XCTAssertEqual(ModelDisplayLabel.formatted("GLM-5.3", id: "lumi-managed:dapa/glm-5.3"), "GLM-5.3 743B - 8-bit")
        XCTAssertEqual(ModelDisplayLabel.formatted("DeepSeek V4 Pro · 1.6T - 参数未知 - 精度未知", id: "lumi-managed:dapa/deepseek-v4-pro"), "DeepSeek V4 Pro 1.6T - Full")
        XCTAssertEqual(ModelDisplayLabel.formatted("Qwen3.6-35B-A3B", id: "lumi-managed:dapa/qwen36-35b-a3b-bf16"),
                       "Qwen3.6 35B - Full")
        #endif
        XCTAssertEqual(ModelDisplayLabel.formatted("DeepSeek V4 Pro - 1.6T - Full"), "DeepSeek V4 Pro 1.6T - Full")
        XCTAssertEqual(ModelDisplayLabel.formatted("qwen36-35b", id: "lumi:qwen36-35b"), "Qwen3.6 35B - 4-bit")
        XCTAssertEqual(ModelDisplayLabel.formatted("Qwen 3.8 Flash-Next · 2-bit"), "Qwen3.8 Flash-Next 177B - 2-bit")
        XCTAssertEqual(ModelDisplayLabel.formatted("Example-1.7B-Q5_K_M"), "Example 1.7B - 5-bit")
        XCTAssertEqual(ModelDisplayLabel.formatted("Example 8B F16"), "Example 8B - Full")
        XCTAssertEqual(ModelDisplayLabel.formatted("Custom FTW"), "Custom")
        XCTAssertEqual(ModelDisplayLabel.formatted("Qwen3.6 - 35B - 4-bit 量化"), "Qwen3.6 量化 35B - 4-bit")
    }

    func testHostPickerUsesVerifiedFormatsBeforeNumberingIdenticalModels() {
        func model(_ id: String, _ format: String) -> NativeHostModel {
            NativeHostModel(id: id, name: "Test", location: "local", source: "lumi",
                            weightFormat: format, availability: "prepared")
        }
        let gguf = model("gguf", "GGUF")
        let source = model("source", "SafeTensors")
        let copy = model("copy", "SafeTensors")
        let labels = ModelDisplayLabel.hostPickerLabels([gguf, source, copy])
        XCTAssertEqual(labels[gguf.id], gguf.displayLabel + " · GGUF")
        XCTAssertEqual(labels[source.id], source.displayLabel + " · SafeTensors（#1）")
        XCTAssertEqual(labels[copy.id], copy.displayLabel + " · SafeTensors（#2）")
        let unknown = model("other", "unknown")
        XCTAssertEqual(unknown.selectionLabel, unknown.displayLabel)
    }

    func testModelPickerLabelsNumberOtherwiseIndistinguishableRoutes() {
        let direct = "lumi:qwen36-35b"
        let managed = "lumi-managed:dapa/qwen36-35b-a3b-4bit"
        let otherManaged = "lumi-managed:dapa/another-qwen-4bit"
        let managedFull = "lumi-managed:dapa/qwen36-35b-a3b-bf16"
        let fullLabel = "Qwen3.6 35B - Full"
        let models = [
            (id: direct, label: ModelDisplayLabel.formatted("qwen36-35b", id: direct)),
            (id: managed, label: ModelDisplayLabel.formatted("Qwen3.6 35B", id: managed, precision: "4-bit")),
            (id: managedFull, label: fullLabel),
        ]

        XCTAssertEqual(ModelDisplayLabel.pickerLabels(models), [
            direct: "Qwen3.6 35B - 4-bit（#1）",
            managed: "Qwen3.6 35B - 4-bit（#2）",
            managedFull: fullLabel,
        ])
        let extra = models + [(id: otherManaged, label: "Qwen3.6 35B - 4-bit")]
        XCTAssertEqual(ModelDisplayLabel.pickerLabels(extra), [
            direct: "Qwen3.6 35B - 4-bit（#1）",
            managed: "Qwen3.6 35B - 4-bit（#2）",
            otherManaged: "Qwen3.6 35B - 4-bit（#3）",
            managedFull: fullLabel,
        ])
        #if os(macOS)
        XCTAssertEqual(ModelDisplayLabel.pickerLabels([
            (id: direct, label: "qwen36-35b"),
            (id: managed, label: "Qwen3.6-35B-A3B-4bit"),
            (id: managedFull, label: "Qwen3.6-35B-A3B-BF16"),
        ]), [
            direct: "Qwen3.6 35B - 4-bit",
            managed: "Qwen3.6-35B-A3B-4bit",
            managedFull: "Qwen3.6-35B-A3B-BF16",
        ])
        #else
        XCTAssertEqual(ModelDisplayLabel.pickerLabels([
            (id: direct, label: "qwen36-35b"),
            (id: managed, label: "Qwen3.6-35B-A3B-4bit"),
            (id: managedFull, label: "Qwen3.6-35B-A3B-BF16"),
        ]), [
            direct: "Qwen3.6 35B - 4-bit（#1）",
            managed: "Qwen3.6 35B - 4-bit（#2）",
            managedFull: fullLabel,
        ])
        #endif
    }

    func testTimelineModelFamiliesStayShortAndUseRecordedIdentity() {
        XCTAssertEqual(ModelDisplayLabel.family("Qwen 3.8 Flash-Next · 2-bit"), "Qwen")
        XCTAssertEqual(ModelDisplayLabel.family("DeepSeek-R1-Distill-Qwen-32B"), "DeepSeek")
        XCTAssertEqual(ModelDisplayLabel.family("Workspace model", id: "lumi-managed:dapa/glm-5.3-flash"), "GLM")
        XCTAssertEqual(ModelDisplayLabel.family("GPT-OSS 20B"), "gpt-oss")
        XCTAssertNil(ModelDisplayLabel.family("Qwensomething Custom 999B", id: "workspace:private/fixture-model"))
    }

    func testExecutionLocationUsesConfirmedDeviceOrCloudEngine() {
        var record = ChatTransferRecord(id: UUID(), source: .iPhone, model: "Qwen")
        XCTAssertEqual(record.executionLocation(), "位置待确认")
        XCTAssertEqual(record.executionLocation(confirmedCloudModel: true), "云端")
        record.executedOn = .mac
        XCTAssertEqual(record.executionLocation(), "本地 Mac")
        record.executedOn = .iPhone
        XCTAssertEqual(record.executionLocation(), "本地 iPhone")
        record.executedOn = .cloud
        XCTAssertEqual(record.executionLocation(), "云端")
        record.executedOn = nil
        record.engine = "online"
        XCTAssertEqual(record.executionLocation(), "云端")
    }

    func testLegacyTransferWithoutPrivacyMetadataStillDecodes() throws {
        let json = """
        {"id":"00000000-0000-4000-8000-000000000001","source":"iPhone","executedOn":"mac",
         "state":"completed","startedAt":1,"updatedAt":2,"steps":[],"externalToolActivity":false}
        """
        let decoded = try JSONDecoder().decode(ChatTransferRecord.self, from: Data(json.utf8))
        XCTAssertNil(decoded.privacy)
        XCTAssertNil(decoded.privacyPreview)
        XCTAssertNil(decoded.privacyInspection)
        XCTAssertNil(decoded.masking)
        XCTAssertNil(decoded.workspaceOperation)
    }

    func testHistoricalPrivacyLabelsWithoutAttachmentFlagStillDecode() throws {
        let json = """
        {"categories":["credential","personal","phone","identity","companyID","membership",
                       "order","shipment","invoice","contract","insurance","vehiclePlate","vehicleID"],
         "textScanComplete":true,"containsUninspectedImages":false}
        """
        let labels = try JSONDecoder().decode(ChatTransferPrivacy.self, from: Data(json.utf8))
        XCTAssertEqual(labels.categoryTitles, ["密码、密钥或令牌", "私密字段或链接", "手机号", "身份证号",
                                               "统一社会信用代码", "会员号", "订单号", "运单号", "发票号",
                                               "合同号", "保单号", "车牌号", "车辆识别代码"])
        XCTAssertTrue(labels.textScanComplete)
        XCTAssertFalse(labels.containsUninspectedImages)
        XCTAssertFalse(labels.containsUninspectedAttachments)
    }

    func testOldReceiptRedactsSearchDetailsWithoutRewritingLocalMessagesOrDraft() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let id = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000010"))
        let file = directory.appending(component: "conversation-\(id.uuidString).json")
        // Seed the old on-disk format directly so save-time redaction cannot hide a load regression.
        let json = """
        {"version":1,"records":[{
          "id":"00000000-0000-4000-8000-000000000010","title":"Fixture","createdAt":1,"updatedAt":2,
          "modelID":"local","variantID":"test","pinned":false,"macRunWorkspaces":["workspace"],
          "messages":[
            {"id":"00000000-0000-4000-8000-000000000011","role":"user","createdAt":1,
             "answer":"demo@example.test 验证码是 482619"},
            {"id":"00000000-0000-4000-8000-000000000012","role":"assistant","createdAt":2,
             "answer":"答复 demo@example.test","transfer":{
               "id":"00000000-0000-4000-8000-000000000012","source":"iPhone","executedOn":"mac",
               "state":"completed","startedAt":1,"updatedAt":2,"externalToolActivity":true,
               "privacy":{"categories":["email","verificationCode"],"textScanComplete":false,
                          "containsUninspectedImages":true,"uninspectedAttachments":true},
               "steps":[{"id":"00000000-0000-4000-8000-000000000013","name":"web_search","at":1,
                         "status":"done","callID":"search-1","detail":"PRIVATE-QUERY","output":"PRIVATE-OUTPUT"}],
               "websiteTraffic":{"omittedEntries":false,"entries":[{
                 "id":"00000000-0000-4000-8000-000000000014","at":1,"kind":"request","site":"example.test",
                 "title":"搜索：PRIVATE-TITLE","text":"PRIVATE-TEXT","bytes":8}]}
             }}
          ]
        }]}
        """
        try Data(json.utf8).write(to: file)
        let store = ConversationStore(directory: directory)
        let loaded = await store.load(id)
        let conversation = try XCTUnwrap(loaded)
        let transfer = try XCTUnwrap(conversation.messages.last?.transfer)
        let privacy = try XCTUnwrap(transfer.privacy)
        XCTAssertEqual(privacy.categoryTitles, ["邮箱", "验证码"])
        XCTAssertFalse(privacy.textScanComplete)
        XCTAssertTrue(privacy.containsUninspectedImages)
        XCTAssertTrue(privacy.containsUninspectedAttachments)
        XCTAssertNil(transfer.privacyPreview)
        XCTAssertEqual(PrivacySummaryLabel.description(transfer.privacyInspection), "未记录")
        XCTAssertEqual(MaskingReceiptLabel.description(transfer.masking), "处理情况未确认")
        XCTAssertEqual(transfer.steps.first?.callID, "search-1")
        XCTAssertEqual(transfer.websiteTraffic?.entries.first?.bytes, 8)
        XCTAssertTrue(transfer.websiteTraffic?.legacyUnverified == true)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(transfer), as: UTF8.self).contains("PRIVATE-"))
        XCTAssertEqual(try Data(contentsOf: file), Data(json.utf8))

        let original = "demo@example.test 验证码是 482619"
        let draft = ConversationDraft(conversationID: id, text: original)
        try await store.saveDraftChanges([.init(conversationID: id, draft: draft)])
        let history = try XCTUnwrap(conversation.messages.first?.answer)
        let preview = PrivacyPreviewInput([(.draft, draft.text), (.history, history)]).inspect()
        XCTAssertTrue(preview.transmissionPreview(to: .local).contains("demo@example.test"))
        XCTAssertFalse(preview.transmissionPreview(to: .cloud).contains("demo@example.test"))
        for destination in [PrivacyDestination.local, .cloud] {
            XCTAssertFalse(preview.transmissionPreview(to: destination).contains("482619"))
        }
        try await store.save(conversation)
        let reopened = ConversationStore(directory: directory)
        let saved = await reopened.load(id)
        let drafts = await reopened.loadDrafts()
        XCTAssertEqual(drafts, [draft])
        XCTAssertEqual(saved?.messages.map(\.answer), [original, "答复 demo@example.test"])
        XCTAssertEqual(saved?.messages.last?.transfer?.privacy, privacy)
        XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("PRIVATE-"))
    }

    @MainActor
    func testWorkspaceTaskEvidencePersistsByIDWithoutRawText() throws {
        let name = "workspace-task-evidence-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let conversation = UUID()
        let workspace = NativeChatWorkspace(defaults: defaults)
        var record = ChatTransferRecord(id: UUID(), source: .iPhone)
        record.workspaceOperation = .fileUpload
        record.privacyPreview = PrivacyPreviewInput([(.workspace, "Password: fixture-only")],
                                                    missing: [.attachmentText]).inspect().summary
        workspace.recordWorkspaceTask(record, conversationID: conversation)
        record.state = .completed
        record.executedOn = .mac
        record.executionEnvironment = "Docker 工作区"
        workspace.recordWorkspaceTask(record, conversationID: conversation)

        let reopened = NativeChatWorkspace(defaults: defaults)
        XCTAssertTrue(reopened.workspaceTaskRecords(conversationID: UUID()).isEmpty)
        XCTAssertEqual(reopened.workspaceTaskRecords(conversationID: conversation), [record])
        XCTAssertEqual(record.privacyPreview?.coverage, .partial)
        XCTAssertEqual(record.privacyPreview?.unchecked, 1)
        XCTAssertEqual(record.privacyPreview?.categories, ["credential": 1])
        let saved = try XCTUnwrap(defaults.data(forKey: "dapa.native.workspace-task-transfers.v1"))
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("fixture-only"))
        reopened.removeWorkspaceTaskRecords(conversationID: conversation)
        XCTAssertTrue(NativeChatWorkspace(defaults: defaults).workspaceTaskRecords(conversationID: conversation).isEmpty)
    }

    @MainActor
    func testCompletedWorkspacePreviewsCanRecoverFromTheOriginalPairedHost() throws {
        let name = "workspace-preview-recovery-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let conversation = UUID()
        let workspace = NativeChatWorkspace(defaults: defaults)
        workspace.workspaceID = "paired-workspace"

        var booking = ChatTransferRecord(id: UUID())
        booking.workspaceTaskOriginID = "paired-workspace"
        booking.workspaceStatusFinal = true
        booking.state = .completed
        workspace.recordWorkspaceTask(booking, conversationID: conversation)
        workspace.updateTaskPreview(recordID: booking.id, request: "fixture booking", response: "fixture result")

        var legacy = ChatTransferRecord(id: UUID())
        legacy.executionEnvironment = "Mac 本机"
        legacy.state = .failed
        workspace.recordWorkspaceTask(legacy, conversationID: conversation)

        var foreign = ChatTransferRecord(id: UUID())
        foreign.workspaceTaskOriginID = "another-workspace"
        foreign.workspaceStatusFinal = true
        foreign.state = .completed
        workspace.recordWorkspaceTask(foreign, conversationID: conversation)

        var unfinished = ChatTransferRecord(id: UUID())
        unfinished.workspaceTaskOriginID = "paired-workspace"
        unfinished.workspaceStatusFinal = false
        unfinished.state = .interrupted
        workspace.recordWorkspaceTask(unfinished, conversationID: conversation)

        var meeting = ChatTransferRecord(id: UUID())
        meeting.workspaceTaskOriginID = "paired-workspace"
        meeting.workspaceOperation = .meetingSchedule
        meeting.state = .completed
        workspace.recordWorkspaceTask(meeting, conversationID: conversation)

        let reopened = NativeChatWorkspace(defaults: defaults)
        reopened.workspaceID = "paired-workspace"
        XCTAssertNil(reopened.taskPreview(booking.id))
        XCTAssertEqual(Set(reopened.finalizedWorkspaceRunIDs(conversationID: conversation,
                                                             fallbackWorkspaceID: "paired-workspace")),
                       [booking.id, legacy.id])
        XCTAssertEqual(reopened.finalizedWorkspaceRunIDs(conversationID: conversation,
                                                        fallbackWorkspaceID: "another-workspace"), [booking.id])
        XCTAssertTrue(reopened.finalizedWorkspaceRunIDs(conversationID: UUID(),
                                                       fallbackWorkspaceID: "paired-workspace").isEmpty)
    }

    func testResourceEvidencePreservesMissingAndZeroValues() throws {
        let snapshot = try JSONDecoder().decode(NativeResourceSnapshot.self, from: Data("""
            {"state":"stale","at":"2026-11-21T12:00:00.000Z",
             "metrics":[{"key":"cpu","value":0,"unit":"%"}],"thermal":null}
            """.utf8))
        XCTAssertEqual(snapshot.state, .stale)
        XCTAssertNotNil(snapshot.sampledAt)
        XCTAssertEqual(snapshot.value("cpu", unit: "%"), 0)
        XCTAssertNil(snapshot.value("cpu", unit: "GB"))
        XCTAssertNil(snapshot.value("disk", unit: "%"))
    }
}
