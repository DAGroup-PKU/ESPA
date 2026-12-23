import XCTest
@testable import LLMCore

/// Small-model end-to-end check of the phone's OpenCode-aligned web tools:
/// `ESPA_LIVE_MODEL=qwen3:4b swift test --filter ESPAWebToolsSmallModelLiveTests`
/// Runs a tool loop against a local Ollama model with the unified 64K window.
final class ESPAWebToolsSmallModelLiveTests: XCTestCase {
    private var model: String? { ProcessInfo.processInfo.environment["ESPA_LIVE_MODEL"] }

    /// Transcript goes to stderr and, with ESPA_LIVE_LOG=<path>, to that file.
    private func log(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
        guard let path = ProcessInfo.processInfo.environment["ESPA_LIVE_LOG"] else { return }
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(Data((text + "\n").utf8)); try? h.close() }
    }

    private func toolJSON(_ s: ToolSchema) -> [String: Any] {
        var props: [String: Any] = [:]
        for p in s.parameters { props[p.name] = ["type": p.kind.rawValue, "description": p.description] }
        return ["type": "function", "function": [
            "name": s.name, "description": s.description,
            "parameters": ["type": "object", "properties": props,
                           "required": s.parameters.filter(\.required).map(\.name)]]]
    }

    private func chat(_ messages: [[String: Any]]) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:11434/api/chat")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 600
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model!, "stream": false, "think": false, "messages": messages,
            "tools": [toolJSON(ESPAWebTools.searchSchema), toolJSON(ESPAWebTools.fetchSchema)],
            "options": ["num_ctx": ContextPolicy.unifiedChatContext, "temperature": 0.2]])
        let (data, _) = try await URLSession.shared.data(for: req)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        return obj["message"] as? [String: Any] ?? [:]
    }

    private func run(_ question: String) async throws -> (answer: String, calls: [String]) {
        var messages: [[String: Any]] = [
            ["role": "system", "content": "You are ESPA, a helpful assistant. Answer in the user's language.\n\nDate: 2026-12-07.\n" + ESPAWebTools.instructions],
            ["role": "user", "content": question]]
        var calls: [String] = []
        for _ in 0..<8 {
            let msg = try await chat(messages)
            messages.append(msg)
            let toolCalls = msg["tool_calls"] as? [[String: Any]] ?? []
            if toolCalls.isEmpty { return ((msg["content"] as? String) ?? "", calls) }
            for call in toolCalls {
                let fn = call["function"] as? [String: Any] ?? [:]
                let name = fn["name"] as? String ?? ""
                let args = fn["arguments"] ?? [:]
                let argsJSON = String(data: try JSONSerialization.data(withJSONObject: args), encoding: .utf8) ?? "{}"
                let id = "\(name)\(argsJSON)"
                let result: (text: String, isError: Bool)
                if calls.contains(id) {
                    result = ("Repeated identical call; use the results you already have or answer.", true)
                } else {
                    result = await ESPAWebTools.call(name, argumentsJSON: argsJSON, baidu: nil)
                }
                calls.append(id)
                log("→ \(id)  [\(result.isError ? "error" : "ok"), \(result.text.count) chars]")
                messages.append(["role": "tool", "tool_name": name, "content": result.text])
            }
        }
        return ("", calls)
    }

    func testSmallModelSearchesAndAnswers() async throws {
        try XCTSkipUnless(model != nil)
        for q in ["IANA 是做什么的？请联网查证后回答并给出来源链接。",
                  "Swift 6 迁移指南的官方网址是什么？主要讲了哪些内容？"] {
            log("\n### \(q)")
            let (answer, calls) = try await run(q)
            log(answer)
            XCTAssertTrue(calls.contains { $0.hasPrefix("web_search") }, "model never searched")
            XCTAssertFalse(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "empty answer")
        }
    }
}
