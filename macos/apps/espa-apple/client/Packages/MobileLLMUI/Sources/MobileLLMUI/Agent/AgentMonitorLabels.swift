// SPDX-License-Identifier: MIT
import AgentContracts
import Foundation

/// How the Mac's ESPA server (server/espa/chat.mjs) names and annotates agent steps for the transfer monitor:
/// tool labels, card kinds, the step detail, the key point of a web result, and the per-site traffic rows parsed
/// from the "[ESPA网络]" lines. The iPhone's own agent runs use the same words so both monitors read alike.
enum AgentMonitorLabels {
    private static let toolLabels: [String: String] = [
        "shell": "终端命令", "bash": "终端命令", "write": "写入文件", "edit": "编辑文件", "apply_patch": "编辑文件",
        "read": "读取文件", "glob": "查找文件", "grep": "搜索内容", "list": "列出目录", "todowrite": "任务清单",
        "todoread": "任务清单", "task": "子代理", "skill": "技能", "webfetch": "网页读取", "execute": "工具检索",
    ]
    private static let toolKinds: [String: CodingStepKind] = [
        "shell": .command, "bash": .command, "write": .write, "edit": .edit, "apply_patch": .edit, "read": .read,
        "glob": .search, "grep": .search, "list": .search, "execute": .search,
    ]

    enum WebTool { case search, fetch }

    /// `web_search` / `web_fetch`, bare or as "<mcp server>_<tool>" (fetch_webpage is the older reader).
    static func webTool(_ name: String) -> WebTool? {
        if name == "fetch_webpage" { return .fetch }
        guard name.range(of: #"(?:^|_)web_(search|fetch)$"#, options: .regularExpression) != nil else { return nil }
        return name.hasSuffix("search") ? .search : .fetch
    }

    static func label(_ name: String) -> String {
        switch webTool(name) {
        case .search: return "联网搜索"
        case .fetch: return "网页读取"
        case nil: return toolLabels[name] ?? "工具 · " + name
        }
    }

    static func kind(_ name: String) -> CodingStepKind {
        webTool(name) != nil ? .search : toolKinds[name] ?? .other
    }

    /// The call's most telling argument (command, path, pattern, query or URL), at most 200 characters.
    static func detail(argumentsJSON: String) -> String? {
        guard let data = argumentsJSON.data(using: .utf8),
              let input = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        for key in ["command", "path", "filePath", "file_path", "pattern", "query", "url", "description"] {
            if let value = input[key] as? String {
                var masker = PrivacyMasker(destination: .monitor)
                return String(masker.mask(value, source: .toolArguments).prefix(200))
            }
        }
        return nil
    }

    struct TrafficRow: Equatable {
        let site: String
        let sent: Int
        let received: Int
        let source: String
        let result: String
    }

    /// "[ESPA网络] cn.bing.com · 上传 324 B · 下载 7788 B · 必应中国 · 9 条结果": one row per real HTTP exchange.
    static func traffic(_ text: String) -> [TrafficRow] {
        let pattern = #"^\[ESPA网络\] (\S+) · 上传 (\d+) B · 下载 (\d+) B · ([^·\n]+?) · ([^\n]+)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: false).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            let ns = line as NSString
            guard let m = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
            return TrafficRow(site: ns.substring(with: m.range(at: 1)), sent: Int(ns.substring(with: m.range(at: 2))) ?? 0,
                              received: Int(ns.substring(with: m.range(at: 3))) ?? 0,
                              source: ns.substring(with: m.range(at: 4)).trimmingCharacters(in: .whitespaces),
                              result: ns.substring(with: m.range(at: 5)).trimmingCharacters(in: .whitespaces))
        }
    }

    /// The key point of a web step for its card: what was found or read, not the whole result text.
    static func webSummary(_ tool: WebTool, text: String) -> String {
        var masker = PrivacyMasker(destination: .monitor)
        let body = masker.mask(text, source: .toolResult).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("[ESPA网络] ") }
        let firstLine = body.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }?
            .trimmingCharacters(in: .whitespaces)
        switch tool {
        case .search:
            let titles = body.compactMap { line -> String? in
                guard let r = line.range(of: #"^\d+\. "#, options: .regularExpression) else { return nil }
                return String(line[r.upperBound...])
            }
            guard !titles.isEmpty else { return firstLine.map { String($0.prefix(160)) } ?? "没有找到结果" }
            return "找到 \(titles.count) 条：" + titles.prefix(3).map { String($0.prefix(48)) }.joined(separator: "；")
                + (titles.count > 3 ? "…" : "")
        case .fetch:
            if let title = body.first(where: { $0.hasPrefix("网页：") }) {
                return "已读取 " + String(title.dropFirst(3).prefix(117))
            }
            return firstLine.map { String($0.prefix(160)) } ?? ""
        }
    }
}
