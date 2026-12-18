// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#if os(iOS) && !targetEnvironment(simulator)
import AppRuntime
import Darwin
import Foundation
import LLMCore
import LLMEngineLlama

/// One-shot launch request for device test harnesses: `launch-request.json` in the app's data
/// directory holds `{"arguments": [...], "environment": {...}, "stderrLog": "name.log"}`. The file is
/// removed before it is applied, so an ordinary later launch is unaffected.
enum DeviceLaunchRequest {
    static func consume(directory: URL) -> [String] {
        let url = directory.appending(path: "launch-request.json")
        guard let data = try? Data(contentsOf: url) else { return [] }
        try? FileManager.default.removeItem(at: url)
        guard let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        for (key, value) in request["environment"] as? [String: String] ?? [:] {
            setenv(key, value, 1)
        }
        if let name = request["stderrLog"] as? String, !name.contains("/") {
            let path = directory.appending(path: name).path
            if freopen(path, "w", stderr) != nil { setvbuf(stderr, nil, _IOLBF, 0) }
        }
        return request["arguments"] as? [String] ?? []
    }
}

enum DeepSeek41DeviceBenchmark {
    static func preflight(directory: URL) {
        let tmp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        var regions: [(UnsafeMutableRawPointer?, Int)] = []
        var mapError = 0
        defer {
            for (region, length) in regions { _ = munmap(region, length) }
            try? FileManager.default.removeItem(at: tmp)
        }
        if FileManager.default.createFile(atPath: tmp.path, contents: nil) {
            let fd = open(tmp.path, O_RDWR)
            if fd >= 0 {
                defer { close(fd) }
                // Model shards are read-only file mappings. Mapping a sparse file leaves the
                // phone's disk and physical memory usage untouched during this preflight.
                if ftruncate(fd, off_t(DeepSeek41Checkpoint.files.map(\.size).max() ?? 0)) == 0 {
                    for shard in DeepSeek41Checkpoint.files {
                        let length = Int(shard.size)
                        let region = mmap(nil, length, PROT_READ, MAP_SHARED, fd, 0)
                        if region == MAP_FAILED {
                            mapError = Int(errno)
                            break
                        }
                        regions.append((region, length))
                    }
                } else { mapError = Int(errno) }
            } else { mapError = Int(errno) }
        } else { mapError = Int(EIO) }
        let report: [String: Any] = ["physicalRAMBytes": ProcessInfo.processInfo.physicalMemory,
                                     "remainingMemoryBytes": MemoryProbe.availableBytes(),
                                     "mappedVirtualBytes": regions.reduce(0) { $0 + $1.1 },
                                     "mappedShards": regions.count, "mmapErrno": mapError]
        let url = directory.appending(path: "deepseek41-device-preflight.json")
        if let result = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) {
            try? result.write(to: url, options: .atomic)
            print("[DeepSeek41 preflight] " + String(decoding: result, as: UTF8.self))
        }
    }

    private enum Fixture: String {
        case arithmetic, chinese, code, continuation

        var prompt: String {
            switch self {
            case .arithmetic:
                "What is 7 multiplied by 8? Begin with the answer as digits, then explain the arithmetic in two short sentences."
            case .chinese:
                "用中文解释为什么雨后会闻到泥土的气味。说清楚气味是什么，以及它怎样进入空气。"
            case .continuation:
                "What was the label? Give only the label."
            case .code:
                "Write a Python function named sum_even that returns the sum of all even integers in a list. Give the code only, then show two assertions, one with negative values."
            }
        }

        var messages: [ChatTurn] {
            let request = ChatTurn(role: .user, content: prompt)
            guard self == .continuation else { return [request] }
            return [
                ChatTurn(role: .user, content: "Remember that the example label is winter-sun."),
                ChatTurn(role: .assistant, content: "The example label is winter-sun."),
                request
            ]
        }

        var maxTokens: Int {
            switch self {
            case .arithmetic: 32
            case .continuation: 12
            case .chinese, .code: 64
            }
        }

        func accepts(_ answer: String) -> Bool {
            switch self {
            case .arithmetic: answer.range(of: #"(?<![0-9])56(?![0-9])"#, options: .regularExpression) != nil
            case .chinese: answer.contains("土") && (answer.contains("菌") || answer.contains("土臭素"))
            case .continuation: answer.localizedCaseInsensitiveContains("winter-sun")
            case .code: answer.contains("def sum_even") && answer.contains("%")
            }
        }
    }

    static func run(directory: URL) async {
        let checkpoint = directory.appending(path: DeepSeek41Checkpoint.installedDirectory)
        let report = directory.appending(path: "deepseek41-device-benchmark.json")
        let engine = LlamaEngine()
        let environment = ProcessInfo.processInfo.environment
        let fixture = environment["ESPA_DS41_BENCHMARK_CASE"].flatMap(Fixture.init(rawValue:)) ?? .arithmetic
        let experts: Int32 = switch environment["ESPA_DS41_BENCHMARK_MODE"] {
        case "fast": 2
        case "full": 6
        default: 4
        }
        let context = environment["ESPA_DS41_BENCHMARK_CONTEXT"].flatMap(Int.init) ?? 256
        let contextLimit = max(128, min(context, DeepSeek41Checkpoint.contextLimit))
        var receipt: [String: Any] = [
            "status": "loading",
            "fixture": fixture.rawValue,
            "experts": experts,
            "contextTokenCap": contextLimit,
            "benchmarkID": environment["ESPA_DS41_BENCHMARK_ID"] ?? "",
            "physicalRAMBytes": ProcessInfo.processInfo.physicalMemory,
            "thermalStateStart": ProcessInfo.processInfo.thermalState.rawValue,
            "beforeLoadFootprintBytes": MemoryProbe.residentBytes()
        ]
        func save() {
            guard let result = try? JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys])
            else { return }
            try? result.write(to: report, options: .atomic)
        }

        save()
        do {
            let model = try LocalModelInspector.inspect(checkpoint)
            guard let variant = model.variants.first(where: { DeepSeek41Checkpoint.expertCount(for: $0) == experts }) else {
                throw LocalModelImportError.invalid("DeepSeek benchmark mode is unavailable.")
            }
            let loadStarted = ProcessInfo.processInfo.systemUptime
            try await engine.load(model: model, variant: variant, weightsDir: checkpoint, progress: { _ in })
            receipt["loadSeconds"] = ProcessInfo.processInfo.systemUptime - loadStarted
            receipt["status"] = "decoding"
            receipt["loadedFootprintBytes"] = MemoryProbe.residentBytes()
            save()

            let sampling = Sampling(temperature: 0, maxTokens: fixture.maxTokens, thinking: false, contextTokenCap: contextLimit)
            let start = ProcessInfo.processInfo.systemUptime
            var answer = ""
            var stats: Stats?
            for try await delta in engine.generate(messages: fixture.messages, params: sampling) {
                switch delta {
                case .answer(let text):
                    if answer.isEmpty { receipt["firstTokenSeconds"] = ProcessInfo.processInfo.systemUptime - start }
                    answer += text
                    receipt["answer"] = answer
                    save()
                case .done(let measured): stats = measured
                case .reasoning: break
                }
            }
            receipt["status"] = fixture.accepts(answer) ? "passed" : "unexpected_answer"
            receipt["promptTokens"] = stats?.promptTokens
            receipt["generatedTokens"] = stats?.genTokens
            receipt["decodeTPS"] = stats?.tokensPerSecond
            receipt["peakFootprintBytes"] = stats?.peakMemoryBytes
        } catch {
            receipt["status"] = "failed"
            receipt["error"] = error.localizedDescription
        }
        receipt["thermalStateEnd"] = ProcessInfo.processInfo.thermalState.rawValue
        save()
        await engine.unload()
    }
}
#endif
