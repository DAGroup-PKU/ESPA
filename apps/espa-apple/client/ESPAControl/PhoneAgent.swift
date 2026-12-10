// SPDX-License-Identifier: MIT
// Adapted from rounak/PhoneAgent 4f0e201. See client/ThirdParty/PhoneAgent/LICENSE.
//
//  PhoneAgent.swift
//  PhoneAgent
//
//  Created by Rounak Jain on 5/31/25.
//

import CoreGraphics
import Foundation
import notify
import UserNotifications
import XCTest

enum SwipeDirection: String { case up, down, left, right }

final class PhoneAgent: NSObject, UNUserNotificationCenterDelegate {
    var app: XCUIApplication?
    var currentBundle = "com.apple.Preferences"
    @discardableResult @MainActor func enqueue(prompt: String, bundle: String) throws -> UUID {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Error.invalidParams("Empty prompt") }
        if let old = try PhoneControlMailbox.read(PhoneControlMailbox.Prompt.self, from: "prompt"), old.expires > Date() {
            throw Error.invalidParams("A phone task is already pending")
        }
        let id = UUID()
        try PhoneControlMailbox.write(PhoneControlMailbox.Prompt(id: id, text: prompt, bundle: bundle, expires: Date().addingTimeInterval(60)), to: "prompt")
        let assistant = XCUIApplication(bundleIdentifier: "app.dapa.personal")
        if assistant.state != .runningForeground { assistant.activate() }
        notify_post(PhoneControlMailbox.promptNotification)
        return id
    }

    @MainActor func notify(_ args: [String: Any]) async throws {
        let center = UNUserNotificationCenter.current()
        guard try await center.requestAuthorization(options: [.alert, .sound]) else { return }
        let action = UNTextInputNotificationAction(identifier: "followup", title: "继续提问", options: [.authenticationRequired], textInputButtonTitle: "发送", textInputPlaceholder: "下一步做什么？")
        center.setNotificationCategories([UNNotificationCategory(identifier: "espa.phone", actions: [action], intentIdentifiers: [])])
        let content = UNMutableNotificationContent()
        content.title = "ESPA 手机任务"
        content.body = args["result"] as? String ?? ""
        content.categoryIdentifier = "espa.phone"
        content.userInfo = args
        try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        guard let reply = response as? UNTextInputNotificationResponse, response.actionIdentifier == "followup" else { completionHandler(); return }
        let info = response.notification.request.content.userInfo
        let context = [info["goal"], info["result"]].compactMap { $0 as? String }.joined(separator: "\n")
        let bundle = info["bundle"] as? String ?? "com.apple.Preferences"
        Task { @MainActor in
            defer { completionHandler() }
            do { try enqueue(prompt: "之前的任务和结果：\n" + context + "\n用户追问：" + reply.userText, bundle: bundle) }
            catch { NSLog("ESPA follow-up: %@", error.localizedDescription) }
        }
    }
}

extension PhoneAgent {
    enum Error: Swift.Error, LocalizedError {
        case invalidCommand(String)
        case invalidParams(String)
        case noAppFound
        case serverShutDown

        var errorDescription: String? {
            switch self {
            case .invalidCommand(let command):
                "Unsupported command: \(command)"
            case .invalidParams(let message):
                "Invalid params: \(message)"
            case .noAppFound:
                "No app found to interact with."
            case .serverShutDown:
                "RPC server is no longer available."
            }
        }
    }
}

extension PhoneAgent {
    func uiCoordinate(in app: XCUIApplication, at point: CGPoint) -> XCUICoordinate {
        // Root (0,0) of the screen
        let root = app.coordinate(withNormalizedOffset: .zero)
        return root.withOffset(CGVector(dx: point.x - app.frame.minX, dy: point.y - app.frame.minY))
    }

    func uiTap(
        in app: XCUIApplication,
        at point: CGPoint,
        count: Int,
        longPress: Bool,
        longPressDuration: TimeInterval
    ) {
        let coord = uiCoordinate(in: app, at: point)
        if longPress {
            coord.press(forDuration: longPressDuration)
            return
        }
        if count == 2 {
            coord.doubleTap()
            return
        }
        if count <= 1 {
            coord.tap()
            return
        }
        for _ in 0..<count {
            coord.tap()
        }
    }

    func uiDrag(
        in app: XCUIApplication,
        from: CGPoint,
        to: CGPoint,
        pressDuration: TimeInterval
    ) {
        let start = uiCoordinate(in: app, at: from)
        let end = uiCoordinate(in: app, at: to)
        start.press(forDuration: pressDuration, thenDragTo: end)
    }
}

// JSON-RPC command execution.
extension PhoneAgent {
    private enum Method: String {
        case getTree = "get_tree"
        case getScreenImage = "get_screen_image"
        case getContext = "get_context"
        case tap = "tap"
        case tapElement = "tap_element"
        case enterText = "enter_text"
        case scroll = "scroll"
        case swipe = "swipe"
        case openApp = "open_app"
        case setOpenAIAPIKey = "set_api_key"
        case promptResult = "get_prompt_result"
        case submitPrompt = "submit_prompt"
        case stop = "stop"
    }

    @MainActor
    func handleRPC(method rawMethod: String, parameters: [String: Any]) throws -> (result: Any, shouldStop: Bool) {
        guard let method = Method(rawValue: rawMethod) else {
            throw Error.invalidCommand(rawMethod)
        }

        switch method {
        case .getTree:
            return (["tree": try accessibilityTree()], false)
        case .getScreenImage:
            return (try screenImagePayload(), false)
        case .getContext:
            var payload = try screenImagePayload()
            payload["tree"] = try accessibilityTree()
            return (payload, false)
        case .tap:
            let x = try numberValue(for: "x", in: parameters)
            let y = try numberValue(for: "y", in: parameters)
            try tap(x: x, y: y)
            return (["tree": try accessibilityTree()], false)
        case .tapElement:
            let coordinate = try stringValue(for: "coordinate", in: parameters)
            let count = parameters["count"] as? Int ?? 1
            let longPress = parameters["longPress"] as? Bool ?? false
            try tapElement(rect: coordinate, count: count, longPress: longPress)
            return ([
                "coordinate": coordinate,
                "count": (longPress ? 1 : count),
                "longPress": longPress,
                "tree": try accessibilityTree()
            ], false)
        case .enterText:
            let coordinate = try stringValue(for: "coordinate", in: parameters)
            let text = try stringValue(for: "text", in: parameters)
            try enterText(rect: coordinate, text: text)
            return ([
                "coordinate": coordinate,
                "tree": try accessibilityTree()
            ], false)
        case .scroll:
            let x = try numberValue(for: "x", in: parameters)
            let y = try numberValue(for: "y", in: parameters)
            let distanceX = try numberValue(for: "distanceX", in: parameters)
            let distanceY = try numberValue(for: "distanceY", in: parameters)
            try scroll(x: x, y: y, distanceX: distanceX, distanceY: distanceY)
            return (["tree": try accessibilityTree()], false)
        case .swipe:
            let x = try numberValue(for: "x", in: parameters)
            let y = try numberValue(for: "y", in: parameters)
            let directionText = try stringValue(for: "direction", in: parameters).lowercased()
            guard let direction = SwipeDirection(rawValue: directionText) else {
                throw Error.invalidParams("direction must be one of: up, down, left, right")
            }
            try swipe(x: x, y: y, direction: direction)
            return (["tree": try accessibilityTree()], false)
        case .openApp:
            let bundleIdentifier = try stringValue(for: "bundle_identifier", in: parameters)
            try openApp(bundleIdentifier: bundleIdentifier)
            return ([
                "bundle_identifier": bundleIdentifier,
                "tree": try accessibilityTree()
            ], false)
        case .setOpenAIAPIKey:
            throw Error.invalidParams("ESPA uses the selected on-device model; no API key is accepted.")
        case .submitPrompt:
            let prompt = try stringValue(for: "prompt", in: parameters)
            let id = try enqueue(prompt: prompt, bundle: currentBundle)
            return (["started": true, "id": id.uuidString], false)
        case .promptResult:
            let id = try stringValue(for: "id", in: parameters)
            if let result = try PhoneControlMailbox.read(PhoneControlMailbox.PromptResult.self, from: "promptResult"), result.id.uuidString == id {
                return (["completed": true, "result": result.result], false)
            }
            return (["completed": false], false)
        case .stop:
            return ([:], true)
        }
    }

    @MainActor
    private func accessibilityTree() throws -> String {
        try foregroundApp().accessibilityTree()
    }

    @MainActor
    private func tap(point: CGPoint, count: Int, longPress: Bool) throws {
        let app = try foregroundApp()
        guard (1...3).contains(count) else {
            throw Error.invalidParams("count must be between 1 and 3")
        }
        try checkPoint(point, in: app)
        uiTap(
            in: app,
            at: point,
            count: count,
            longPress: longPress,
            longPressDuration: 0.5
        )
    }

    @MainActor
    private func openApp(bundleIdentifier: String) throws {
        guard !bundleIdentifier.isEmpty else {
            throw Error.invalidParams("bundle_identifier is required")
        }
        guard isValidBundleIdentifier(bundleIdentifier) else {
            throw Error.invalidParams("bundle_identifier '\(bundleIdentifier)' is not a valid bundle identifier")
        }

        let target = XCUIApplication(bundleIdentifier: bundleIdentifier)
        target.activate()

        guard target.wait(for: .runningForeground, timeout: 8) else {
            throw Error.invalidParams("App '\(bundleIdentifier)' did not reach foreground state")
        }

        self.currentBundle = bundleIdentifier
        self.app = target
    }

    @MainActor
    private func screenImagePayload() throws -> [String: Any] {
        let screenshotData = try foregroundApp().screenshot().pngRepresentation
        var payload: [String: Any] = [
            "screenshot_base64": screenshotData.base64EncodedString()
        ]
        if let dimensions = pngDimensions(from: screenshotData) {
            payload["metadata"] = [
                "width": dimensions.width,
                "height": dimensions.height
            ]
        }
        return payload
    }

    private func pngDimensions(from data: Data) -> (width: Int, height: Int)? {
        let pngSignature = Data([137, 80, 78, 71, 13, 10, 26, 10])
        guard data.count >= 24, data.starts(with: pngSignature) else {
            return nil
        }
        guard data.subdata(in: 12..<16) == Data("IHDR".utf8) else {
            return nil
        }
        guard let width = readUInt32BigEndian(in: data, offset: 16),
              let height = readUInt32BigEndian(in: data, offset: 20) else {
            return nil
        }
        return (Int(width), Int(height))
    }

    private func readUInt32BigEndian(in data: Data, offset: Int) -> UInt32? {
        guard data.count >= offset + 4 else {
            return nil
        }
        return data[offset..<(offset + 4)].reduce(UInt32(0)) { partial, byte in
            (partial << 8) | UInt32(byte)
        }
    }

    private func numberValue(for key: String, in parameters: [String: Any]) throws -> CGFloat {
        guard let value = parameters[key] else {
            throw Error.invalidParams("missing parameter '\(key)'")
        }
        if let number = value as? NSNumber {
            return CGFloat(truncating: number)
        }
        if let text = value as? String, let number = Double(text) {
            return CGFloat(number)
        }
        throw Error.invalidParams("parameter '\(key)' must be a number")
    }

    private func stringValue(for key: String, in parameters: [String: Any]) throws -> String {
        guard let value = parameters[key] else {
            throw Error.invalidParams("missing parameter '\(key)'")
        }
        guard let text = value as? String else {
            throw Error.invalidParams("parameter '\(key)' must be a string")
        }
        return text
    }

    private func centerPoint(forCoordinateString coordinate: String) throws -> CGPoint {
        // Coordinate string format should match XCUI debugDescription frames:
        //   "{{x, y}, {w, h}}"
        guard coordinate.hasPrefix("{{"), coordinate.hasSuffix("}}") else {
            throw Error.invalidParams("coordinate must look like {{x, y}, {w, h}}; got '\(coordinate)'")
        }
        let rect = NSCoder.cgRect(for: coordinate)
        return CGPoint(x: rect.midX, y: rect.midY)
    }

    private func isValidBundleIdentifier(_ bundleId: String) -> Bool {
        let pattern = #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#
        return bundleId.range(of: pattern, options: .regularExpression) != nil
    }
}

// Tools
extension PhoneAgent {

    @MainActor
    private func foregroundApp() throws -> XCUIApplication {
        guard let app, app.state == .runningForeground else {
            throw Error.noAppFound
        }
        return app
    }

    @MainActor
    private func checkPoint(_ point: CGPoint, in app: XCUIApplication) throws {
        guard point.x.isFinite, point.y.isFinite, app.frame.contains(point) else {
            throw Error.invalidParams("Coordinates must be inside the foreground app")
        }
    }

    @MainActor
    func tap(x: CGFloat, y: CGFloat) throws {
        try tap(point: CGPoint(x: x, y: y), count: 1, longPress: false)
    }

    @MainActor
    func tapElement(rect coordinateString: String, count: Int?, longPress: Bool?) throws {
        let isLongPress = (longPress == true)
        let effectiveCount = isLongPress ? 1 : (count ?? 1)
        let center = try centerPoint(forCoordinateString: coordinateString)
        try tap(point: center, count: effectiveCount, longPress: isLongPress)
    }

    @MainActor
    func scroll(x: CGFloat, y: CGFloat, distanceX: CGFloat, distanceY: CGFloat) throws {
        let app = try foregroundApp()
        let from = CGPoint(x: x, y: y)
        let to = CGPoint(x: x + distanceX, y: y + distanceY)
        try checkPoint(from, in: app)
        try checkPoint(to, in: app)
        uiDrag(in: app, from: from, to: to, pressDuration: 0)
    }

    @MainActor
    func swipe(x: CGFloat, y: CGFloat, direction: SwipeDirection) throws {
        let app = try foregroundApp()
        let from = CGPoint(x: x, y: y)
        let to: CGPoint
        switch direction {
        case .up: to = CGPoint(x: x, y: y - 100)
        case .down: to = CGPoint(x: x, y: y + 100)
        case .left: to = CGPoint(x: x - 100, y: y)
        case .right: to = CGPoint(x: x + 100, y: y)
        }
        try checkPoint(from, in: app)
        try checkPoint(to, in: app)
        uiDrag(in: app, from: from, to: to, pressDuration: 0.1)
    }

    @MainActor
    func enterText(rect: String, text: String) throws {
        let app = try foregroundApp()
        guard !text.isEmpty, text.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Error.invalidParams("Text must be nonempty and contain no control characters")
        }
        try tapElement(rect: rect, count: 1, longPress: false)
        guard app.keyboards.firstMatch.waitForExistence(timeout: 2), app.state == .runningForeground else {
            throw Error.invalidParams("No editable field is focused in the foreground app")
        }
        app.typeText(text)
    }
}

struct AccessibilityTreeCompressor {
    let memoryAddressRegex = try! NSRegularExpression(pattern: #"0x[0-9a-fA-F]+"#)
    func callAsFunction(_ tree: String) -> String {
        let cleaned = memoryAddressRegex.stringByReplacingMatches(
            in: tree,
            range: NSRange(tree.startIndex..., in: tree),
            withTemplate: ""
        ).replacingOccurrences(of: ", ,", with: ",")

        // Remove low-information “Other” lines
        let keptLines = cleaned
            .components(separatedBy: .newlines)
            .filter { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)

                // Only look at nodes that start with “Other,”
                guard trimmed.hasPrefix("Other,") else { return true }

                // Keep if it still shows anything useful
                return trimmed.contains("identifier:")
                    || trimmed.contains("label:")
                    || trimmed.contains("placeholderValue:")
            }

        return keptLines.joined(separator: "\n")
    }
}

extension XCUIApplication {
    static let treeCompressor = AccessibilityTreeCompressor()
    func accessibilityTree() -> String {
        Self.treeCompressor(debugDescription)
    }
}
