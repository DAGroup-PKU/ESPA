// SPDX-License-Identifier: MIT
// ESPA WeChat helper (-new): sends one text message in the signed-in WeChat for Mac, for ESPA's wechat_send tool.
// Input (JSON on stdin): { "operation": "status" | "sendConfirmed", "contact": String, "text": String, "dir": String }
// Output (JSON on stdout): { "status": ..., "message": ..., ... }
//
// Flow: open WeChat, search the contact (⌘F, paste, Enter), read the opened chat's title from the window image and
// stop unless it is exactly that contact, paste the message, press Enter, then look for the message in the chat.
// Text goes through the pasteboard (restored afterwards) so Chinese input methods and line breaks are not involved.
// It needs Accessibility (to send keys) and Screen Recording (to read the window); it asks for both on first use.
import AppKit
import ApplicationServices
import ScreenCaptureKit
import Vision

let weChatBundle = "com.tencent.xinWeChat"

struct Failure: Error { let status: String; let message: String; var extra: [String: Any] = [:] }

func output(_ value: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
        FileHandle.standardOutput.write(data)
    }
}

func pause(_ milliseconds: UInt64) async { try? await Task.sleep(nanoseconds: milliseconds * 1_000_000) }

func accessibilityGranted(prompt: Bool) -> Bool {
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
    return AXIsProcessTrustedWithOptions(options)
}

/// Screen Recording, judged by whether a capture listing actually works (the preflight call can disagree).
func screenGranted() async -> Bool {
    if CGPreflightScreenCaptureAccess() { return true }
    return (try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)) != nil
}

func permissions() async -> [String: Bool] {
    ["accessibility": accessibilityGranted(prompt: false), "screen_recording": await screenGranted()]
}

// ---------- keyboard and pasteboard ----------

@MainActor func key(_ code: CGKeyCode, command: Bool = false, to pid: pid_t) throws {
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
        throw Failure(status: "lost_focus", message: "微信不在最前面，已停止。")
    }
    // A private event source, and explicit flags on every event: a ⌘ left over from ⌘V must not turn Enter
    // (send) into ⌘Enter (a new line in WeChat).
    let source = CGEventSource(stateID: .privateState)
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
        event?.flags = command ? .maskCommand : []
        event?.post(tap: .cghidEventTap)
        usleep(15_000)
    }
}

/// Puts `text` on the pasteboard, pastes it, and restores what the pasteboard held before.
@MainActor func paste(_ text: String, to pid: pid_t) async throws {
    let board = NSPasteboard.general
    let saved: [[NSPasteboard.PasteboardType: Data]] = (board.pasteboardItems ?? []).map { item in
        var copy: [NSPasteboard.PasteboardType: Data] = [:]
        for type in item.types { if let data = item.data(forType: type) { copy[type] = data } }
        return copy
    }
    board.clearContents()
    board.setString(text, forType: .string)
    board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
    let pasteChange = board.changeCount
    defer {
        if board.changeCount == pasteChange {
            board.clearContents()
            let items: [NSPasteboardItem] = saved.map { copy in
                let item = NSPasteboardItem()
                for (type, data) in copy { item.setData(data, forType: type) }
                return item
            }
            if !items.isEmpty { board.writeObjects(items) }
        }
    }
    try key(9, command: true, to: pid) // ⌘V
    await pause(350)
}

// ---------- the WeChat window ----------

@MainActor func weChat() async throws -> NSRunningApplication {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: weChatBundle) else {
        throw Failure(status: "not_installed", message: "这台 Mac 没有安装微信。")
    }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = true
    let app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    app.activate()
    for _ in 0..<25 {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier { return app }
        await pause(200)
        app.activate()
    }
    throw Failure(status: "lost_focus", message: "没能把微信切到最前面。")
}

func mainWindow(of pid: pid_t) async throws -> SCWindow {
    // The chat window may have been closed (WeChat keeps running in the Dock): opening the app again shows it.
    for attempt in 0..<8 {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let own = content.windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 }
        if let window = own.filter({ $0.frame.width >= 500 && $0.frame.height >= 350 })
            .max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) {
            return window
        }
        // Only a small window (about 280×380): WeChat's sign-in window. Nothing can be sent until the user signs in.
        if attempt >= 2, own.contains(where: { $0.frame.width >= 200 && $0.frame.width < 500 && $0.frame.height >= 250 }) {
            throw Failure(status: "not_logged_in", message: "微信还没有登录，请先在这台 Mac 上登录微信。")
        }
        if attempt == 1 || attempt == 4 { await reopenWeChat() }
        await pause(500)
    }
    throw Failure(status: "no_window", message: "没有找到微信的主窗口。请先打开并登录微信。")
}

/// Asks WeChat to show its window again (what clicking its Dock icon does).
@MainActor func reopenWeChat() async {
    let reopen = Process()
    reopen.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    reopen.arguments = ["-b", weChatBundle]
    try? reopen.run()
}

struct Line { let text: String; let x: Double; let y: Double; let width: Double; var height: Double = 0 }  // 0...1 from the top left

func ocr(_ window: SCWindow) async throws -> [Line] {
    let configuration = SCStreamConfiguration()
    let scale = min(2.0, 2400 / max(window.frame.width, window.frame.height))
    configuration.width = Int(window.frame.width * scale)
    configuration.height = Int(window.frame.height * scale)
    configuration.showsCursor = false
    configuration.ignoreShadowsSingleWindow = true
    let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window),
                                                           configuration: configuration)
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.recognitionLanguages = ["zh-Hans", "en-US"]
    request.usesLanguageCorrection = false
    try VNImageRequestHandler(cgImage: image).perform([request])
    return (request.results ?? []).compactMap { observation -> Line? in
        guard let text = observation.topCandidates(1).first?.string else { return nil }
        let box = observation.boundingBox
        return Line(text: text, x: Double(box.minX), y: Double(1 - box.maxY), width: Double(box.width), height: Double(box.height))
    }
}

func normalized(_ text: String) -> String {
    text.lowercased().filter { !$0.isWhitespace && !"\u{200b}\u{feff}".contains($0) }
}

/// Letters and digits of the scripts names are usually written in (Han, Latin, kana, Hangul). Decorations such as
/// "ᯤ", emoji or symbols are left out: text recognition drops them or reads them as some other character.
func core(_ text: String) -> String {
    String(normalized(text).unicodeScalars.filter { scalar in
        let v = scalar.value
        return (0x30...0x39).contains(v) || (0x61...0x7A).contains(v) || (0x4E00...0x9FFF).contains(v) ||
            (0x3400...0x4DBF).contains(v) || (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v) ||
            (0xC0...0x24F).contains(v)
    }.map(Character.init))
}

func sameName(_ text: String, _ contact: String) -> Bool {
    let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if name == contact { return true }
    guard name.hasPrefix(contact) else { return false }
    let suffix = String(name.dropFirst(contact.count))
    return suffix.range(of: #"^ ?(\([0-9]+\)|（[0-9]+）)$"#, options: .regularExpression) != nil
}

/// The user's own chat is 文件传输助手; WeChat in English calls it "File Transfer" (its account id is filehelper).
let selfChatNames = ["文件传输助手", "File Transfer"]
func isSelfChat(_ contact: String) -> Bool { selfChatNames.contains { normalized($0) == normalized(contact) } }
/// Names the open chat or a search row may show for `contact`.
func displayNames(_ contact: String) -> [String] { isSelfChat(contact) ? selfChatNames : [contact] }
/// What to type into WeChat's search, in order, until a row shows the contact.
func searchTerms(_ contact: String) -> [String] { isSelfChat(contact) ? ["文件传输助手", "File Transfer", "filehelper"] : [contact] }
func sameAny(_ text: String, _ contact: String) -> Bool { displayNames(contact).contains { sameName(text, $0) } }
func exactAny(_ text: String, _ contact: String) -> Bool { displayNames(contact).contains { normalized(text) == normalized($0) } }

/// The chat title sits at the top of the conversation pane (right of the chat list). Groups show "名称(人数)".
func titleMatches(_ lines: [Line], contact: String) -> (matched: Bool, seen: [String]) {
    let top = lines.filter { $0.y < 0.11 && $0.x > 0.2 }
    return (top.contains { sameAny($0.text, contact) }, top.map(\.text).prefix(6).map { String($0.prefix(40)) })
}

// Section headings and actions in WeChat's search list that are not people or groups.
let searchNoise: Set<String> = ["联系人", "群聊", "聊天记录", "搜一搜", "搜索网络结果", "功能", "公众号", "服务号", "小程序",
    "最常使用", "更多", "查看全部", "查看更多", "网络查找", "搜索", "包含", "文件", "收藏", "视频号", "朋友圈", "企业微信联系人", "全部",
    "Contacts", "Group Chats", "Chat History", "Chats", "Search", "More", "View All", "View More", "Most Used", "Top Hits",
    "Official Accounts", "Mini Programs", "Channels", "Moments", "Files", "Favorites", "All", "Functions", "Features"]

/// Rows offered in WeChat's search results (its pop-up window), without section headings and search actions.
func searchResults(_ lines: [Line]) -> [Line] {
    var rows: [Line] = []
    for line in lines {
        let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = normalized(text)
        guard key.count >= 1, key.count <= 30, !searchNoise.contains(text), !key.hasPrefix("搜索"), !key.hasPrefix("包含"),
              !key.hasPrefix("search"), !key.hasPrefix("include"), !key.hasPrefix("internet"), !key.hasPrefix("网络"),
              !text.hasPrefix("Q "), !(text.hasPrefix("Q") && key.count > 1 && core(String(text.dropFirst())) == core(text)),
              !core(text).isEmpty else { continue }
        rows.append(line)
    }
    return rows
}

/// WeChat 4 shows search results in a separate pop-up window over the main one.
func searchPopup(of pid: pid_t, main: SCWindow) async throws -> SCWindow? {
    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    return content.windows.filter { w in
        w.owningApplication?.processID == pid && w.windowID != main.windowID && w.windowLayer > 0 &&
            w.frame.width >= 150 && w.frame.height >= 150 && w.frame.intersects(main.frame)
    }.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
}

@MainActor func click(_ point: CGPoint, in pid: pid_t) throws {
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
        throw Failure(status: "lost_focus", message: "微信不在最前面，已停止。")
    }
    let source = CGEventSource(stateID: .privateState)
    for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {   // hover first: the list highlights the row
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
        event?.flags = []
        event?.post(tap: .cghidEventTap)
        usleep(30_000)
    }
}

/// Text in WeChat's window: from the accessibility tree when WeChat exposes it, otherwise read from a window image.
@MainActor func windowText(pid: pid_t) async throws -> [Line] {
    if let (window, frame) = weChatWindowElement() {
        var lines: [Line] = []
        func visit(_ e: AXUIElement, _ depth: Int) {
            guard depth <= 24, lines.count < 800 else { return }
            let role = axText(e, kAXRoleAttribute)
            if role != "AXTextField" && role != "AXTextArea" && axText(e, kAXSubroleAttribute) != "AXSecureTextField",
               let f = axFrame(e), f.width > 4, f.height > 4 {
                for text in [axText(e, kAXTitleAttribute), axText(e, kAXValueAttribute), axText(e, kAXDescriptionAttribute)]
                    where !text.isEmpty && text.count <= 80 {
                    lines.append(Line(text: text, x: Double((f.minX - frame.minX) / frame.width),
                                      y: Double((f.minY - frame.minY) / frame.height), width: Double(f.width / frame.width)))
                    break
                }
            }
            for child in axChildren(e) { visit(child, depth + 1) }
        }
        visit(window, 0)
        if lines.count >= 3 { return lines }
    }
    guard await screenGranted() else {
        _ = CGRequestScreenCaptureAccess()
        throw Failure(status: "screen_permission_required",
                      message: "微信没有提供可读的界面信息，需要在「系统设置 → 隐私与安全性 → 录屏与系统录音」里打开「ESPA 2 WeChat」。")
    }
    return try await ocr(try await mainWindow(of: pid))
}

// ---------- accessibility ----------

func ax(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}
func axText(_ element: AXUIElement, _ name: String) -> String { (ax(element, name) as? String) ?? "" }
func axFrame(_ element: AXUIElement) -> CGRect? {
    guard let p = ax(element, kAXPositionAttribute), let s = ax(element, kAXSizeAttribute),
          CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
    var point = CGPoint.zero, size = CGSize.zero
    AXValueGetValue(p as! AXValue, .cgPoint, &point); AXValueGetValue(s as! AXValue, .cgSize, &size)
    return CGRect(origin: point, size: size)
}
func axChildren(_ element: AXUIElement) -> [AXUIElement] { (ax(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }

func weChatWindowElement() -> (AXUIElement, CGRect)? {
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: weChatBundle).first else { return nil }
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root, 2)
    // Apps on cross-platform toolkits build their accessibility tree only when an assistive client asks for it.
    AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    let windows = (ax(root, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    let framed = windows.compactMap { w -> (AXUIElement, CGRect)? in axFrame(w).map { (w, $0) } }
    return framed.max { $0.1.width * $0.1.height < $1.1.width * $1.1.height }
}

func probe() -> [[String: Any]] {
    guard let (window, frame) = weChatWindowElement() else { return [] }
    var rows: [[String: Any]] = []
    func visit(_ e: AXUIElement, _ depth: Int) {
        guard depth <= 18, rows.count < 600 else { return }
        let f = axFrame(e) ?? .zero
        rows.append(["d": depth, "role": axText(e, kAXRoleAttribute), "sub": axText(e, kAXSubroleAttribute),
                     "id": axText(e, "AXIdentifier"), "t": axText(e, kAXTitleAttribute).count,
                     "v": axText(e, kAXValueAttribute).count, "desc": axText(e, kAXDescriptionAttribute).count,
                     "x": Int((f.minX - frame.minX) / max(frame.width, 1) * 100), "y": Int(f.minY - frame.minY),
                     "w": Int(f.width), "h": Int(f.height)])
        for child in axChildren(e) { visit(child, depth + 1) }
    }
    visit(window, 0)
    return rows
}

// ---------- operations ----------

func draftMatches(pid: pid_t, _ text: String) -> Bool {
    let root = AXUIElementCreateApplication(pid)
    guard let value = ax(root, kAXFocusedUIElementAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
    let field = value as! AXUIElement
    guard ["AXTextArea", "AXTextField"].contains(axText(field, kAXRoleAttribute)),
          axText(field, kAXSubroleAttribute) != "AXSecureTextField",
          let draft = ax(field, kAXValueAttribute) as? String else { return false }
    return draft.utf8.elementsEqual(text.utf8)
}

func currentGrant(in dir: URL) async -> Bool {
    let ready = dir.appendingPathComponent("ready")
    let grant = dir.appendingPathComponent("ok")
    guard FileManager.default.createFile(atPath: ready.path, contents: nil) else { return false }
    let start = ContinuousClock.now
    while start.duration(to: .now) < .seconds(1) {
        if FileManager.default.fileExists(atPath: grant.path) {
            do { try FileManager.default.removeItem(at: grant); return true } catch { return false }
        }
        await pause(20)
    }
    return false
}

@MainActor func send(contact: String, text: String, dir: URL) async throws -> [String: Any] {
    guard accessibilityGranted(prompt: true) else {
        throw Failure(status: "permission_required",
                      message: "需要在「系统设置 → 隐私与安全性 → 辅助功能」里打开「ESPA 2 WeChat」。")
    }
    let app = try await weChat()
    let pid = app.processIdentifier
    await pause(500)

    // 1. Search the contact and read what WeChat offers. A typo finds no exact name: stop and offer what it found.
    guard await screenGranted() else {
        _ = CGRequestScreenCaptureAccess()
        throw Failure(status: "screen_permission_required", message: "需要录屏权限来读取微信的搜索结果。")
    }
    // WeChat signed in, with its chat window open (a closed window is opened again).
    let main = try await mainWindow(of: pid)
    if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid { app.activate(); await pause(400) }
    func search(_ term: String) async throws -> SCWindow? {
        try key(3, command: true, to: pid)   // ⌘F
        await pause(450)
        try key(0, command: true, to: pid)   // ⌘A: replace an earlier search
        try await paste(term, to: pid)
        await pause(1500)
        for _ in 0..<6 {                     // the results window appears a moment after the text
            if let popup = try await searchPopup(of: pid, main: main) { return popup }
            await pause(400)
        }
        return nil
    }
    // The user's own chat (文件传输助手 / File Transfer) is opened from the chat list when it is there: WeChat 4.2's search
    // offers only internet suggestions for its name, never the chat itself. The title check still decides.
    if isSelfChat(contact), try await openSelfChatFromList(pid: pid, main: main, contact: contact) {
        return try await typeAndSend(text, contact: contact, pid: pid, dir: dir)
    }
    try await openBySearch(contact: contact, pid: pid, search: search)
    return try await typeAndSend(text, contact: contact, pid: pid, dir: dir)
}

/// Clicks the row of the user's own chat in WeChat's chat list (left pane) and checks the opened chat's title.
@MainActor func openSelfChatFromList(pid: pid_t, main: SCWindow, contact: String) async throws -> Bool {
    try? key(53, to: pid)                    // Escape: no search pop-up over the list
    await pause(300)
    let lines = try await ocr(main)
    // The chat list sits right of the icon bar and left of the conversation pane, below the search field.
    let rows = lines.filter { $0.x > 0.05 && $0.x < 0.36 && $0.y > 0.08 && $0.y < 0.98 && exactAny($0.text, contact) }
    guard rows.count <= 1 else {
        throw Failure(status: "ambiguous", message: "微信中有多个相同名称的会话，没有发送。")
    }
    if let row = rows.first {
        let frame = main.frame
        try click(CGPoint(x: frame.minX + (row.x + row.width / 2) * frame.width,
                          y: frame.minY + (row.y + max(row.height, 0.02) / 2) * frame.height), in: pid)
        await pause(1200)
    }
    let title = titleMatches(try await windowText(pid: pid), contact: contact)
    guard title.matched else { return false }
    if rows.isEmpty {
        // Already open but not in view: put the cursor in its input box.
        let frame = main.frame
        try click(CGPoint(x: frame.minX + 0.66 * frame.width, y: frame.minY + 0.86 * frame.height), in: pid)
        await pause(300)
    }
    return true
}

/// Finds the contact with WeChat's search, opens exactly that chat and checks its title.
@MainActor func openBySearch(contact: String, pid: pid_t,
                             search: (String) async throws -> SCWindow?) async throws {
    var shown: SCWindow? = nil
    var rows: [Line] = [], matches: [Line] = []
    for term in searchTerms(contact) {       // the user's own chat has a Chinese and an English name
        guard let popup = try await search(term) else { continue }
        shown = popup
        rows = searchResults(try await ocr(popup))
        matches = rows.filter { sameAny($0.text, contact) }
        if !matches.isEmpty { break }
    }
    guard let results = shown else {
        try? key(53, to: pid)
        throw Failure(status: "not_found", message: "微信没有显示「\(contact)」的搜索结果，没有发送。", extra: ["candidates": []])
    }
    guard matches.count == 1, let target = matches.first else {
        try? key(53, to: pid)                // Escape: close the search, send nothing
        if matches.count > 1 {
            throw Failure(status: "ambiguous", message: "微信里有不止一个和「\(contact)」相近的名字，没有发送。",
                          extra: ["candidates": matches.prefix(6).map { String($0.text.prefix(30)) }])
        }
        let similar = rows.prefix(6).map { String($0.text.prefix(30)) }
        throw Failure(status: "not_found", message: "微信里没有找到「\(contact)」，没有发送。", extra: ["candidates": Array(similar)])
    }
    // Open exactly that row (Enter would open whichever result is on top).
    let frame = results.frame
    try click(CGPoint(x: frame.minX + (target.x + target.width / 2) * frame.width,
                      y: frame.minY + (target.y + target.height / 2) * frame.height), in: pid)
    await pause(1300)

    // 2. Only continue if the open chat is exactly that contact.
    let title = titleMatches(try await windowText(pid: pid), contact: contact)
    guard title.matched else {
        try? key(53, to: pid)
        throw Failure(status: "wrong_chat", message: "打开的聊天不是「\(contact)」，没有发送。", extra: ["seen": title.seen])
    }
}

@MainActor func typeAndSend(_ text: String, contact: String, pid: pid_t, dir: URL) async throws -> [String: Any] {
    // Never append to an unrelated draft or submit text that cannot be read back.
    guard draftMatches(pid: pid, "") else { throw Failure(status: "cancelled", message: "无法核对微信输入框。") }
    try await paste(text, to: pid)
    await pause(300)
    guard titleMatches(try await windowText(pid: pid), contact: contact).matched, draftMatches(pid: pid, text),
          await currentGrant(in: dir), draftMatches(pid: pid, text) else {
        throw Failure(status: "cancelled", message: "本次授权或实际内容发生变化，没有发送。")
    }
    try key(36, to: pid)                     // Enter sends
    await pause(1400)

    // 4. Sent means: the input box (bottom of the conversation pane) is empty again and the text is in the history.
    let lines = try await windowText(pid: pid)
    let probe = String(normalized(text).prefix(10))
    let holds = { (line: Line) -> Bool in
        let value = normalized(line.text)
        return value.contains(probe) || (value.count >= 2 && probe.hasPrefix(value))
    }
    let input = lines.filter { $0.y >= 0.74 && $0.x > 0.2 }
    let history = lines.filter { $0.y > 0.08 && $0.y < 0.72 && $0.x > 0.2 }
    if input.contains(where: holds) {
        throw Failure(status: "not_sent", message: "消息还留在「\(contact)」的输入框里，没有发出。")
    }
    let seen = history.contains(where: holds)
    return ["status": seen ? "sent" : "uncertain", "contact": contact,
            "message": seen ? "已在微信发给「\(contact)」。" : "已按下发送，但没能在聊天里认出这条消息。"]
}

@main struct WeChatHelper {
    @MainActor static func main() async {
        do {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard data.count <= 64_000, let input = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw Failure(status: "invalid", message: "无效的输入。")
            }
            switch input["operation"] as? String {
            case "status":
                var screenError = ""
                do { _ = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) }
                catch { screenError = "\((error as NSError).domain) \((error as NSError).code): \(error.localizedDescription)" }
                output(["status": "ok", "permissions": await permissions(), "screen_error": screenError,
                        "preflight": CGPreflightScreenCaptureAccess(),
                        "installed": NSWorkspace.shared.urlForApplication(withBundleIdentifier: weChatBundle) != nil])
            case "authorize":
                // Shows macOS's Accessibility prompt for this helper (and registers it in System Settings).
                let accessibility = accessibilityGranted(prompt: true)
                var screen = await screenGranted()
                if !screen { screen = CGRequestScreenCaptureAccess() }
                output(["status": "ok", "accessibility": accessibility, "screen_recording": screen])
            case "search_preview":
                // Diagnostics: search only (no chat opened, nothing sent), return what the left pane shows, then Escape.
                let contact = (input["contact"] as? String) ?? ""
                let app = try await weChat()
                let pid = app.processIdentifier
                await pause(500)
                try key(3, command: true, to: pid)
                await pause(450)
                try key(0, command: true, to: pid)
                try await paste(contact, to: pid)
                await pause(1500)
                let main = try await mainWindow(of: pid)
                var popup: SCWindow? = nil
                for _ in 0..<6 { popup = try await searchPopup(of: pid, main: main); if popup != nil { break }; await pause(400) }
                let rows = popup == nil ? [] : searchResults(try await ocr(popup!))
                try? key(53, to: pid)
                output(["status": "ok", "popup": popup != nil,
                        "count": rows.count, "matches": rows.filter { sameAny($0.text, contact) }.count])
            case "probe":
                // Structure of WeChat's focused window: roles, sizes and text lengths only (no chat content).
                output(["status": "ok", "tree": probe()])
            case "sendConfirmed":
                guard let path = input["dir"] as? String,
                      let contact = (input["contact"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !contact.isEmpty, contact.count <= 64,
                      let text = input["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      text.count <= 4000 else {
                    throw Failure(status: "invalid", message: "联系人或消息内容无效。")
                }
                let dir = URL(fileURLWithPath: path, isDirectory: true)
                guard dir.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL,
                      dir.lastPathComponent.hasPrefix("espa-wechat-") else {
                    throw Failure(status: "cancelled", message: "授权已失效。")
                }
                try FileManager.default.removeItem(at: dir.appendingPathComponent("in.json"))
                output(try await send(contact: contact, text: text, dir: dir))
            default:
                throw Failure(status: "invalid", message: "不支持的操作。")
            }
        } catch let failure as Failure {
            output(["status": failure.status, "message": failure.message].merging(failure.extra) { a, _ in a })
        } catch {
            output(["status": "uncertain", "message": "微信操作没能完成。"])
        }
    }
}
