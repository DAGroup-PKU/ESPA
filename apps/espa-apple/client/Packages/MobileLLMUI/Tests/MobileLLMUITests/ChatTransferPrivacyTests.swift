// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation
import XCTest
@testable import MobileLLMUI

final class ChatTransferPrivacyTests: XCTestCase {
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
        let summary = ChatTransferPrivacy.inspecting(request)
        XCTAssertEqual(summary.categories, [.credential, .personal, .email, .phone])
        XCTAssertTrue(summary.textScanComplete)
        XCTAssertTrue(summary.containsUninspectedImages)

        let encoded = try JSONEncoder().encode(summary)
        let persisted = String(decoding: encoded, as: UTF8.self)
        for fixture in ["fixture-password", "demo@example.test", "虚构地址", "００００"] {
            XCTAssertFalse(persisted.contains(fixture))
        }
    }

    func testLargeRequestFlagsPartialScanAndIncludesNewestTurn() {
        let summary = ChatTransferPrivacy.inspecting([
            NativeChatTurn(role: "user", content: String(repeating: "sample ", count: 40_000) + "密码是 ignored"),
            NativeChatTurn(role: "user", content: "demo@example.test")
        ])
        XCTAssertFalse(summary.textScanComplete)
        XCTAssertEqual(summary.categories, [.email])
    }

    func testOrdinaryTextAndDatesDoNotClaimSensitiveMatches() {
        let summary = ChatTransferPrivacy.inspecting([
            NativeChatTurn(role: "user", content: "明天讨论密码设置，日期为 2026-11-21。")
        ])
        XCTAssertTrue(summary.categories.isEmpty)
        XCTAssertFalse(summary.containsUninspectedImages)
    }

    func testDisplayRangesKeepExactOriginalSpellingAndExcludeLabels() {
        let text = """
            👩🏽‍💻 ガ：ＰＡＳＳＷＯＲＤ＝"演示 密码"。
            Authorization: Bearer fixture-token-only
            联系 demo@example.test 和 １３８ ００００ ００００。
            """
        let ranges = ChatTransferPrivacy.sensitiveRanges(in: text)
        XCTAssertEqual(ranges.map { String(text[$0]) }, [
            "演示 密码", "fixture-token-only", "demo@example.test", "１３８ ００００ ００００",
        ])
        XCTAssertEqual(ChatTransferPrivacy.inspectingText(text).categories, [.credential, .email, .phone])
    }

    func testOverlappingRulesProduceOneHighlight() {
        let text = "密码：demo@example.test"
        XCTAssertEqual(ChatTransferPrivacy.sensitiveRanges(in: text).map { String(text[$0]) }, ["demo@example.test"])
        XCTAssertEqual(ChatTransferPrivacy.inspectingText(text).categories, [.credential, .email])
    }

    func testExactCategoriesAndSensitiveAccountTaskParsing() {
        let request = "帮我发一封给target@example.test的邮件，我的账户是：sender@example.test，密码是：Fixture91!，发的内容是：请核对附件。"
        let visible = ChatTransferPrivacy.previewSegments(in: request, hideSensitive: false)
        XCTAssertEqual(visible.filter(\.isSensitive).map(\.text), ["target@example.test", "sender@example.test", "Fixture91!"])
        XCTAssertEqual(visible.compactMap(\.category), ["邮箱", "账号", "密码"])
        let hidden = ChatTransferPrivacy.previewSegments(in: request, hideSensitive: true)
        XCTAssertEqual(hidden.compactMap(\.category), ["邮箱", "账号", "密码"])
        XCTAssertFalse(hidden.map(\.text).joined().contains("Fixture91!"))
        let safe = ChatTransferPrivacy.externalTaskText(request)
        XCTAssertFalse(safe.contains("Fixture91!"))
        XCTAssertTrue(safe.contains("target@example.test"))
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
        let scrubbed = ChatTransferPrivacy.externalTaskText(text)
        XCTAssertFalse(scrubbed.contains("Example72"))
        let ranges = ChatTransferPrivacy.sensitiveRanges(in: text).map { String(text[$0]) }
        XCTAssertTrue(ranges.contains("X1234567"), "\(ranges)")
        XCTAssertEqual(ChatTransferPrivacy.sensitiveRanges(in: "My password is not working").count, 0)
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
        let categories = ChatTransferPrivacy.previewSegments(in: text, hideSensitive: true, limit: 600)
            .compactMap(\.category)
        XCTAssertEqual(categories, ["邮箱", "用户名", "账号", "护照号", "身份证号", "手机号", "固定电话",
                                    "银行账户号", "银行卡号", "验证码", "银行卡安全码", "工号", "学号",
                                    "税号", "医疗识别号", "订单号", "运单号", "合同号", "发票号", "会议号"])
        let safe = ChatTransferPrivacy.externalTaskText(text)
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
            XCTAssertEqual(ChatTransferPrivacy.sensitiveRanges(in: text).map { String(text[$0]) }, [value], text)
            XCTAssertEqual(ChatTransferPrivacy.inspectingText(text).categories, [.credential], text)
            let masked = ChatTransferPrivacy.previewSegments(in: text, hideSensitive: true)
            XCTAssertEqual(masked.map(\.text).joined(), text.replacingOccurrences(of: value, with: "[已隐藏]"))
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
        XCTAssertTrue(ChatTransferPrivacy.sensitiveRanges(in: text).isEmpty)
        XCTAssertTrue(ChatTransferPrivacy.inspectingText(text).categories.isEmpty)
    }

    func testMonitorMasksSensitiveValuesInPlaceBeforeTruncatingPreview() throws {
        let text = " Email: demo@example.test."
        let hidden = ChatTransferPrivacy.previewSegments(in: text, hideSensitive: true, limit: 15)
        XCTAssertEqual(hidden.map(\.text).joined(), " Email: [已隐藏]…")
        XCTAssertEqual(hidden.filter(\.isSensitive).map(\.text), ["[已隐藏]"])

        let visible = ChatTransferPrivacy.previewSegments(in: text, hideSensitive: false)
        XCTAssertEqual(visible.map(\.text).joined(), text)
        XCTAssertEqual(visible.filter(\.isSensitive).map(\.text), ["demo@example.test"])
    }

    func testCombinedPrivacySummaryStillPersistsOnlyCategories() throws {
        let text = "Password: fixture-only demo@example.test"
        let summary = ChatTransferPrivacy.inspectingText(text)
            .including(.inspectingText("13800000000", uninspectedAttachments: true))
        XCTAssertEqual(summary.categories, [.credential, .email, .phone])
        XCTAssertTrue(summary.containsUninspectedAttachments)
        let encoded = String(decoding: try JSONEncoder().encode(summary), as: UTF8.self)
        XCTAssertFalse(encoded.contains("fixture-only"))
        XCTAssertFalse(encoded.contains("demo@example.test"))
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
        XCTAssertEqual(ModelDisplayLabel.formatted("GLM-5.3", id: "lumi-managed:dapa/glm-5.3"), "GLM-5.3 743B - 8-bit")
        XCTAssertEqual(ModelDisplayLabel.formatted("DeepSeek V4 Pro · 1.6T - 参数未知 - 精度未知", id: "lumi-managed:dapa/deepseek-v4-pro"), "DeepSeek V4 Pro 1.6T - Full")
        XCTAssertEqual(ModelDisplayLabel.formatted("DeepSeek V4 Pro - 1.6T - Full"), "DeepSeek V4 Pro 1.6T - Full")
        XCTAssertEqual(ModelDisplayLabel.formatted("Qwen3.6-35B-A3B", id: "lumi-managed:dapa/qwen36-35b-a3b-bf16"),
                       "Qwen3.6 35B - Full")
        XCTAssertEqual(ModelDisplayLabel.formatted("qwen36-35b", id: "lumi:qwen36-35b"), "Qwen3.6 35B - 4-bit")
        XCTAssertEqual(ModelDisplayLabel.formatted("Qwen 3.8 Flash-Next · 2-bit"), "Qwen3.8 Flash-Next 177B - 2-bit")
        XCTAssertEqual(ModelDisplayLabel.formatted("Example-1.7B-Q5_K_M"), "Example 1.7B - 5-bit")
        XCTAssertEqual(ModelDisplayLabel.formatted("Example 8B F16"), "Example 8B - Full")
        XCTAssertEqual(ModelDisplayLabel.formatted("Custom FTW"), "Custom")
        XCTAssertEqual(ModelDisplayLabel.formatted("Qwen3.6 - 35B - 4-bit 量化"), "Qwen3.6 量化 35B - 4-bit")
    }

    func testModelPickerLabelsNumberOtherwiseIndistinguishableRoutes() {
        let direct = "lumi:qwen36-35b"
        let managed = "lumi-managed:dapa/qwen36-35b-a3b-4bit"
        let otherManaged = "lumi-managed:dapa/another-qwen-4bit"
        let managedFull = "lumi-managed:dapa/qwen36-35b-a3b-bf16"
        let fullLabel = "Qwen3.6 35B - Full"
        let models = [
            (id: direct, label: ModelDisplayLabel.formatted("qwen36-35b", id: direct)),
            (id: managed, label: ModelDisplayLabel.formatted("Qwen3.6-35B-A3B", id: managed)),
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
        XCTAssertEqual(ModelDisplayLabel.pickerLabels([
            (id: direct, label: "qwen36-35b"),
            (id: managed, label: "Qwen3.6-35B-A3B-4bit"),
            (id: managedFull, label: "Qwen3.6-35B-A3B-BF16"),
        ]), [
            direct: "Qwen3.6 35B - 4-bit（#1）",
            managed: "Qwen3.6 35B - 4-bit（#2）",
            managedFull: fullLabel,
        ])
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
        var transfer = ChatTransferRecord(id: UUID(), source: .iPhone)
        transfer.executedOn = .mac
        let previousVersion = try JSONEncoder().encode(transfer)
        let decoded = try JSONDecoder().decode(ChatTransferRecord.self, from: previousVersion)
        XCTAssertNil(decoded.privacy)
        XCTAssertNil(decoded.workspaceOperation)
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
        record.privacy = .inspectingText("Password: fixture-only", uninspectedAttachments: true)
        workspace.recordWorkspaceTask(record, conversationID: conversation)
        record.state = .completed
        record.executedOn = .mac
        record.executionEnvironment = "Docker 工作区"
        workspace.recordWorkspaceTask(record, conversationID: conversation)

        let reopened = NativeChatWorkspace(defaults: defaults)
        XCTAssertTrue(reopened.workspaceTaskRecords(conversationID: UUID()).isEmpty)
        XCTAssertEqual(reopened.workspaceTaskRecords(conversationID: conversation), [record])
        XCTAssertTrue(record.privacy?.containsUninspectedAttachments == true)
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
