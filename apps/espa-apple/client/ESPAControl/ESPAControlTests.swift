// SPDX-License-Identifier: MIT
// Activation and coordinate input adapted from rounak/PhoneAgent (4f0e201).
import XCTest
import Foundation
import UserNotifications

final class ESPAControlTests: XCTestCase {
    private let agent = PhoneAgent()
    private var server: SimulatorRPCServer?
    private var bridgeToken: String?
    private var target: XCUIApplication?
    private var targetID = ""
    private var references: [String: XCUIElement] = [:]

    /// The signed test host owns UI automation. The ESPA app owns user interaction and inference.
    @MainActor func testServePhoneControl() async throws {
        continueAfterFailure = false
        let receipt = URL.documentsDirectory.appendingPathComponent("service-started.txt")
        try Date.now.formatted(.iso8601).write(to: receipt, atomically: true, encoding: .utf8)
        let assistant = XCUIApplication(bundleIdentifier: "app.dapa.personal")
        assistant.activate()
        agent.app = assistant
        UNUserNotificationCenter.current().delegate = agent
        defer { server?.stop() }
        if let verification = ProcessInfo.processInfo.environment["ESPA_VERIFY_CONTROL_SUITE"] {
            if verification == "1" || verification == "settings" {
                verifyMirroringLockScreen()
                NSLog("ESPA_CONTROL_CHECK mirroring_classifier passed")
                try await verifySettings()
                NSLog("ESPA_CONTROL_CHECK settings_navigation_and_ocr passed")
            }
            if verification == "1" || verification == "gestures" {
                try verifyGestures()
                NSLog("ESPA_CONTROL_CHECK gestures_and_text passed")
            }
            if verification == "1" || verification == "bridge" {
                try await verifyExternalBridge()
                NSLog("ESPA_CONTROL_CHECK external_bridge passed")
            }
            if verification == "third_party" {
                try verifyThirdParty()
                NSLog("ESPA_CONTROL_CHECK third_party_app passed")
            }
            return
        }
        if ProcessInfo.processInfo.environment["ESPA_VERIFY_SETTINGS_TASK"] == "1" {
            Task { @MainActor in
                do {
                    let id = try agent.enqueue(prompt: "打开设置的通用，再打开关于本机，读取并告诉我 iOS 版本号。", bundle: "com.apple.Preferences")
                    for _ in 0..<240 {
                        try await Task.sleep(for: .seconds(1))
                        if let result = try PhoneControlMailbox.read(PhoneControlMailbox.PromptResult.self, from: "promptResult"), result.id == id {
                            NSLog("ESPA_SETTINGS_TASK_RESULT %@", result.result)
                            return
                        }
                    }
                    NSLog("ESPA_SETTINGS_TASK_TIMEOUT")
                } catch { NSLog("ESPA_SETTINGS_TASK_ERROR %@", error.localizedDescription) }
            }
        }
        while !Task.isCancelled {
            if let command = try PhoneControlMailbox.read(PhoneControlMailbox.Command.self, from: "command") {
                try PhoneControlMailbox.remove("command")
                if command.deadline > Date.now {
                    let reply: PhoneControlMailbox.Reply
                    do {
                        let args = try JSONSerialization.jsonObject(with: command.parameters) as? [String: Any] ?? [:]
                        let result: [String: Any]
                        if command.method == "notify" {
                            try await agent.notify(args)
                            result = ["ok": true]
                        } else if command.method == "bridge_on" {
                            result = try await startBridge()
                        } else { result = try handle(command.method, args) }
                        if ProcessInfo.processInfo.environment["ESPA_VERIFY_SETTINGS_TASK"] == "1", command.method == "page_source" || command.method == "screen_text" {
                            let view = (result["source"] as? String ?? "") + (result["items"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }.joined(separator: " ")
                            NSLog("ESPA_SETTINGS_OBSERVATION %@ length=%d general=%d about=%d version=%d", command.method, view.count,
                                  view.contains("通用") || view.contains("General") ? 1 : 0, view.contains("关于本机") || view.contains("About") ? 1 : 0,
                                  view.contains("iOS 版本") || view.contains("iOS Version") ? 1 : 0)
                        }
                        reply = .init(id: command.id, result: try JSONSerialization.data(withJSONObject: result), error: nil)
                    } catch { reply = .init(id: command.id, result: nil, error: error.localizedDescription) }
                    try PhoneControlMailbox.write(reply, to: "reply")
                }
            }
            try await Task.sleep(for: .milliseconds(150))
        }
    }

    #if targetEnvironment(simulator)
    func testMirroringLockScreenIsDistinguishedFromAppText() { verifyMirroringLockScreen() }
    @MainActor func testGesturesAndTextEntry() throws { try verifyGestures() }
    @MainActor func testExternalBridge() async throws { try await verifyExternalBridge() }
    @MainActor func testObserveTapAndReadSettings() async throws { try await verifySettings() }
    #endif

    private func verifyMirroringLockScreen() {
        XCTAssertTrue(PhoneScreenText.isMirroringLockScreen([
            ["label": "iPhone in Use"], ["label": "This iPhone is being used from a Mac."]
        ]))
        XCTAssertFalse(PhoneScreenText.isMirroringLockScreen([
            ["label": "iPhone in Use"], ["label": "General"]
        ]))
    }

    @MainActor private func verifyGestures() throws {
        let app = XCUIApplication(bundleIdentifier: "app.dapa.personal")
        app.open(URL(string: "dapa://phone-control")!)
        _ = try handle("launch_app", ["bundle_id": "app.dapa.personal"])
        let field = app.textFields["目标 App 的 Bundle ID"]
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        func visibleFieldRect() throws -> String {
            let tree = try XCTUnwrap(try handle("page_source", [:])["source"] as? String)
            let line = try XCTUnwrap(tree.components(separatedBy: .newlines).first {
                $0.contains("TextField") && ($0.contains("com.apple.Preferences") || $0.contains("目标 App 的 Bundle ID"))
            })
            return try XCTUnwrap(line.range(of: #"\{\{.*?\}\}"#, options: .regularExpression).map { String(line[$0]) })
        }
        _ = try handle("enterText", ["coordinate": try visibleFieldRect(), "text": "probe"])
        XCTAssertTrue((field.value as? String)?.contains("probe") == true)
        _ = try handle("tapElement", ["coordinate": try visibleFieldRect(), "longPress": true])
        let frame = app.frame
        for direction in ["up", "down", "left", "right"] {
            _ = try handle("swipe", ["x": Double(frame.midX), "y": Double(frame.midY), "direction": direction])
        }
        _ = try handle("scroll", ["x": Double(frame.midX), "y": Double(frame.midY), "distanceX": 0.0, "distanceY": -120.0])
        XCTAssertEqual(app.state, .runningForeground)
    }

    @MainActor private func verifyThirdParty() throws {
        let id = "com.tencent.tencentmeeting"
        _ = try handle("launch_app", ["bundle_id": id])
        let app = try XCTUnwrap(target)
        XCTAssertEqual(app.state, .runningForeground)
        let observation = try handle("page_source", [:])
        XCTAssertEqual(observation["bundle_id"] as? String, id)
        if (observation["source"] as? String ?? "").isEmpty {
            let screenshot = try handle("screen_text", [:])
            let items = try XCTUnwrap(screenshot["items"] as? [[String: Any]])
            XCTAssertFalse(items.isEmpty, "Third-party app did not return an accessible screen")
        }
        _ = try handle("page", ["direction": "down"])
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertEqual(try handle("page_source", [:])["bundle_id"] as? String, id)
    }

    @MainActor private func verifyExternalBridge() async throws {
        let assistant = XCUIApplication(bundleIdentifier: "app.dapa.personal")
        assistant.activate()
        agent.app = assistant
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        defer { stopBridge(); assistant.activate() }
        let started = try await startBridge()
        let token = try XCTUnwrap(started["token"] as? String)
        let connection = URLSession.shared.streamTask(withHostName: "127.0.0.1", port: 45678)
        connection.resume()
        defer { connection.cancel() }
        func call(_ method: String, _ params: [String: Any], key: String) async throws -> [String: Any] {
            var bytes = try JSONSerialization.data(withJSONObject: ["id": 1, "method": method, "params": params, "token": key])
            bytes.append(10)
            try await connection.write(bytes, timeout: 5)
            var data = Data()
            while data.last != 10 && data.count < 16_000_000 {
                let (chunk, eof) = try await connection.readData(ofMinLength: 1, maxLength: 65536, timeout: 8)
                if let chunk { data.append(chunk) }
                if eof { break }
            }
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        let denied = try await call("get_tree", [:], key: "invalid")
        XCTAssertNotNil(denied["error"])
        let opened = try await call("open_app", ["bundle_identifier": "com.apple.Preferences"], key: token)
        XCTAssertNotNil(opened["result"])
        XCTAssertEqual(settings.state, .runningForeground)
        let response = try await call("get_context", [:], key: token)
        let payload = try XCTUnwrap(response["result"] as? [String: Any])
        XCTAssertFalse((payload["tree"] as? String ?? "").isEmpty)
        let png = try XCTUnwrap(Data(base64Encoded: payload["screenshot_base64"] as? String ?? ""))
        XCTAssertEqual(Array(png.prefix(4)), [137, 80, 78, 71])
        let rejected = try await call("set_api_key", ["api_key": "fixture"], key: token)
        XCTAssertNotNil(rejected["error"])
        let invalidTap = try await call("tap", ["x": -1, "y": -1], key: token)
        XCTAssertNotNil(invalidTap["error"])
        let submitByText = try await call("enter_text", ["coordinate": "{{0, 0}, {10, 10}}", "text": "fixture\n"], key: token)
        XCTAssertNotNil(submitByText["error"])
        let stopped = try await call("stop", [:], key: token)
        XCTAssertNotNil(stopped["result"])
    }

    @MainActor private func verifySettings() async throws {
        _ = try handle("launch_app", ["bundle_id": "com.apple.Preferences"])
        try await Task.sleep(for: .seconds(1))
        if let app = target {
            for _ in 0..<4 {
                let back = app.buttons["BackButton"].firstMatch
                guard back.exists else { break }
                let previous = back.label
                back.tap()
                let change = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    !back.exists || back.label != previous
                }, object: nil)
                await fulfillment(of: [change], timeout: 3)
            }
        }
        let initial = try handle("page_source", [:])
        XCTAssertEqual(initial["bundle_id"] as? String, "com.apple.Preferences")
        let root = try XCTUnwrap(initial["source"] as? String)
        let label = root.contains("General") ? "General" : "通用"
        var found = try handle("find_element", ["element_id": label])
        for _ in 0..<3 where found["exists"] as? Bool != true {
            _ = try handle("page", ["direction": "down"])
            found = try handle("find_element", ["element_id": label])
        }
        let ref = try XCTUnwrap(found["ref"] as? String)
        _ = try handle("tap", ["ref": ref])
        try await Task.sleep(for: .milliseconds(500))
        let next = try XCTUnwrap(try handle("page_source", [:])["source"] as? String)
        XCTAssertNotEqual(root, next)
        XCTAssertTrue(next.contains("About") || next.contains("关于本机"))
        XCTAssertThrowsError(try handle("tap", ["ref": ref]))
        let about = try XCTUnwrap(next.components(separatedBy: .newlines).first {
            $0.contains("label: 'About'") || $0.contains("label: '关于本机'")
        })
        let start = try XCTUnwrap(about.range(of: "{{"))
        let end = try XCTUnwrap(about[start.lowerBound...].range(of: "}}"))
        let rect = String(about[start.lowerBound..<end.upperBound])
        _ = try handle("tapElement", ["coordinate": rect, "count": 1])
        try await Task.sleep(for: .milliseconds(500))
        let details = try XCTUnwrap(try handle("page_source", [:])["source"] as? String)
        XCTAssertTrue(details.contains("iOS Version") || details.contains("iOS 版本"))
        XCTAssertThrowsError(try handle("scroll", ["x": -1.0, "y": -1.0, "distanceX": 1.0, "distanceY": 0.0]))
        let ocr = try XCTUnwrap(try handle("screen_text", [:])["items"] as? [[String: Any]])
        XCTAssertFalse(ocr.isEmpty)
    }
    @MainActor private func handle(_ method: String, _ args: [String: Any]) throws -> [String: Any] {
        if method == "status" { return ["ready": true, "token": bridgeToken ?? ""] }
        if method == "voice_prompt" {
            guard let text = args["prompt"] as? String, let bundle = args["bundle"] as? String else {
                throw PhoneAgent.Error.invalidParams("缺少语音任务或目标 App。")
            }
            let id = try agent.enqueue(prompt: text, bundle: bundle)
            return ["id": id.uuidString]
        }
        if method == "bridge_off" {
            stopBridge()
            return ["ready": true]
        }
        if method == "focus_assistant" || method == "resume_target" {
            guard let target, targetID == args["bundle_id"] as? String else { throw PhoneAgent.Error.noAppFound }
            let assistant = XCUIApplication(bundleIdentifier: "app.dapa.personal")
            let from = method == "focus_assistant" ? target : assistant
            let to = method == "focus_assistant" ? assistant : target
            guard from.state == .runningForeground else { throw PhoneControlMailbox.Failure(message: "前台 App 已改变，任务已停止。") }
            to.activate()
            guard to.wait(for: .runningForeground, timeout: 5) else { throw PhoneControlMailbox.Failure(message: "目标界面未就绪。") }
            return ["ready": true]
        }
        if method == "launch_app" {
            guard let id = args["bundle_id"] as? String,
                  id.range(of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil else {
                throw PhoneControlMailbox.Failure(message: "App 标识无效。")
            }
            let app = XCUIApplication(bundleIdentifier: id)
            app.activate()
            guard app.wait(for: .runningForeground, timeout: 6) else {
                throw PhoneControlMailbox.Failure(message: "目标 App 未进入前台。")
            }
            target = app
            targetID = id
            references.removeAll()
            return ["bundle_id": id]
        }
        guard let target, target.state == .runningForeground else {
            throw PhoneControlMailbox.Failure(message: "目标 App 已离开前台。")
        }
        if let expected = args["bundle_id"] as? String, expected != targetID {
            throw PhoneControlMailbox.Failure(message: "目标 App 已改变，任务已停止。")
        }
        switch method {
        case "page_source":
            references.removeAll()
            let tree = try PhoneScreenText.visibleTree(target)
            let labels = tree.components(separatedBy: "label:").count - 1
            return ["source": tree, "bundle_id": targetID, "channel": ["recommended": labels < 4 ? "ocr" : "tree"]]
        case "screen_text":
            let items = try PhoneScreenText.read(target)
            if PhoneScreenText.isMirroringLockScreen(items) {
                return ["items": [], "blocked_by": "mirroring_lock_screen"]
            }
            return ["items": items]
        case "find_element":
            guard let label = args["element_id"] as? String else { break }
            let matches = target.descendants(matching: .any).matching(NSPredicate(format: "label == %@ OR identifier == %@", label, label))
                .allElementsBoundByIndex.filter { $0.isHittable }
            let hit: XCUIElement
            if matches.count == 1, let single = matches.first {
                hit = single
            } else {
                // A Settings row can expose the same label on both the button and its text.
                // Coalesce only a single actionable parent with fully contained leaf labels.
                let parents = matches.filter { [.button, .cell, .link].contains($0.elementType) }
                guard parents.count == 1, let parent = parents.first,
                      matches.allSatisfy({ element in
                          if [.button, .cell, .link].contains(element.elementType) { return true }
                          return [.staticText, .image].contains(element.elementType) && parent.frame.contains(element.frame)
                      }) else { return ["exists": !matches.isEmpty, "match_count": matches.count] }
                hit = parent
            }
            let ref = UUID().uuidString
            references = [ref: hit]
            return ["exists": true, "match_count": 1, "ref": ref]
        case "tap":
            if let ref = args["ref"] as? String, let hit = references.removeValue(forKey: ref), hit.isHittable {
                hit.tap()
            } else if let x = args["x"] as? Double, let y = args["y"] as? Double,
                      target.frame.contains(CGPoint(x: x, y: y)) {
                let root = target.coordinate(withNormalizedOffset: .zero)
                root.withOffset(CGVector(dx: x - target.frame.minX, dy: y - target.frame.minY)).tap()
            } else { break }
            return ["tapped": true]
        case "tapElement", "enterText":
            guard let rect = args["coordinate"] as? String, rect.hasPrefix("{{"), rect.hasSuffix("}}"),
                  try PhoneScreenText.visibleTree(target).contains(rect) else { break }
            let frame = NSCoder.cgRect(for: rect)
            let point = try coordinate(frame.midX, frame.midY, in: target)
            if method == "enterText" {
                guard let text = args["text"] as? String, !text.isEmpty,
                      text.rangeOfCharacter(from: .newlines) == nil else { break }
                point.tap()
                guard target.keyboards.firstMatch.waitForExistence(timeout: 2) else { break }
                target.typeText(text)
            } else if args["longPress"] as? Bool == true {
                point.press(forDuration: 0.5)
            } else {
                let count = args["count"] as? Int ?? 1
                guard (1...3).contains(count) else { break }
                if count == 2 { point.doubleTap() } else { for _ in 0..<count { point.tap() } }
            }
            return ["performed": true]
        case "scroll", "swipe":
            guard let x = args["x"] as? Double, let y = args["y"] as? Double else { break }
            let from = try coordinate(x, y, in: target)
            let delta: (Double, Double)
            if method == "swipe" {
                switch args["direction"] as? String {
                case "up": delta = (0, -100)
                case "down": delta = (0, 100)
                case "left": delta = (-100, 0)
                case "right": delta = (100, 0)
                default: throw PhoneControlMailbox.Failure(message: "滑动方向无效。")
                }
            } else {
                guard let dx = args["distanceX"] as? Double, let dy = args["distanceY"] as? Double else { break }
                delta = (dx, dy)
            }
            let end = try coordinate(x + delta.0, y + delta.1, in: target)
            from.press(forDuration: method == "scroll" ? 0 : 0.1, thenDragTo: end)
            return ["performed": true]
        case "page":
            switch args["direction"] as? String {
            case "up": target.swipeDown()
            case "down": target.swipeUp()
            default: throw PhoneControlMailbox.Failure(message: "无效翻页方向。")
            }
            return ["paged": true]
        case "type":
            guard let text = args["text"] as? String, !text.isEmpty, !text.contains("\n"), !text.contains("\r"),
                  target.keyboards.firstMatch.exists else { break }
            target.typeText(text)
            return ["typed": true]
        default: break
        }
        throw PhoneControlMailbox.Failure(message: "该动作不可用，或目标界面已经改变。")
    }

    @MainActor private func startBridge() async throws -> [String: Any] {
        if let bridgeToken { return ["token": bridgeToken] }
        let token = UUID().uuidString
        let listener = try SimulatorRPCServer(token: token, onStop: { [weak self] in
            Task { @MainActor in
                guard self?.bridgeToken == token else { return }
                self?.stopBridge()
            }
        }, commandHandler: { [weak self] method, parameters in
            try await MainActor.run {
                guard let self, self.bridgeToken == token else { throw PhoneAgent.Error.serverShutDown }
                return try self.agent.handleRPC(method: method, parameters: parameters)
            }
        })
        do {
            try await listener.start()
            try Task.checkCancellation()
            server = listener
            bridgeToken = token
            return ["token": token]
        } catch {
            listener.stop()
            throw error
        }
    }

    @MainActor private func stopBridge() {
        bridgeToken = nil
        server?.stop()
        server = nil
    }

    @MainActor private func coordinate(_ x: Double, _ y: Double, in app: XCUIApplication) throws -> XCUICoordinate {
        guard x.isFinite, y.isFinite, app.frame.contains(CGPoint(x: x, y: y)) else {
            throw PhoneControlMailbox.Failure(message: "坐标超出目标 App。")
        }
        return app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: x - app.frame.minX, dy: y - app.frame.minY))
    }
}
