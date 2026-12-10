// SPDX-License-Identifier: Apache-2.0
// Adapted from OpenMinis/iCTRL v1.98.16 ActionHandler.runOCR and ocrItems.
// ESPA scopes the screenshot to the foreground target app.
import Vision
import XCTest

enum PhoneScreenText {
    @MainActor static func visibleTree(_ app: XCUIApplication) throws -> String {
        let root = try app.snapshot()
        let viewport = visibleFrame(of: root)
        var lines: [String] = []
        var seen = Set<String>()
        func visit(_ node: any XCUIElementSnapshot) {
            guard lines.count < 200 else { return }
            let frame = node.frame.intersection(viewport)
            if !frame.isEmpty, !frame.isNull, node.elementType != .secureTextField,
               node.elementType != .application && node.elementType != .window {
                var fields: [String] = []
                if !node.label.isEmpty { fields.append("label: '" + node.label + "'") }
                if let value = node.value as? String, !value.isEmpty, value != node.label {
                    fields.append("value: '" + value + "'")
                }
                if fields.isEmpty, !node.identifier.isEmpty { fields.append("identifier: '" + node.identifier + "'") }
                if fields.isEmpty, let placeholder = node.placeholderValue { fields.append("label: '" + placeholder + "'") }
                if !fields.isEmpty {
                    let kind: String
                    switch node.elementType {
                    case .textField, .searchField: kind = "TextField"
                    case .button: kind = "Button"
                    case .cell: kind = "Cell"
                    case .link: kind = "Link"
                    default: kind = "Element"
                    }
                    let line = kind + " " + NSCoder.string(for: frame) + " " + fields.joined(separator: ", ")
                    if seen.insert(line).inserted { lines.append(line) }
                }
            }
            if node.elementType != .secureTextField { node.children.forEach(visit) }
        }
        visit(root)
        return String(lines.joined(separator: "\n").prefix(24000))
    }

    private static func visibleFrame(of root: any XCUIElementSnapshot) -> CGRect {
        if !root.frame.isEmpty && !root.frame.isInfinite { return root.frame }
        // Some iOS accessibility snapshots report a zero-sized application root.
        // Its windows still give the screen coordinates used by the controls.
        return root.children
            .filter { $0.elementType == .window && !$0.frame.isEmpty && !$0.frame.isInfinite }
            .reduce(CGRect.null) { $0.union($1.frame) }
    }

    static func isMirroringLockScreen(_ items: [[String: Any]]) -> Bool {
        let text = items.compactMap { $0["label"] as? String }.joined(separator: " ")
        return (text.localizedCaseInsensitiveContains("iPhone in Use") &&
                text.localizedCaseInsensitiveContains("being used from")) ||
               (text.contains("iPhone") && text.contains("正在使用") &&
                (text.contains("此 iPhone") || text.contains("這部 iPhone")))
    }

    @MainActor static func read(_ app: XCUIApplication) throws -> [[String: Any]] {
        let frame = visibleFrame(of: try app.snapshot())
        guard let image = app.screenshot().image.cgImage else {
            throw PhoneControlMailbox.Failure(message: "无法读取目标 App 的截图。")
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        try VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first, candidate.confidence >= 0.4 else { return nil }
            let box = observation.boundingBox
            var item: [String: Any] = ["label": candidate.string, "confidence": candidate.confidence]
            if !frame.isEmpty {
                item["center_x"] = frame.minX + box.midX * frame.width
                item["center_y"] = frame.minY + (1 - box.midY) * frame.height
            }
            return item
        }
    }
}
