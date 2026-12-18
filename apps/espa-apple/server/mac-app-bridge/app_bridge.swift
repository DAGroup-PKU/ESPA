// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Fixed app operations only. User data is passed as an AppleEvent argument, never source.
import Foundation
import OSAKit
import CoreServices
import AppKit
import EventKit

let permissionTargets = ["calendar": "com.apple.iCal", "reminders": "com.apple.reminders", "mail": "com.apple.mail"]
let permissionAppNames = ["calendar": "Calendar", "reminders": "Reminders", "mail": "Mail"]
func permissionResult(_ id: String, _ code: OSStatus) -> [String: Any] {
    let status: String
    let message: String
    switch code {
    case noErr: status = "allowed"; message = "macOS Automation is allowed. App/account readiness is not checked."
    case -1743: status = "denied"; message = "Allow DAPA App Bridge in System Settings > Privacy & Security > Automation."
    case -1744: status = "not_determined"; message = "Choose Authorize on this Mac to request system permission."
    case -600: status = "error"; message = "请在 Mac 上打开 \(permissionAppNames[id] ?? "目标应用")，完成首次设置后再点击授权。"
    default: status = "error"; message = "macOS permission status could not be verified. Check the Mac before retrying."
    }
    let calendarMessage = code == noErr
        ? "Calendar data access is allowed. Actual operations still require verification."
        : "Calendar needs full calendar data access. Use Authorize on this Mac; check Privacy & Security > Calendars."
    let reminderMessage = code == noErr
        ? "Reminders data and Automation access are allowed. Verify access by reading a list."
        : "Check both Reminders and Automation in Privacy & Security, then authorize on this Mac."
    let messages = ["calendar": calendarMessage, "reminders": reminderMessage]
    return ["id": id, "status": status, "osStatus": code, "message": messages[id] ?? message]
}
func preparePermissionApp(_ id: String) -> Bool {
    guard let bundleID = permissionTargets[id], let name = permissionAppNames[id] else { return false }
    if NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains(where: { !$0.isTerminated }) { return true }
    // Only the explicit host settings request reaches this branch. No model-controlled URL.
    let url = URL(fileURLWithPath: "/System/Applications/\(name).app", isDirectory: true)
    guard Bundle(url: url)?.bundleIdentifier == bundleID else { return false }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = true
    let lock = NSLock()
    var completed = false
    var opened = false
    NSWorkspace.shared.openApplication(at: url, configuration: configuration) { app, error in
        lock.lock()
        opened = error == nil && app?.bundleIdentifier == bundleID && app?.isTerminated == false
        completed = true
        lock.unlock()
    }
    let deadline = Date().addingTimeInterval(8)
    while Date() < deadline {
        lock.lock(); let done = completed; let ready = opened; lock.unlock()
        if done { return ready }
        // Permit the system launch completion to arrive without an indefinite semaphore wait.
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    return false
}
func queryPermission(_ bundleID: String, _ ask: Bool) -> OSStatus {
    if bundleID != "com.apple.iCal" {
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
        let automation = AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, ask)
        if automation != noErr || bundleID != "com.apple.reminders" { return automation }
    }
    let entity: EKEntityType = bundleID == "com.apple.reminders" ? .reminder : .event
    let status = EKEventStore.authorizationStatus(for: entity)
    if #available(macOS 14.0, *) {
        if status == .fullAccess { return noErr }
    } else if status == .authorized { return noErr }
    guard ask else { return status == .notDetermined ? -1744 : -1743 }
    let store = EKEventStore()
    let lock = NSLock()
    var finished = false
    var granted = false
    let completion: (Bool, Error?) -> Void = { allowed, _ in
        lock.lock(); granted = allowed; finished = true; lock.unlock()
    }
    if #available(macOS 14.0, *) {
        if entity == .reminder {
            store.requestFullAccessToReminders(completion: completion)
        } else {
            store.requestFullAccessToEvents(completion: completion)
        }
    } else {
        store.requestAccess(to: entity, completion: completion)
    }
    let deadline = Date().addingTimeInterval(115)
    while Date() < deadline {
        lock.lock(); let done = finished; let allowed = granted; lock.unlock()
        if done { return allowed ? noErr : -1743 }
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    return -1712
}
func permission(_ id: String, ask: Bool, prepare: (String) -> Bool = preparePermissionApp, query: (String, Bool) -> OSStatus = queryPermission) throws -> [String: Any] {
    guard let bundleID = permissionTargets[id] else { try refuse("unsupported_permission_target") }
    // A status check never opens an app or requests consent. Only an explicit request prepares it.
    if ask && !prepare(id) { return permissionResult(id, -600) }
    let code = query(bundleID, ask)
    return permissionResult(id, code)
}

enum BridgeRefusal: Error { case code(String) }
let appOperations: [String: (String, Set<String>, Set<String>)] = [
    "mail_accounts": ("Mail", [], []),
    "mail_recent": ("Mail", ["address"], ["address"]),
    "mail_send": ("Mail", ["request_id", "sender", "to", "subject", "body"], ["request_id", "sender", "to", "subject", "body"]),
    "calendar_lists": ("Calendar", [], []),
    "calendar_get": ("Calendar", ["calendar_id", "event_id"], ["calendar_id", "event_id"]),
    "calendar_create": ("Calendar", ["request_id", "calendar_id", "title", "start", "end", "notes", "location", "reminder_minutes"], ["request_id", "calendar_id", "title", "start", "end"]),
    "reminder_lists": ("Reminders", [], []),
    "reminder_get": ("Reminders", ["list_id", "reminder_id"], ["list_id", "reminder_id"]),
    "reminder_create": ("Reminders", ["request_id", "list_id", "title", "due", "notes"], ["request_id", "list_id", "title", "due"])
]
func refuse(_ code: String) throws -> Never { throw BridgeRefusal.code(code) }
func matches(_ value: String, _ pattern: String) -> Bool {
    value.range(of: pattern, options: .regularExpression) != nil
}
func appDate(_ value: Any?) throws -> Date {
    guard let text = value as? String, text.count <= 50,
          matches(text, "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]+)?(Z|[+-][0-9]{2}:[0-9]{2})$") else { try refuse("invalid_timestamp") }
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var date = formatter.date(from: text)
    if date == nil { formatter.formatOptions = [.withInternetDateTime]; date = formatter.date(from: text) }
    guard let date, let year = Int(text.prefix(4)), (1970...2200).contains(year) else { try refuse("invalid_timestamp") }
    return date
}
func validateAppInput(_ input: [String: Any]) throws {
    guard Set(input.keys) == Set(["app", "operation", "arguments"]),
          let operation = input["operation"] as? String, let app = input["app"] as? String,
          let args = input["arguments"] as? [String: Any], let spec = appOperations[operation],
          app == spec.0, Set(args.keys).isSubset(of: spec.1), spec.2.isSubset(of: Set(args.keys)) else { try refuse("unsupported_operation_or_arguments") }
    for (key, value) in args where key != "to" && key != "reminder_minutes" {
        let limit = ["body", "notes"].contains(key) ? 32000 : 1000
        guard let text = value as? String, text.count <= limit, !text.contains("\0"),
              !spec.2.contains(key) || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { try refuse("invalid_text") }
        if ["calendar_id", "event_id", "list_id", "reminder_id"].contains(key) {
            guard text.count <= 512, !matches(text, "[\\x00-\\x1f\\x7f]") else { try refuse("invalid_identifier") }
        }
    }
    if let request = args["request_id"] as? String, !matches(request, "^[A-Za-z0-9_-]{8,128}$") { try refuse("invalid_request_id") }
    if let value = args["reminder_minutes"] {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.rounded() == number.doubleValue, (0...40320).contains(number.intValue) else { try refuse("invalid_reminder_minutes") }
    }
    if operation == "mail_send" {
        guard let to = args["to"] as? [String], (1...20).contains(to.count), let sender = args["sender"] as? String else { try refuse("invalid_address") }
        for address in [sender] + to {
            guard address.count <= 254, matches(address, "^[^\\s<>@,;]+@[^\\s<>@,;]+\\.[^\\s<>@,;]+$") else { try refuse("invalid_address") }
        }
        guard let subject = args["subject"] as? String, !subject.contains("\n"), !subject.contains("\r") else { try refuse("invalid_subject") }
    }
    if operation == "mail_recent" {
        guard let address = args["address"] as? String, address.count <= 254,
              matches(address, "^[^\\s<>@,;]+@[^\\s<>@,;]+\\.[^\\s<>@,;]+$") else { try refuse("invalid_address") }
    }
    if operation == "calendar_create" {
        guard try appDate(args["end"]) > appDate(args["start"]) else { try refuse("invalid_event_interval") }
    }
    if operation == "reminder_create" { _ = try appDate(args["due"]) }
}
// Calendar uses Apple's public EventKit store, shared with the Calendar app.
// Readback opens a fresh store in a separate helper process and reads only the exact event.
func executeCalendar(_ input: [String: Any]) throws -> Any {
    let store = EKEventStore()
    let operation = input["operation"] as! String
    let args = input["arguments"] as! [String: Any]
    if operation == "calendar_lists" {
        let defaultID = store.defaultCalendarForNewEvents?.calendarIdentifier
        return store.calendars(for: .event).map { (calendar: EKCalendar) -> [String: Any] in
            var entry: [String: Any] = [:]
            entry["id"] = calendar.calendarIdentifier
            entry["name"] = calendar.title
            entry["writable"] = calendar.allowsContentModifications
            entry["isDefault"] = calendar.calendarIdentifier == defaultID
            return entry
        }
    }
    let calendarID = args["calendar_id"] as! String
    guard let calendar = store.calendar(withIdentifier: calendarID) else {
        return ["status": "not_found", "calendar_id": calendarID]
    }
    let formatter = ISO8601DateFormatter()
    // Built field by field: one large heterogeneous literal times out in Xcode 26.2's type checker.
    func fields(_ event: EKEvent, _ status: String) -> [String: Any] {
        let reminders: [Any] = (event.alarms ?? []).map { (alarm: EKAlarm) -> Any in
            if alarm.absoluteDate != nil { return NSNull() }
            let minutes: Double = -alarm.relativeOffset / 60
            return NSNumber(value: minutes)
        }
        var result: [String: Any] = [:]
        result["status"] = status
        result["calendar_id"] = calendar.calendarIdentifier
        result["id"] = event.eventIdentifier ?? ""
        result["title"] = event.title ?? ""
        result["start"] = formatter.string(from: event.startDate)
        result["end"] = formatter.string(from: event.endDate)
        result["reminder_minutes"] = reminders
        return result
    }
    if operation == "calendar_get" {
        guard let event = store.event(withIdentifier: args["event_id"] as! String),
              event.calendar.calendarIdentifier == calendarID else {
            return ["status": "not_found", "calendar_id": calendarID, "id": args["event_id"]!]
        }
        return fields(event, "found")
    }
    guard operation == "calendar_create", calendar.allowsContentModifications else { try refuse("calendar_not_writable") }
    let event = EKEvent(eventStore: store)
    event.calendar = calendar
    event.title = args["title"] as? String
    event.startDate = try appDate(args["start"])
    event.endDate = try appDate(args["end"])
    let startText = args["start"] as! String
    let offset = String(startText.suffix(6))
    let hours = Int(offset.dropFirst().prefix(2)) ?? 0
    let minutes = Int(offset.suffix(2)) ?? 0
    event.timeZone = TimeZone(secondsFromGMT: (offset.hasPrefix("-") ? -1 : 1) * (hours * 3600 + minutes * 60))
    event.notes = args["notes"] as? String
    event.location = args["location"] as? String
    if let minutes = args["reminder_minutes"] as? NSNumber {
        event.addAlarm(EKAlarm(relativeOffset: -minutes.doubleValue * 60))
    }
    try store.save(event, span: .thisEvent, commit: true)
    guard event.eventIdentifier != nil else { try refuse("calendar_saved_without_identifier") }
    return fields(event, "created")
}

func executeBundledScript(_ input: [String: Any]) throws -> Any {
    guard let path = Bundle.main.url(forResource: "apps", withExtension: "js"),
          let language = OSALanguage(forName: "JavaScript") else { try refuse("helper_resource_missing") }
    let source = try String(contentsOf: path, encoding: .utf8)
    let script = OSAScript(source: source, language: language)
    var error: NSDictionary?
    guard script.compileAndReturnError(&error) else { try refuse("helper_script_invalid") }
    let encoded = try JSONSerialization.data(withJSONObject: input, options: [.sortedKeys])
    guard let argument = String(data: encoded, encoding: .utf8) else { try refuse("invalid_input") }
    // The nested list is run(argv). OSAKit encodes it as an AppleEvent parameter.
    guard let descriptor = script.executeHandler(withName: "run", arguments: [[argument]], error: &error),
          let result = descriptor.stringValue, let data = result.data(using: .utf8), data.count <= 1_048_576 else {
        let number = (error?[OSAScriptErrorNumber] as? NSNumber)?.intValue
        if number == -1743 || number == -1744 { try refuse("automation_denied") }
        if number == -1712 { try refuse("app_timeout") }
        try refuse("app_operation_failed_\(number ?? 0)")
    }
    return try JSONSerialization.jsonObject(with: data)
}
func output(_ value: Any) {
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return }
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data([10]))
}
@main struct AppBridgeMain {
    static func main() {
        do {
            let flags = Array(CommandLine.arguments.dropFirst())
            if flags.count == 2 && ["--permission-status", "--request-permission"].contains(flags[0]) {
                output(try permission(flags[1], ask: flags[0] == "--request-permission"))
                return
            }
            if flags == ["--permission-protocol-test"] {
                // Only deterministic status mapping; no permission API or target app access.
                var prepared: [String] = []
                var queried: [String] = []
                let prepare: (String) -> Bool = { prepared.append($0); return true }
                let query: (String, Bool) -> OSStatus = { queried.append($0 + ($1 ? ":ask" : ":check")); return $1 ? 0 : -1744 }
                let status = try permission("mail", ask: false, prepare: prepare, query: query)
                let request = try permission("mail", ask: true, prepare: prepare, query: query)
                let failed = try permission("calendar", ask: true, prepare: { _ in false }, query: query)
                output(["protocol": 1, "mapping": [0, -1743, -1744, -600, -1].map { permissionResult("calendar", OSStatus($0)) },
                        "flow": ["prepared": prepared, "queried": queried, "status": status, "request": request, "failedLaunch": failed]])
                return
            }
            guard flags.isEmpty || flags == ["--validate-only"] || flags == ["--self-test"] else { try refuse("unsupported_launch_argument") }
            if flags == ["--self-test"] {
                // Fixed harmless script call. It never constructs an Application object.
                let result = try executeBundledScript(["app":"DAPA", "operation":"protocol_check", "arguments":["probe":"quote\"\\;\n中文"]])
                output(result)
                return
            }
            let data = FileHandle.standardInput.readData(ofLength: 131073)
            guard !data.isEmpty, data.count <= 131072, let input = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { try refuse("invalid_input") }
            try validateAppInput(input)
            if flags == ["--validate-only"] { output(["status":"input_validated", "executed":false]); return }
            if input["app"] as? String == "Calendar", queryPermission("com.apple.iCal", false) != noErr {
                try refuse("calendar_data_denied")
            }
            output(try (input["app"] as? String == "Calendar" ? executeCalendar(input) : executeBundledScript(input)))
        } catch {
            // Do not echo OSA error dictionaries: they can contain private app fields or arguments.
            let code: String
            if case BridgeRefusal.code(let value) = error { code = value } else { code = "helper_failed" }
            output(["error":["code":code, "message":"The app operation did not complete. Verify macOS Automation permission and app state before retrying."]])
            exit(1)
        }
    }
}
