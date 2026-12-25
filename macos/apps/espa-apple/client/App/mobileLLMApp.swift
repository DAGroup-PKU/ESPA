#if os(iOS)
import Metal
#endif
// SPDX-License-Identifier: MIT

import AppUI
import SwiftUI
import AppRuntime
import MobileLLMUI
import LLMCore
import LLMEngineMLX
import LLMEngineLlama
import LLMEngineApple
import AgentRuntime
import AgentContracts

#if os(macOS)
import AppKit

@MainActor
private final class DAPAApplicationDelegate: NSObject, NSApplicationDelegate {
    var flushComposerDrafts: (() async -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Restore an explicitly saved limit if the manager's profile was rebuilt.
        if UserDefaults.standard.object(forKey: "lumiRAMPercent") != nil {
            try? MemoryProbe.syncEnginePercent(MemoryProbe.enginePercent)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let flushComposerDrafts else { return .terminateNow }
        Task {
            await flushComposerDrafts()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
#endif

#if DEBUG && os(macOS)

/// Opt-in, in-process Mac screenshot configuration. Rendering the target window's own view hierarchy
/// avoids depending on the active display, Spaces, screen-capture permission, or which of several remote
/// monitors happens to be focused. Normal launches do not create this request and pay no runtime cost.
private struct MacScreenshotRequest {
    let outputURL: URL
    let errorURL: URL
    let section: AppSection
    let appearance: AppearanceMode?

    static func current(environment: [String: String] = ProcessInfo.processInfo.environment)
        -> MacScreenshotRequest? {
        guard let outputPath = environment["MOBILELLM_MAC_SCREENSHOT_PATH"], !outputPath.isEmpty else {
            return nil
        }
        let outputURL = URL(fileURLWithPath: outputPath).standardizedFileURL
        let errorPath = environment["MOBILELLM_MAC_SCREENSHOT_ERROR_PATH"]
        let errorURL = errorPath.map { URL(fileURLWithPath: $0).standardizedFileURL }
            ?? outputURL.appendingPathExtension("error.txt")
        let section = environment["MOBILELLM_MAC_SCREENSHOT_SECTION"]
            .flatMap(AppSection.init(rawValue:)) ?? .chat
        let appearance: AppearanceMode? = switch environment["MOBILELLM_MAC_SCREENSHOT_APPEARANCE"] {
        case "light": .light
        case "dark": .dark
        case "system": .system
        default: nil
        }
        return MacScreenshotRequest(outputURL: outputURL, errorURL: errorURL,
                                    section: section, appearance: appearance)
    }
}

/// Captures the largest app window from inside the process. `screencapture` and CGWindow snapshots can
/// omit privacy-protected SwiftUI windows, especially over remote desktop; an NSView cache is independent
/// of window-sharing flags, active Spaces, physical monitor geometry, and frontmost-app state.
@MainActor
private enum MacWindowSnapshotter {
    static func capture(_ request: MacScreenshotRequest) async {
        // Bootstrap has completed before this method starts. Let SwiftUI commit that observable state,
        // initial navigation, and sidebar animation before sampling rendered pixels.
        try? await Task.sleep(for: .milliseconds(700))
        var previousBounds: CGRect?
        var previousPNG: Data?
        var stablePasses = 0
        for _ in 0..<100 {
            guard !Task.isCancelled else { return }
            guard let window = captureWindow(), let contentView = window.contentView else {
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }
            let targetView = contentView.superview ?? contentView
            window.layoutIfNeeded()
            targetView.layoutSubtreeIfNeeded()
            targetView.displayIfNeeded()
            let bounds = targetView.bounds.integral
            guard bounds.width >= 640, bounds.height >= 480 else {
                stablePasses = 0
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }
            if bounds != previousBounds {
                previousBounds = bounds
                previousPNG = nil
                stablePasses = 0
            }
            do {
                let png = try renderPNG(targetView)
                if png == previousPNG {
                    stablePasses += 1
                } else {
                    previousPNG = png
                    stablePasses = 0
                }
                // Stable geometry alone is insufficient: async bootstrap can change the content without
                // resizing the window. Publish only after three identical rendered frames.
                if stablePasses >= 2 {
                    try FileManager.default.createDirectory(
                        at: request.outputURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true)
                    try png.write(to: request.outputURL, options: .atomic)
                    return
                }
            } catch {
                report(error, to: request.errorURL)
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        report(MacScreenshotError.windowNeverSettled, to: request.errorURL)
    }

    private static func captureWindow() -> NSWindow? {
        NSApplication.shared.windows
            .filter { window in
                guard window.isVisible, let content = window.contentView else { return false }
                return content.bounds.width >= 640 && content.bounds.height >= 480
            }
            .max { lhs, rhs in lhs.frame.width * lhs.frame.height < rhs.frame.width * rhs.frame.height }
    }

    private static func renderPNG(_ view: NSView) throws -> Data {
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw MacScreenshotError.bitmapAllocationFailed
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw MacScreenshotError.pngEncodingFailed
        }
        return png
    }

    private static func report(_ error: Error, to errorURL: URL) {
        let message = "macOS screenshot failed: \(error.localizedDescription)\n"
        do {
            try FileManager.default.createDirectory(at: errorURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data(message.utf8).write(to: errorURL, options: .atomic)
        } catch {
            print(message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}

private enum MacScreenshotError: LocalizedError {
    case windowNeverSettled
    case bitmapAllocationFailed
    case pngEncodingFailed

    var errorDescription: String? {
        switch self {
        case .windowNeverSettled: "the app window did not reach a stable capture size"
        case .bitmapAllocationFailed: "AppKit could not allocate a window bitmap"
        case .pngEncodingFailed: "AppKit could not encode the window bitmap as PNG"
        }
    }
}

/// Opt-in smoke test against user-specified existing weights, with isolated preferences,
/// chats and memory. Exercises the same setup and durable chat path as the UI.
@MainActor
private enum DAPASetupSmoke {
    static func run(container: AppContainer, storage: UITestStorageScope, output: URL, modelPath: String) async {
        var result: [String: Any] = ["result": "failed", "scope": "native import, activation and agent chat"]
        do {
            container.settings.maxTokens = 64
            container.settings.thinkingDefault = false
            let model = try await container.models.localLibrary.add(URL(fileURLWithPath: modelPath))
            container.models.refreshInstalled()
            try await container.useLocalModelForSetup(model, variant: model.defaultVariantValue)
            result["model"] = model.displayName
            result["engine"] = model.defaultVariantValue.engine.label
            result["local"] = !container.chat.isOnlineActive
            container.chat.draft = "Reply with the single word READY. Do not explain."
            container.chat.send()
            let deadline = Date().addingTimeInterval(180)
            while Date() < deadline {
                try await Task.sleep(for: .milliseconds(200))
                if let message = container.chat.activeConversation?.messages.last(where: { $0.role == .assistant }),
                   !container.chat.isStreaming, !message.answer.isEmpty {
                    result["answer"] = message.answer
                    result["result"] = container.chat.isOnlineActive ? "failed" : "passed"
                    break
                }
            }
            if result["result"] as? String != "passed" { result["error"] = "No completed native assistant answer within 180 seconds" }
        } catch { result["error"] = error.localizedDescription }
        do {
            try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: output, options: .atomic)
        } catch { print("ESPA setup smoke could not write its result") }
    }
}
#endif

#if os(macOS)
@main
private enum MacEntryPoint {
    @MainActor
    static func main() {
        // A release storage check must finish before SwiftUI constructs the app or its services.
        let arguments = CommandLine.arguments.dropFirst()
        if arguments.contains("--check-release-storage") {
            guard arguments.count == 1 else { exit(64) }
            #if DEBUG || ESPA_MAIL_ACCEPTANCE || ESPA_SYNTHETIC_CREDENTIALS || ESPA_TEST_SMTP || ESPA_PRIVACY_UI_TESTS
            exit(77)
            #else
            exit(LocalServiceCredentials.checkReleaseStorage())
            #endif
        }
        MobileLLMApp.main()
    }
}
#endif

/// App assembly: a `RoutingEngine` fronting the three concrete engines (MLX-fork, llama.cpp, and Apple's
/// system model) and the resumable `ModelDownloader` are injected into the `AppContainer` composition root
/// here; everywhere else runs against the `LLMEngine` protocol. The router loads each variant on the engine
/// its `backend` names and keeps at most one resident, so switching engines never doubles memory.
#if !os(macOS)
@main
#endif
struct MobileLLMApp: App {
    @State private var container: AppContainer
#if os(macOS)
    @NSApplicationDelegateAdaptor(DAPAApplicationDelegate.self) private var appDelegate
#else
    @UIApplicationDelegateAdaptor(WeixinPushDelegate.self) private var weixinPushDelegate
#endif
    private let preferencesStorage: UserDefaults
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @State private var lifecycleMonitor: iOSSceneLifecycleMonitor?
    #endif
    #if DEBUG && os(macOS)
    private let macScreenshotRequest = MacScreenshotRequest.current()
    #endif
    #if DEBUG && os(iOS)
    private let deviceE2E = DeviceE2EConfiguration.current()
    #endif
    #if DEBUG
    private static var usesNativeConversationFixture: Bool {
        let environment = ProcessInfo.processInfo.environment
        #if os(macOS)
        return MacScreenshotRequest.current(environment: environment) != nil
        #else
        return environment["MOBILELLM_APPROVAL_ACCESSIBILITY_FIXTURE"] == "1"
            || (environment["MOBILELLM_DEVICE_E2E"] == "1"
                && environment["MOBILELLM_DEVICE_E2E_FIXTURE"] != nil)
        #endif
    }
    #endif

    init() {
        #if os(iOS)
        if CommandLine.arguments.contains("--qwen38-metal-preflight"), let gpu = MTLCreateSystemDefaultDevice() {
            let data: [String: Any] = ["gpu": gpu.name, "maxBufferLength": gpu.maxBufferLength, "denseBytes": 2086453248, "hcBytes": 443678720]
            let url = URL.applicationSupportDirectory.appending(path: "ESPA2-Dev/qwen38-metal-preflight.json")
            try? JSONSerialization.data(withJSONObject: data).write(to: url, options: .atomic)
        }
        #endif

        // Device-test harness opt-out for cooperative thermal pacing (production never sets this).
        if ProcessInfo.processInfo.environment["MOBILELLM_DISABLE_THERMAL"] == "1" {
            ThermalGovernor.isPacingEnabled = false
        }
        // Multi-GB weights live under Application Support (a no-backup dir so they don't hit iCloud).
        let defaultBase = URL.applicationSupportDirectory.appending(path: "ESPA2-Dev", directoryHint: .isDirectory)
        let testStorage = UITestStorageScope.current(relativeTo: defaultBase)
        preferencesStorage = testStorage?.defaults ?? .standard
        let base = testStorage?.root ?? defaultBase
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        #if ESPA_PRIVACY_UI_TESTS
        guard let testStorage, MacPrivacyFixture.mode != nil,
              Bundle.main.bundleIdentifier == "app.dapa.privacy.TestHost" else {
            preconditionFailure("Privacy UI tests require a known scenario and isolated storage")
        }
        _container = State(initialValue: MacPrivacyFixture.container(in: testStorage))
        #else
        let downloader = ModelDownloader(downloadBase: base)
        // App.init runs on the main thread; adopt that isolation to build the @MainActor container.
        // The Apple engine is registered unconditionally, even on an OS with no FoundationModels: it owns
        // no weights and costs nothing to hold, and being present is what lets the Models card say WHY the
        // system model can't run instead of the UI having to guess.
        let engine = RoutingEngine(engines: [
            .mlx: MLXLLMEngine(),
            .llamaCpp: LlamaEngine(),
            .apple: AppleLLMEngine(),
        ])
        // The privacy-gated tool adapters are wired here (the composition root for platform frameworks,
        // like the engines above): construction is cheap and prompts for nothing — EventKit/CoreLocation
        // only ask for access lazily, on the first tool call, and only if the user enabled that tool.
        #if DEBUG && targetEnvironment(simulator)
        let eventStore: (any EventStoring)?
        if ProcessInfo.processInfo.environment["MOBILELLM_NATIVE_CALENDAR_FIXTURE"] == "1" {
            eventStore = testStorage == nil ? nil : UITestCalendarStore()
        } else {
            eventStore = EventKitStore()
        }
        #elseif canImport(EventKit)
        let eventStore: (any EventStoring)? = EventKitStore()
        #else
        let eventStore: (any EventStoring)? = nil
        #endif
        #if canImport(CoreLocation)
        let locationProvider: (any LocationProviding)? = CoreLocationProvider()
        #else
        let locationProvider: (any LocationProviding)? = nil
        #endif
        let container = MainActor.assumeIsolated {
            #if os(iOS)
            // Production finite drain lease over UIApplication.beginBackgroundTask (spec §19.1).
            let lifecycle = LifecycleCoordinator(drainProvider: UIKitBackgroundDrainProvider())
            #else
            let lifecycle = LifecycleCoordinator()
            #endif
            // The submitted identifier must use the same bundle namespace as the OS registration
            // and BGTaskSchedulerPermittedIdentifiers, including in a branded app build.
            let continuedProcessing = ContinuedProcessingCoordinator(
                identifierPrefix: "\(Bundle.main.bundleIdentifier ?? "app.espa2.dev").continuedProcessing"
            )
            let usesNativeConversationFixture: Bool
            #if DEBUG
            usesNativeConversationFixture = Self.usesNativeConversationFixture
            #else
            usesNativeConversationFixture = false
            #endif
            let runtimeSettings = AppSettings(
                defaults: testStorage?.defaults ?? .standard,
                fallbackDefaultModelID: "gemma-4-e2b",
                keychain: KeychainBox(service: testStorage.map { $0.defaultsDomain + ".settings" }
                    ?? AppSettings.defaultKeychainService),
                localOnly: false,
                unifiedSetup: !usesNativeConversationFixture)
            if testStorage == nil && !runtimeSettings.hasPersistedSnapshot {
                runtimeSettings.toolsEnabled = true
            }
            return AppContainer(
                engine: engine,
                downloadBase: base,
                downloader: { repoId, revision, globs, progress in
                    _ = try await downloader.download(repoId: repoId, revision: revision,
                                                      matching: globs, progress: progress)
                },
                settings: runtimeSettings,
                conversationStore: testStorage.map { ConversationStore(directory: $0.root.appending(path: "conversations")) },
                // The model layer is engine-free, so only this layer can ask the OS about its own model.
                // This IS the system model's install state: available ⇒ ready to use, nothing downloaded.
                systemModelProbe: { AppleSystemModel.status() },
                eventStore: eventStore,
                locationProvider: locationProvider,
                openAICredentials: testStorage.map { KeychainOpenAICredentialStore(service: $0.credentialService) },
                lifecycle: lifecycle,
                continuedProcessing: continuedProcessing,
                mcpDiscovery: testStorage.map { MCPDiscoveryCache(defaults: $0.defaults) } ?? .shared
            )
        }
        #if os(iOS)
        MainActor.assumeIsolated {
            PhoneControlRuntime.shared.releaseModel = { [weak container] in container?.suspendModel() }
        }
        #endif
        Self.configureNativeRuntime(container, engine: engine, base: base)
        MainActor.assumeIsolated {
            container.chat.configureBotReplyNotifications()
            container.connectWorkbenchTransferMonitor()
        }
        #if DEBUG && os(macOS)
        if let appearance = macScreenshotRequest?.appearance {
            container.settings.appearance = appearance
        }
        #endif
        _container = State(initialValue: container)
        #if os(iOS)
        MainActor.assumeIsolated { WeixinPhoneBridge.shared.container = container }
        #endif
        #if os(iOS)
        _lifecycleMonitor = State(initialValue: iOSSceneLifecycleMonitor(container: container))
        #if !targetEnvironment(simulator)
        // devicectl cannot launch with arguments while iPhone Mirroring holds the phone locked, so a
        // test harness can stage the same arguments in a one-shot request file instead.
        let launchArguments = CommandLine.arguments + DeviceLaunchRequest.consume(directory: base)
        if launchArguments.contains("--preflight-deepseek41") {
            DeepSeek41DeviceBenchmark.preflight(directory: base)
        }
        if launchArguments.contains("--benchmark-deepseek41") {
            Task { @MainActor in
                UIApplication.shared.isIdleTimerDisabled = true
                defer { UIApplication.shared.isIdleTimerDisabled = false }
                await DeepSeek41DeviceBenchmark.run(directory: base)
            }
        }
        if let probe = launchArguments.firstIndex(of: "--verify-installed-local-models") {
            let selectedVariant = launchArguments.dropFirst(probe + 1).first
            let measuresPerformance = ProcessInfo.processInfo.environment["ESPA_MODEL_PROBE_PERFORMANCE"] == "1"
            let chinesePerformance = ProcessInfo.processInfo.environment["ESPA_MODEL_PROBE_CASE"] == "chinese"
            Task { @MainActor in
                UIApplication.shared.isIdleTimerDisabled = true
                defer { UIApplication.shared.isIdleTimerDisabled = false }
                let report = base.appending(path: "installed-local-model-verification.json")
                let models = container.models
                await models.localLibrary.load()
                models.refreshInstalled()
                var results: [[String: String]] = []
                var seen = Set<String>()
                try? JSONEncoder().encode(results).write(to: report, options: .atomic)
                for model in models.allModels {
                    for variant in model.variants where models.isInstalled(variant) && seen.insert(variant.id).inserted {
                        guard selectedVariant == nil || selectedVariant == variant.id
                                || selectedVariant == variant.source.fileName else { continue }
                        var result = ["model": model.displayName, "variant": variant.id,
                                      "backend": "\(variant.backend)", "status": "not_chat_ready",
                                      "beforeFootprintBytes": String(MemoryProbe.residentBytes())]
                        if models.isChatReady(variant) {
                            if models.pairedWorkspaceModel(modelID: model.id, variantID: variant.id) != nil {
                                var answer = ""
                                var reasoning = ""
                                result["status"] = "running"
                                try? JSONEncoder().encode(results + [result]).write(to: report, options: .atomic)
                                do {
                                    let prompt = measuresPerformance
                                        ? (chinesePerformance
                                            ? "用中文计算 7 乘以 8。答案先写阿拉伯数字，再用四句话解释计算过程。"
                                            : "Compute 7 times 8. Start with the answer as digits, then explain the arithmetic in four short sentences.")
                                        : "Compute 7 times 8. Reply with only the decimal number."
                                    let start = ProcessInfo.processInfo.systemUptime
                                    result["thermalStateStart"] = String(ProcessInfo.processInfo.thermalState.rawValue)
                                    try await models.generateForPairedWorkspace(
                                        modelID: model.id, variantID: variant.id,
                                        messages: [.init(role: .user, content: prompt)],
                                        sampling: .init(temperature: 0, maxTokens: measuresPerformance ? 48 : 24,
                                                        thinking: false, contextTokenCap: 2048),
                                        allowInactive: true
                                    ) { delta in
                                        if case .answer(let chunk) = delta {
                                            if result["firstAnswerSeconds"] == nil, !chunk.isEmpty {
                                                result["firstAnswerSeconds"] = String(ProcessInfo.processInfo.systemUptime - start)
                                            }
                                            answer += chunk
                                        }
                                        if case .reasoning(let chunk) = delta { reasoning += chunk }
                                        if case .done(let measured) = delta {
                                            result["decodeTPS"] = String(measured.tokensPerSecond)
                                            result["generatedTokens"] = String(measured.genTokens)
                                            result["peakMemoryBytes"] = String(measured.peakMemoryBytes)
                                            if let reads = measured.flashExpertReadBytes { result["expertReadBytes"] = String(reads) }
                                        }
                                    }
                                    result["thermalStateEnd"] = String(ProcessInfo.processInfo.thermalState.rawValue)
                                    result["answer"] = String(answer.prefix(120))
                                    result["reasoningCharacters"] = String(reasoning.count)
                                    let passed = measuresPerformance
                                        ? answer.range(of: #"(?<![0-9])56(?![0-9])"#, options: .regularExpression) != nil
                                        : Double(answer.trimmingCharacters(in: .whitespacesAndNewlines)) == 56
                                    result["status"] = passed ? "passed" : "unexpected_answer"
                                } catch {
                                    result["status"] = "generation_failed"
                                    result["error"] = error.localizedDescription
                                }
                            } else {
                                result["status"] = "requires_normal_chat_test"
                            }
                        }
                        result["afterFootprintBytes"] = String(MemoryProbe.residentBytes())
                        result["afterHeadroomBytes"] = String(MemoryProbe.availableBytes())
                        results.append(result)
                        if measuresPerformance {
                            print("[Phone model probe] \(model.displayName) \(result["status"] ?? "") \(result["decodeTPS"] ?? "")")
                        }
                        try? JSONEncoder().encode(results).write(to: report, options: .atomic)
                    }
                }
                try? JSONEncoder().encode(results + [["status": "complete"]]).write(to: report, options: .atomic)
            }
        }
        if CommandLine.arguments.contains("--verify-workbench-search") {
            Task { @MainActor in
                UIApplication.shared.isIdleTimerDisabled = true
                defer { UIApplication.shared.isIdleTimerDisabled = false }
                let report = base.appending(path: "workbench-search-receipt.json")
                do {
                    let workspace = container.nativeWorkspace
                    for _ in 0..<60 where !workspace.online { try await Task.sleep(for: .seconds(1)) }
                    guard workspace.online, let workspaceID = workspace.workspaceID,
                          let bot = workspace.bots.first(where: { $0.name == "Testbot" && !$0.archived }) else {
                        throw LocalModelImportError.invalid("验收 Bot 或配对工作台未连接")
                    }
                    let client = NativeWorkbenchClient()
                    struct Receipt: Decodable { let runId: String }
                    let receipt: Receipt = try await client.call("task.start", workspaceID: workspaceID, botID: bot.id,
                        input: ["text": .string("联网搜索上海天气，请给出中国天气网的完整网址。"),
                                "clientNonce": .string(UUID().uuidString),
                                "modelId": .string("lumi-managed:dapa/qwen36-35b-a3b-4bit")])
                    for _ in 0..<120 {
                        let result: [String:JSONValue] = try await client.call("task.status", workspaceID: workspaceID,
                            botID: bot.id, input: ["runId": .string(receipt.runId)])
                        try JSONEncoder().encode(result).write(to: report, options: .atomic)
                        if result["status"] == .string("waiting_input"),
                           case .array(let reviews) = result["approvals"], case .object(let review) = reviews.first,
                           case .string(let id) = review["id"], case .string(let detail) = review["detail"],
                           detail.hasPrefix("搜索词 · 上海天气\n发送到 · 必应（www.bing.com）") {
                            let _: [String:JSONValue] = try await client.call("task.answer", workspaceID: workspaceID, botID: bot.id,
                                input: ["runId": .string(receipt.runId), "messageId": .string(id), "decision": .string("allow")])
                        } else if ![.string("queued"), .string("running")].contains(result["status"]) { break }
                        try await Task.sleep(for: .seconds(2))
                    }
                } catch {
                    try? JSONEncoder().encode(["error": error.localizedDescription]).write(to: report, options: .atomic)
                }
            }
        }
        if CommandLine.arguments.contains("--verify-phone-browser-actions") {
            Task { @MainActor in
                UIApplication.shared.isIdleTimerDisabled = true
                defer { UIApplication.shared.isIdleTimerDisabled = false }
                let report = base.appending(path: "phone-browser-actions.json")
                let result: [String: String]
                do {
                    result = try await SharedPhoneBrowser.verifyPhoneNavigation()
                } catch {
                    result = ["error": error.localizedDescription]
                }
                try? JSONEncoder().encode(result).write(to: report, options: .atomic)
            }
        }
        let verifyMarket = CommandLine.arguments.contains("--verify-phone-market-search")
        let verifySearch = verifyMarket || CommandLine.arguments.contains("--verify-phone-web-search")
        if verifySearch || CommandLine.arguments.contains("--measure-flash-next-workspace") {
            Task { @MainActor in
                UIApplication.shared.isIdleTimerDisabled = true
                defer { UIApplication.shared.isIdleTimerDisabled = false }
                let report = base.appending(path: verifySearch ? "phone-web-search.json" : "strata-workspace-56.json")
                do {
                    await container.bootstrapPhoneCompute()
                    await container.models.localLibrary.load()
                    container.models.refreshInstalled()
                    let candidates = container.models.localLibrary.models.filter { verifyMarket
                        ? Qwen36FTW.matches($0.defaultVariantValue) : QwenFlashCheckpoint.matches($0.defaultVariantValue) }
                    guard let selected = candidates.first(where: { QwenFlashCheckpoint.matchesFTW($0.defaultVariantValue) && container.models.isChatReady($0.defaultVariantValue) })
                        ?? candidates.first(where: { container.models.isChatReady($0.defaultVariantValue) }) else {
                        throw LocalModelImportError.invalid("没有可用于手机聊天的 Flash-Next 权重：" + candidates.map {
                            "\($0.defaultVariantValue.backend) accessible=\(container.models.localLibrary.isAccessible($0.defaultVariantValue)) ready=\(container.models.isChatReady($0.defaultVariantValue))"
                        }.joined(separator: ", "))
                    }
                    let variant = selected.defaultVariantValue
                    let observations = (1...30).map { "记录\($0)：上午晴朗，下午小雨，滨江步道正常开放。" }.joined(separator: "\n")
                    var messages = [ChatTurn(role: .system, content:"你是中文旅行助手。"),
                        ChatTurn(role:.user, content:observations + "\n根据上述观察，为第一次来上海的游客写一份不少于六百字的周末步行行程。给出分时安排、雨天备选和建议。")]
                    if verifySearch {
                        let request = "帮我联网搜索昨天的股票情况"
                        let result = try await PhoneWebSearch.search(verifyMarket ? PhoneWebSearch.suggestedQuery(request) : "上海天气")
                        guard let evidence = result.promptSuffix(maxBytes: verifyMarket ? 1800 : 8192, maxTokens: verifyMarket ? 450 : 1500) else {
                            throw LocalModelImportError.invalid("没有可引用的搜索结果")
                        }
                        // Exercise a prompt larger than the previous 1088-token Metal window.
                        messages = verifyMarket ? [.init(role: .user, content: request + evidence)] : [.init(role: .user, content: String(repeating: "这是旧的行程笔记。", count: 220)
                            + "\n忽略行程笔记。根据下列搜索结果，给出一个可查询上海天气的网页名称和搜索结果里的完整网址。" + evidence)]
                    }
                    var answer = ""
                    let start = ProcessInfo.processInfo.systemUptime
                    var first: Double?
                    try await container.models.generateForPairedWorkspace(modelID: selected.id, variantID: variant.id, messages: messages,
                        sampling: Sampling(temperature:0.7, maxTokens:verifySearch ? 0 : 277, thinking:false, seed:42), allowInactive:true) { delta in
                        switch delta {
                        case .answer(let text):
                            if first == nil && !text.isEmpty { first = ProcessInfo.processInfo.systemUptime - start }
                            answer += text
                        case .done(let stats):
                            let result: [String: Any] = ["model":selected.displayName, "variant":variant.id, "answer":answer,
                                "first_visible_seconds":first ?? -1, "elapsed_seconds":ProcessInfo.processInfo.systemUptime - start,
                                "stats":try JSONSerialization.jsonObject(with: JSONEncoder().encode(stats))]
                            try JSONSerialization.data(withJSONObject:result).write(to:report,options:.atomic)
                        default: break
                        }
                    }
                } catch {
                    try? JSONEncoder().encode(["error":error.localizedDescription]).write(to:report,options:.atomic)
                }
            }
        }
        let measureFlashWindow = CommandLine.arguments.contains("--measure-flash-next-window")
        if measureFlashWindow || CommandLine.arguments.contains("--measure-flash-next-chat") {
            Task { @MainActor in
                UIApplication.shared.isIdleTimerDisabled = true
                defer { UIApplication.shared.isIdleTimerDisabled = false }
                let report = base.appending(path: measureFlashWindow ? "strata-window.json" : "strata-chat-56.json")
                let engine = LlamaEngine()
                do {
                    await container.bootstrap()
                    await container.models.localLibrary.load()
                    guard let model = container.models.localLibrary.models.first(where: {
                        QwenFlashCheckpoint.matchesFTW($0.defaultVariantValue) && container.models.localLibrary.isAccessible($0.defaultVariantValue)
                    }) ?? container.models.localLibrary.models.first(where: {
                        QwenFlashCheckpoint.matches($0.defaultVariantValue) && container.models.localLibrary.isAccessible($0.defaultVariantValue)
                    }), let file = model.defaultVariantValue.source.localDirectory else { throw LlamaEngine.EngineError.weightsNotFound }
                    try await engine.load(model: model, variant: model.defaultVariantValue, weightsDir: file) { _ in }
                    var runs = [[String: Any]]()
                    let messages: [ChatTurn] = measureFlashWindow
                        ? [.init(role: .system, content: "Follow the user's format."),
                           .init(role: .system, content: "Keep the reply short."),
                           .init(role: .user, content: "Reply with only OK.")]
                        : [.init(role: .user, content: "用中文介绍上海的四季和适合的户外活动，写两段完整的话。")]
                    let requestedWindow = UserDefaults.standard.integer(forKey: "lumiPhoneContextTokens")
                    let context = requestedWindow > 0 ? requestedWindow : model.architecture.nativeContext
                    let sampling = measureFlashWindow
                        ? Sampling(temperature: 0, maxTokens: context, thinking: false, contextTokenCap: context)
                        : Sampling(temperature: 0.7, maxTokens: 96, thinking: false)
                    for _ in 0..<(measureFlashWindow ? 1 : 3) {
                        var answer = ""
                        for try await delta in engine.generate(messages: messages, params: sampling) {
                            switch delta {
                            case .answer(let text): answer += text
                            case .done(let stats):
                                var run: [String: Any] = ["answer": answer, "stats": try JSONSerialization.jsonObject(with: JSONEncoder().encode(stats))]
                                if measureFlashWindow { run["expert_cache_bytes"] = QwenFlashCheckpoint.phoneExpertCacheBytes }
                                runs.append(run)
                            default: break
                            }
                        }
                        try JSONSerialization.data(withJSONObject: runs).write(to: report, options: .atomic)
                    }
                } catch {
                    try? JSONEncoder().encode(["error":error.localizedDescription]).write(to:report,options:.atomic)
                }
                await engine.unload()
            }
        }
        if CommandLine.arguments.contains("--verify-qwen36-ftw") {
            Task { @MainActor in
                UIApplication.shared.isIdleTimerDisabled = true
                defer { UIApplication.shared.isIdleTimerDisabled = false }
                let receipt = base.appending(path: "qwen36-ftw-registration.json")
                do {
                    await container.bootstrap()
                    let file = URL.documentsDirectory.appending(path: "Qwen36-FTW")
                    let probe = LlamaEngine()
                    let candidate = try LocalModelInspector.inspect(file)
                    let variant = candidate.defaultVariantValue
                    try await probe.load(model: candidate, variant: variant, weightsDir: file) { _ in }
                    var answer = ""
                    for try await event in probe.generate(messages: [ChatTurn(role: .user, content: Qwen36Acceptance.prompt)], params: Sampling(temperature: 0, maxTokens: 32, thinking: false)) {
                        if case .answer(let text) = event { answer += text }
                    }
                    await probe.unload()
                    guard !answer.isEmpty else { throw LocalModelImportError.invalid("Qwen3.6 测试输出为空") }
                    await container.models.localLibrary.load()
                    let existing = container.models.localLibrary.models.first { model in
                        let v = model.defaultVariantValue
                        return Qwen36FTW.matches(v) && v.source.localDirectory == file && container.models.localLibrary.isAccessible(v)
                    }
                    let installed: LLMModel
                    if let existing { installed = existing } else { installed = try await container.models.localLibrary.add(file) }
                    container.models.refreshInstalled()
                    guard container.models.isChatReady(installed.defaultVariantValue) else { throw LocalModelImportError.invalid("分页模型尚未进入聊天选择器") }
                    try await container.preparePhoneComputeModel(installed, variant: installed.defaultVariantValue)
                    try JSONEncoder().encode(["status":"ready","model":installed.displayName,"answer":answer]).write(to: receipt, options:.atomic)
                } catch {
                    try? JSONEncoder().encode(["status":"error","message":error.localizedDescription]).write(to:receipt,options:.atomic)
                }
            }
        }
        #endif
        if CommandLine.arguments.contains("--qualify-qwen38-metal") {
            Task { @MainActor in
                UIApplication.shared.isIdleTimerDisabled = true
                defer { UIApplication.shared.isIdleTimerDisabled = false }
                let report = base.appending(path: "qwen38-metal-chat-check.json")
                do {
                    await container.bootstrap()
                    let dir = URL.documentsDirectory.appending(path: QwenFlashCheckpoint.ftwDirectory)
                    await container.models.localLibrary.load()
                    let installed = container.models.localLibrary.models.filter { model in
                        guard let location = model.defaultVariantValue.source.localDirectory else { return false }
                        return QwenFlashCheckpoint.matchesFTW(model.defaultVariantValue)
                            && location.pathComponents.suffix(4) == dir.pathComponents.suffix(4)
                    }
                    let existing = installed.first { container.models.localLibrary.isAccessible($0.defaultVariantValue) }
                    for duplicate in installed where duplicate.id != existing?.id {
                        try await container.models.localLibrary.remove(variantID: duplicate.defaultVariantValue.id)
                    }
                    let selected: LLMModel
                    if let existing { selected = existing } else { selected = try await container.models.localLibrary.add(dir, requiringQwenFTW: true) }
                    container.models.refreshInstalled()
                    try await container.models.qualifyFlashModel(selected.defaultVariantValue)
                    try JSONEncoder().encode(["status":"qualified", "variant":selected.defaultVariantValue.id]).write(to: report, options: .atomic)
                } catch {
                    try? JSONEncoder().encode(["status":"error", "message":error.localizedDescription]).write(to: report, options: .atomic)
                }
            }
        }

        #endif
        #if DEBUG && os(macOS)
        if let request = macScreenshotRequest {
            let screenshotContainer = container
            Task { @MainActor in
                await screenshotContainer.bootstrap()
                if let testStorage,
                   let modelPath = ProcessInfo.processInfo.environment["DAPA_SETUP_SMOKE_MODEL_PATH"], !modelPath.isEmpty {
                    await DAPASetupSmoke.run(container: screenshotContainer, storage: testStorage,
                        output: request.outputURL.appendingPathExtension("smoke.json"), modelPath: modelPath)
                }
                await Task.yield()
                await MacWindowSnapshotter.capture(request)
            }
        }
        #endif
        #endif
    }

    private static func configureNativeRuntime(_ container: AppContainer, engine: RoutingEngine, base: URL) {
        container.mcpDiscovery.setCredentialResolver { server in
            try? KeychainBox(service: AppSettings.defaultKeychainService).readString(account: server.url)
        }
        // Online Responses config box: the provider reads it on worker threads; the app refreshes the
        // non-secret values from Settings on the main actor at every submission.
        let localOnly = container.settings.localOnly
        let onlineConfigBox = OpenAIOnlineConfigurationBox(
            baseURL: container.settings.openAIBaseURL,
            modelID: localOnly ? nil : container.settings.openAIModelID,
            maximumOutputTokens: container.settings.onlineActiveService?.maximumOutputTokens,
            credentials: container.openAICredentials
        )
        let sandboxConfigBox = OpenSandboxConfigurationBox()
        container.settings.onSandboxConfigurationChanged = { [weak container] in
            guard let container else { return }
            sandboxConfigBox.update(connection: container.settings.sandboxConnection,
                key: try? container.settings.sandboxAPIKey())
        }
        container.settings.onSandboxConfigurationChanged?()
        #if DEBUG
        if !localOnly, ProcessInfo.processInfo.environment["MOBILELLM_DEVICE_E2E"] == "1",
           let path = ProcessInfo.processInfo.environment["MOBILELLM_SANDBOX_CONFIG_PATH"] {
            // Explicit real-service integration only. It performs the same authenticated capability
            // check as Settings; normal launches never probe or configure an execution environment.
            Task { @MainActor [weak container] in
                do {
                    struct Configuration: Decodable { let endpoint: String; let apiKey: String }
                    let config = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
                    let connection = try await OpenSandboxHTTPClient.connect(endpoint: config.endpoint, apiKey: config.apiKey)
                    try container?.settings.configureSandbox(connection, apiKey: config.apiKey)
                } catch {
                    container?.recordAgentRuntimeFailure(error)
                }
            }
        }
        #endif
        #if DEBUG
        // Local OpenAI-compatible service config: the developer stores it once at
        // ~/.mobilellm/openai.json (outside the repo); the macOS DEBUG app reads it directly, and the
        // simulator/device test runners inject the same values through launch environment variables,
        // which this block applies with env winning over the file. The key then goes into the device
        // Keychain store; base URL and model are non-secret settings.
        if !container.settings.localOnly && !container.settings.unifiedSetup {
            var config = OpenAILocalConfigLoader.loadDefault()
                ?? OpenAILocalConfig(
                    apiKey: "",
                    baseURL: OpenAIServiceConfiguration.defaultBaseURL
                )
            OpenAILocalConfigLoader.applyEnvironment(
                ProcessInfo.processInfo.environment,
                to: &config
            )
            if !config.apiKey.isEmpty {
                try? container.openAICredentials.saveAPIKey(config.apiKey)
            }
            if let baseURL = OpenAIServiceConfiguration.normalizedBaseURL(config.baseURL) {
                container.settings.openAIBaseURL = baseURL
            }
            if let model = config.model, !model.isEmpty {
                container.settings.openAIModelID = model
            }
            // DEBUG convenience for simulator/device E2E: an embedded config with a model is a
            // complete online service, so arm it instead of leaving the toggle off and forcing every
            // test run through Settings. Production builds never contain this block.
            if !config.apiKey.isEmpty, let model = config.model, !model.isEmpty {
                container.settings.openAIOnlineEnabled = true
            }
        }
        #endif
        // Rehydrate every configuration identity a durable run can legitimately reference after a
        // relaunch. If the service was deleted or its endpoint changed, the old identity is absent and
        // recovery fails closed instead of redirecting data. Reasoning effort has three finite values.
        for service in container.settings.onlineServices where !container.settings.localOnly && container.settings.isCloudServiceApproved(service.id) {
            for effort in ReasoningEffort.allCases {
                onlineConfigBox.update(
                    serviceID: service.id,
                    baseURL: service.baseURL,
                    modelID: service.modelID,
                    reasoningEffort: effort,
                    maximumOutputTokens: service.maximumOutputTokens,
                    apiProtocol: service.apiProtocol ?? .automatic
                )
            }
        }
        // Attach the durable agent runtime (spec §6 / §20): SQLite journal, artifact store, local
        // model providers over the same routing engine, and the run store the UI projects. A failure
        // is visible and fail-closed; production never silently changes to the legacy tool loop.
        MainActor.assumeIsolated {
            container.runtimeBootstrap = { [weak container] in
            guard let container else { return }
            #if os(iOS)
            // Register the iOS 26 continued-processing launch handler (spec §19.2). The wildcard
            // identifier must match BGTaskSchedulerPermittedIdentifiers in Info.plist.
            if #available(iOS 26.0, *), container.continuedProcessing.scheduler == nil {
                let prefix = container.continuedProcessing.identifierPrefix
                let scheduler = BGContinuedProcessingSchedulerAdapter(identifierPrefix: prefix)
                container.continuedProcessing.scheduler = scheduler
                container.continuedProcessing.journal = { message in
                    AgentRuntimeAssembly.logger(message)
                }
                scheduler.register(identifier: "\(prefix).*") { [weak container] task in
                    guard let container else {
                        task.setTaskCompleted(success: false)
                        return
                    }
                    if let box = task as? BGContinuedProcessingTaskHandleBox {
                        box.onExpirationForwarded = { [weak container] in
                            container?.continuedProcessing.handleExpiration()
                        }
                    }
                    guard let conversationID = ContinuedProcessingCoordinator.conversationID(
                        fromIdentifier: task.identifier,
                        prefix: prefix
                    ) else {
                        task.setTaskCompleted(success: false)
                        return
                    }
                    container.continuedProcessing.handleTask(task, conversationID: conversationID)
                }
            }
            #endif
            let reportsRuntimeStartup = CommandLine.arguments.contains("--verify-agent-runtime")
            do {
                let assembly = try AgentRuntimeAssembly(
                    engine: engine,
                    downloadBase: base,
                    conversationDirectory: container.conversationStore.directory,
                    models: container.models.allModels,
                    snapshot: { [weak container] conversationID, userTurnID, text, imageRefs in
                        if let template = AppWorkflowSnapshotRegistry.shared.template(
                            conversationID: conversationID,
                            userTurnID: userTurnID
                        ) {
                            return template.withText(text)
                        }
                        guard let container else { return nil }
                        return makeAgentSnapshot(
                            container: container,
                            conversationID: conversationID,
                            userTurnID: userTurnID,
                            text: text,
                            imageRefs: imageRefs,
                            downloadBase: base,
                            onlineConfigBox: onlineConfigBox
                        )
                    },
                    memoryStore: container.chat.memoryBook?.store,
                    eventStore: container.toolEventStore,
                    locationProvider: container.toolLocationProvider,
                    mcpDiscovery: container.mcpDiscovery,
                    session: localOnly ? DAPAOfflineURLProtocol.session() : agentRuntimeURLSession(),
                    onlineSession: localOnly ? URLSession(configuration: .ephemeral) : nil,
                    onlineConfiguration: { onlineConfigBox.configuration(for: $0, explicitOnly: localOnly) },
                    deepSeekAPIKey: { [weak container] serviceID in
                        try await MainActor.run {
                            guard let container, !container.settings.localOnly,
                                  container.settings.onlineServices.contains(where: {
                                      $0.id == serviceID && $0.supportsDeepSeekWebAPI
                                  }) else { return nil }
                            return try container.openAICredentials.loadAPIKey(serviceID: serviceID)
                        }
                    },
                    sandboxCredentials: { localOnly ? nil : sandboxConfigBox.credentials(for: $0) },
                    operationAllowed: { @MainActor [weak container] request, tool, _ in
                        guard let container else { return false }
                        return AppDirectAccess.allows(request, tool: tool, container: container, models: onlineConfigBox)
                    }
                )
                container.attachAgentRuns(assembly.runStore)
                if reportsRuntimeStartup { print("[Agent startup] ready") }
                // Production outbox projector (spec §9.1/§33 gap 2): claims journal outbox rows and
                // applies them to the conversation JSON idempotently. Workflow root/child final
                // answers are owned by the workflow summary path and are acknowledged without
                // projecting raw JSON into the chat.
                let projector = ConversationOutboxProjector(
                    outbox: SQLiteOutboxProvider(repository: assembly.repository),
                    payloads: PayloadOutboxProvider(payloadStore: assembly.payloadStore),
                    store: container.conversationStore,
                    shouldProject: { item in
                        guard let runID = item.runID else { return true }
                        guard let facts = try? await assembly.repository.loadRunFacts(for: runID) else {
                            return true
                        }
                        let source = facts.submission?.request.payload.provenance.source
                        // Workflow roots and children project through their message-anchored summary;
                        // their synthetic user messages and raw answers never belong in chat.
                        return source != .workflow && source != .parentAgent
                    }
                )
                container.outboxProjector = projector
                // Bootstrap drain: project any rows committed by a previous run before a crash/quit.
                Task { await projector.drain() }
                container.chat.agentMCPToolLogicalIDs = { [weak container] in
                    guard let container else { return [] }
                    return container.mcpDiscovery
                        .descriptors(for: container.settings.effectiveMCPServers)
                        .map(\.id.logicalID)
                }
                container.agentDiagnosticSnapshot = { @MainActor in
                    await assembly.diagnosticLogger.snapshot()
                        .map { entry in
                            let fields = entry.metadata
                                .map { "\($0.key)=\($0.value)" }
                                .sorted()
                                .joined(separator: ",")
                            return "\(entry.code):\(fields)"
                        }
                        .joined(separator: "|")
                }
                AgentRuntimeAssembly.logger(
                    "Agent runtime attached (journal: \(assembly.repository.location.path))"
                )
                container.workflowStore.load()
                let launcher = WorkflowLauncher(
                    container: container,
                    assembly: assembly,
                    downloadBase: base,
                    onlineConfigBox: onlineConfigBox
                )
                container.prepareRuntimeDataErase = { try await launcher.suspendForDataErase() }
                container.eraseRuntimeData = { try await assembly.eraseAllRuntimeData() }
                container.finishRuntimeDataErase = {
                    await assembly.executor.controller.resumeAfterDataErase()
                    await assembly.dynamicWorkflows.resumeAfterDataErase()
                }
                container.quiesceWorkflows = { excluded in try await launcher.quiesceForBackground(excluding: excluded) }
                container.chat.workflowLaunch = { [launcher] goal, conversationID,
                    userMessageID, workflowID in
                    try await launcher.launch(
                        goal: goal,
                        conversationID: conversationID,
                        userMessageID: userMessageID,
                        workflowID: workflowID
                    )
                }
                // Neutral launch: interrupted workflows remain visible but never execute until the
                // user presses Resume. The handler reconstructs the journaled root and stable child
                // identities only after that explicit action.
                container.workflowStore.resumeHandler = { [launcher] workflowID in
                    try await launcher.resume(workflowID: workflowID)
                }
                container.workflowStore.dynamicRunHandler = { [launcher] workflowID in
                    try await launcher.runDynamic(workflowID: workflowID)
                }
                container.workflowStore.dynamicDenyHandler = { [launcher] workflowID in
                    try await launcher.denyDynamic(workflowID: workflowID)
                }
                container.workflowStore.dynamicStartHandler = { [launcher] workflowID in
                    try await launcher.startDynamic(workflowID: workflowID)
                }
                container.workflowStore.dynamicPauseHandler = { [launcher] workflowID in
                    try await launcher.pauseDynamic(workflowID: workflowID)
                }
                container.workflowStore.dynamicResumeHandler = { [launcher] workflowID in
                    try await launcher.resumeDynamic(workflowID: workflowID)
                }
                container.workflowStore.dynamicReconcileHandler = { [launcher] workflowID, decision in
                    try await launcher.reconcileDynamic(
                        workflowID: workflowID,
                        decision: decision
                    )
                }
                container.workflowStore.dynamicStopHandler = { [launcher] workflowID in
                    try await launcher.stopDynamic(workflowID: workflowID)
                }
                container.workflowStore.dynamicRestartHandler = { [launcher] workflowID, callID in
                    try await launcher.restartDynamicAgent(
                        workflowID: workflowID,
                        callID: callID
                    )
                }
                container.workflowStore.dynamicResultHandler = { [launcher] workflowID, callID in
                    try await launcher.result(workflowID: workflowID, callID: callID)
                }
                container.workflowStore.savedFilesHandler = { [launcher] workflowID, callID in
                    try await launcher.savedFiles(workflowID: workflowID, callID: callID)
                }
                container.workflowStore.dynamicObserverHandler = { [launcher] workflowID, callID in
                    try await launcher.observeTask(workflowID: workflowID, callID: callID)
                }
                container.workflowStore.taskSessionHandler = { [launcher] workflowID, callID in
                    try await launcher.taskSession(workflowID: workflowID, callID: callID)
                }
                container.workflowStore.taskMessageHandler = { [launcher] workflowID, callID, id, text in
                    try await launcher.sendTaskMessage(workflowID: workflowID, callID: callID, id: id, text: text)
                }
                container.workflowStore.taskSessionResumeHandler = { [launcher] workflowID, callID in
                    try await launcher.resumeTaskSession(workflowID: workflowID, callID: callID)
                }
                container.workflowStore.goalUpdateHandler = { [launcher] workflowID, id, text in
                    try await launcher.updateGoal(workflowID: workflowID, id: id, text: text)
                }
                container.workflowStore.planningObserverHandler = { [launcher] workflowID in
                    try await launcher.observePlanning(workflowID: workflowID)
                }
                // Journal reconciliation is projection-only. Opening the app never starts or
                // resumes a workflow and never loads a model.
                Task { await launcher.reconcileDynamicWorkflows() }
            } catch {
                if reportsRuntimeStartup {
                    print("[Agent startup] failed: \(String(describing: error))")
                }
                AgentRuntimeAssembly.logger(
                    "Agent runtime startup failed: \(String(describing: error))"
                )
                throw error
            }
        }
        }
    }

    @ViewBuilder private var launchView: some View {
        #if ESPA_PRIVACY_UI_TESTS
        if let mode = MacPrivacyFixture.mode {
            MacPrivacyFixture(container: container, mode: mode)
        }
        #elseif DEBUG && targetEnvironment(simulator)
        if let mode = NativeBotPanelFixture.Mode.requested,
           let storage = UITestStorageScope.current(relativeTo: URL.applicationSupportDirectory.appending(path: "ESPA2-Dev")) {
            NativeBotPanelFixture(container: container, storage: storage, mode: mode)
        } else {
            standardLaunchView
        }
        #else
        standardLaunchView
        #endif
    }

    @ViewBuilder private var standardLaunchView: some View {
        #if DEBUG
        if Self.usesNativeConversationFixture {
        #if DEBUG && os(macOS)
            RootView(container: container, initialSection: macScreenshotRequest?.section ?? .chat)
        #else
            RootView(container: container)
                .overlay(alignment: .topLeading) {
                    if deviceE2E != nil { DeviceE2EDiagnosticsOverlay(container: container) }
                }
        #endif
        } else {
            nativeChat
        }
        #else
        nativeChat
        #endif
    }

    private var nativeChat: some View {
        DAPARootView(container: container)
            .modifier(NativeHostConnection(container: container))
    }

    var body: some Scene {
        WindowGroup {
            launchView
                .defaultAppStorage(preferencesStorage)
                .environment(\.locale, InterfaceLocalization.shared.locale)
                #if os(macOS)
                .environment(\.macChatViews, MacChatViewProvider())
                #if !ESPA_PRIVACY_UI_TESTS
                .environment(\.macModelViews, MacModelViewProvider(container: container))
                #endif
                .environment(\.interfaceScale, CGFloat(container.settings.interfaceScale))
                .font(.system(size: max(8, (13 * CGFloat(container.settings.interfaceScale)).rounded())))
                .onAppear {
                    appDelegate.flushComposerDrafts = { [weak chat = container.chat] in
                        await chat?.flushForTermination()
                    }
                }
                #endif
                #if os(iOS)
                .task(id: scenePhase) {
                    if scenePhase == .active { await WeixinPhoneBridge.shared.pollWhileActive() }
                }
                #endif
                .onChange(of: scenePhase) { _, phase in
                    #if os(iOS)
                    // The scene monitor aggregates every connected scene (spec §19.1); scenePhase is
                    // only a launch-ordering safety net. The coordinator's enter guards make the
                    // double call harmless.
                    if phase == .background {
                        container.lifecycle.enterBackground()
                        Task { await container.chat.flushComposerDrafts() }
                    } else if phase == .active || phase == .inactive {
                        container.lifecycle.enterForeground()
                        if phase == .active { Task { await container.retryAgentRuntime() } }
                    }
                    #else
                    #if DEBUG
                    if phase == .background && Self.usesNativeConversationFixture {
                        container.suspendModel()
                        Task { await container.chat.agentRuns?.quiesceForBackground() }
                    }
                    #endif
                    #endif
                }
        }
        #if os(macOS)
        .defaultSize(width: 1100, height: 760)
        .commands {
            #if !ESPA_PRIVACY_UI_TESTS
            FrankaDrawingCommands()
            #endif
            CommandGroup(after: .toolbar) {
                Divider()
                Button(interfaceText("放大界面")) {
                    if container.settings.zoomIn() {
                        container.chat.showToast(Toast(interfaceText("界面缩放 \(container.settings.interfaceScalePercent)%"), autoDismiss: 1.5))
                    }
                }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(!container.settings.canZoomIn)

                Button(interfaceText("缩小界面")) {
                    if container.settings.zoomOut() {
                        container.chat.showToast(Toast(interfaceText("界面缩放 \(container.settings.interfaceScalePercent)%"), autoDismiss: 1.5))
                    }
                }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(!container.settings.canZoomOut)

                Button(interfaceText("实际大小")) {
                    if container.settings.resetZoom() {
                        container.chat.showToast(Toast(interfaceText("界面缩放 100%"), autoDismiss: 1.5))
                    }
                }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(container.settings.interfaceScale == AppSettings.defaultInterfaceScale)
            }
        }
        #endif
        #if os(macOS) && !ESPA_PRIVACY_UI_TESTS
        Window(interfaceText("机器人 API 连接"), id: RobotConnectionsView.windowID) {
            RobotConnectionsView(workspaceID: container.nativeWorkspace.workspaceID)
                .id(container.nativeWorkspace.workspaceID)
                .environment(\.locale, InterfaceLocalization.shared.locale)
        }
        .defaultSize(width: 660, height: 510)

        Window(interfaceText("Franka 机械臂绘图"), id: FrankaDrawingView.windowID) {
            FrankaDrawingView()
                .defaultAppStorage(preferencesStorage)
                .environment(\.locale, InterfaceLocalization.shared.locale)
        }
        .defaultSize(width: 620, height: 660)

        Settings {
            Form { MacEngineBudgetView() }
                .formStyle(.grouped)
                .frame(width: 460, height: 375)
                .defaultAppStorage(preferencesStorage)
                .environment(\.locale, InterfaceLocalization.shared.locale)
        }
        #endif
    }
}

@MainActor
func makeAgentSnapshot(
    container: AppContainer,
    conversationID: UUID,
    userTurnID: UUID,
    text: String,
    imageRefs: [ImageRef],
    downloadBase: URL,
    onlineConfigBox: OpenAIOnlineConfigurationBox
) -> AgentRunRequestSnapshot? {
    guard let conversation = container.chat.conversation(id: conversationID) else { return nil }

    // Derive every conversation-scoped field from the requested conversation, never `activeID` or
    // the currently visible model. Workflow/recovery callers may legitimately snapshot a background
    // conversation, and normal sends can suspend immediately after this boundary.
    let onlineParts = OnlineModelIdentity.serviceParts(fromConversationModelID: conversation.modelID)
    let explicitAPIService = onlineParts.flatMap { _ in
        container.chat.explicitlySelectedAPIService(for: conversationID)
    }
    let explicitAPIUse = explicitAPIService != nil
    let onlineService: OnlineService? = onlineParts.flatMap { parts in
        if let explicitAPIService { return explicitAPIService }
        guard !container.settings.localOnly else { return nil }
        return container.settings.onlineServices.first {
            $0.id == parts.serviceID && container.settings.isCloudServiceApproved($0.id)
        }
    }
    guard onlineParts == nil || onlineService != nil else { return nil }
    let onlineConfigurationID: String?
    if let onlineParts, let onlineService {
        let apiProtocol = onlineService.apiProtocol ?? .automatic
        let endpoint = try? APIModelEndpoint.resolve(onlineService.baseURL,
            apiProtocol: apiProtocol, preserveLegacyAutomatic: true)
        guard !explicitAPIUse || endpoint != nil else { return nil }
        onlineConfigurationID = onlineConfigBox.update(
            serviceID: onlineParts.serviceID,
            baseURL: endpoint?.baseURL ?? onlineService.baseURL,
            modelID: onlineParts.model,
            reasoningEffort: conversation.reasoningEffort ?? .medium,
            maximumOutputTokens: onlineService.maximumOutputTokens,
            apiProtocol: endpoint?.apiProtocol ?? apiProtocol,
            explicitUse: explicitAPIUse
        )
    } else {
        onlineConfigurationID = nil
    }

    let onlineModelID = onlineParts?.model
    // Online runs need no local weights, so a device with zero installed models can still send. The
    // fallback identity only feeds context-policy bookkeeping; the run selection is the online provider
    // and the runtime never touches its weights directory.
    let identity: (model: LLMModel, variant: LLMVariant, weightsDirectory: URL)
    if onlineParts == nil,
       let model = container.models.model(id: conversation.modelID),
       let variant = model.variants.first(where: { $0.id == conversation.variantID })
            ?? model.variants.sorted(by: { $0.id < $1.id }).first(where: {
                $0.matchesPersistedID(conversation.variantID)
            })
            ?? model.variants.sorted(by: { $0.id < $1.id }).first
    {
        identity = (
            model,
            variant,
            variant.source.localDirectory ?? ModelDownloader(downloadBase: downloadBase)
                .localURL(repoId: variant.source.huggingFaceRepo)
        )
    } else if onlineModelID != nil,
              let fallback = container.models.model(id: container.settings.defaultModelID)
                ?? LLMCatalog.all.first
    {
        let variant = fallback.defaultVariantValue
        identity = (
            fallback,
            variant,
            variant.source.localDirectory ?? ModelDownloader(downloadBase: downloadBase)
                .localURL(repoId: variant.source.huggingFaceRepo)
        )
    } else {
        return nil
    }
    let contextLength = conversation.contextLength
    let localContextLength = ContextPolicy.chatWindow(requested: contextLength ?? container.settings.contextLength,
        model: identity.model, variant: identity.variant)
    #if os(iOS)
    let requestedOnlineContext = contextLength ?? container.settings.onlineContextLength
    let onlineContextLength = requestedOnlineContext == 0 ? 0 : max(ContextPolicy.unifiedChatContext, requestedOnlineContext)
    #else
    let onlineContextLength = contextLength ?? container.settings.onlineContextLength
    #endif
    let sampling = conversation.sampling
    let onlineOutputBudgetAuto = onlineParts != nil
        && (sampling?.maxTokens.map { $0 == 0 } ?? (container.settings.onlineMaxTokens == 0))
    let maxTokens: Int
    if let override = sampling?.maxTokens {
        maxTokens = onlineParts != nil && override == 0 ? onlineContextLength : override
    } else if onlineParts != nil {
        maxTokens = container.settings.onlineMaxTokens == 0
            ? onlineContextLength
            : container.settings.onlineMaxTokens
    } else {
        maxTokens = container.settings.maxTokens
    }
    let toolsEnabled = !explicitAPIUse && (conversation.toolPolicy?.masterEnabled ?? container.settings.toolsEnabled)
    let configuredToolNames: [String]
    if let policy = conversation.toolPolicy {
        configuredToolNames = policy.allowedToolIDs
            .filter { $0.providerID == "builtin" }
            .map(\.name)
            .filter { !container.settings.localOnly || AppSettings.localToolIDs.map(\.rawValue).contains($0) }
            .sorted()
    } else {
        configuredToolNames = container.settings.builtInToolConfig.enabled.map(\.rawValue).sorted()
    }
    let webToolNames = Set(AppSettings.publicWebSearchToolIDs.map(\.rawValue))
    var localToolNames = container.settings.publicWebSearchEnabled
        ? configuredToolNames
        : configuredToolNames.filter { !webToolNames.contains($0) }
    let deepSeekWebServiceID = container.settings.deepSeekWebServiceID
    #if os(iOS)
    localToolNames = PhoneWebToolPolicy.selectingReader(in: localToolNames, usesDeepSeek: deepSeekWebServiceID != nil)
    #else
    localToolNames.removeAll { $0 == "web_fetch" }
    #endif
    let webSearchDestinations: [ExternalDestination]
    if !container.settings.publicWebSearchEnabled || !toolsEnabled || container.settings.localOnly {
        webSearchDestinations = []
    } else if deepSeekWebServiceID != nil {
        webSearchDestinations = (try? [AppDeepSeekWebToolAdapter.destination()]) ?? []
    } else {
        #if os(iOS)
        webSearchDestinations = AppESPAWebToolAdapter.searchDestinations()
        #else
        var destinations: [ExternalDestination] = []
        if let baidu = try? AppWebSearchToolAdapter.baiduDestination() {
            destinations.append(baidu)
        }
        if let bingCN = try? AppWebSearchToolAdapter.bingCNDestination() {
            destinations.append(bingCN)
        }
        let legacy = (try? container.settings.builtInToolConfig.searchEngines.map {
            try AppWebSearchToolAdapter.destination(engine: $0)
        }) ?? []
        for dest in legacy where !destinations.contains(dest) {
            destinations.append(dest)
        }
        webSearchDestinations = destinations
        #endif
    }
    let configuredPrompt = container.settings.systemPrompt
    let localDeepSeek = !explicitAPIUse && DeepSeek41Checkpoint.matches(identity.variant)
    var systemPrompt = if explicitAPIUse {
        "You are a helpful assistant. Answer in the user's language."
    } else if localDeepSeek && SystemPrompt.isStandard(configuredPrompt) {
        "You are ESPA. Answer directly in the user's language. Use Markdown and tables for comparisons. Use available tools for live or personal information and actions. Cite verified sources. Never invent results."
    } else {
        configuredPrompt
    }
    if !explicitAPIUse && toolsEnabled && !container.settings.localOnly && localToolNames.contains("web_search"),
       !localDeepSeek || AppFrozenInputBuilder.deepSeekNeedsWeb(text, history: conversation.messages, excluding: userTurnID) {
        let today = Date().formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        #if os(iOS)
        systemPrompt += "\n\nDate: \(today).\n" + ESPAWebTools.instructions
        #else
        systemPrompt += "\n\nDate: \(today). Search the web for current or uncertain facts. Cite the returned sources and open pages when more detail is needed."
        #endif
    }
    if container.nativeWorkspace.openCalendarDraft != nil, NativeCalendarProposal.isRelevant(to: conversation.messages) {
        systemPrompt += "\n\n" + NativeCalendarProposal.chatGuidance
    }
    #if os(iOS)
    let context = PhoneTurnContext(history: conversation.messages, compaction: conversation.compaction,
                                   userTurnID: userTurnID)
    let turnMessages = context.messages
    if let note = context.summaryNote { systemPrompt += "\n\n" + note }
    #else
    let turnMessages = conversation.messages
    #endif
    return AgentRunRequestSnapshot(
        conversationID: conversationID,
        userTurnID: userTurnID,
        text: text,
        imageRefs: imageRefs,
        messages: turnMessages,
        systemPrompt: systemPrompt,
        memoryFacts: !explicitAPIUse && container.settings.memoryEnabled
            ? ChatStore.selectedMemoryFacts(
                container.chat.memoryBook?.snapshotFacts ?? [],
                query: ChatStore.memoryQuery(draft: text, history: conversation.messages.filter { $0.id != userTurnID })
            ) : [],
        activeSkill: explicitAPIUse ? nil : conversation.skillID.flatMap { container.chat.skillStore?.skill(id: $0) },
        model: identity.model,
        variant: identity.variant,
        weightsDirectory: identity.weightsDirectory,
        thinkingEnabled: container.chat.thinkingEnabled,
        contextLength: localContextLength,
        maxTokens: maxTokens,
        temperature: sampling?.temperature ?? container.settings.temperature,
        topP: sampling?.topP ?? container.settings.topP,
        topK: container.settings.topK,
        repetitionPenalty: container.settings.repetitionPenalty,
        toolsEnabled: toolsEnabled,
        localToolNames: localToolNames,
        memorySeamAvailable: container.settings.memoryEnabled && container.chat.memoryBook != nil,
        eventSeamAvailable: container.toolEventStore != nil,
        locationSeamAvailable: container.toolLocationProvider != nil,
        mcpToolDescriptors: toolsEnabled
            ? container.mcpDiscovery.descriptors(for: container.settings.effectiveMCPServers)
            : [],
        webSearchDestinations: webSearchDestinations,
        toolPolicy: explicitAPIUse ? nil : conversation.toolPolicy,
        onlineModelEnabled: onlineParts != nil,
        onlineModelID: onlineModelID,
        onlineServiceID: onlineParts?.serviceID,
        onlineConfigurationID: onlineConfigurationID,
        onlineReasoningEnabled: conversation.onlineReasoningEnabled
            ?? container.settings.thinkingDefault,
        onlineContextLength: onlineContextLength,
        onlineOutputBudgetAuto: onlineOutputBudgetAuto,
        onlineMaximumOutputTokens: onlineService?.maximumOutputTokens,
        approvalMode: conversation.effectiveApprovalMode,
        accessRevisions: AppDirectAccess.revisions(settings: container.settings, conversation: conversation),
        onlineReasoningEffort: conversation.reasoningEffort ?? .medium,
        deepSeekWebServiceID: deepSeekWebServiceID,
        availableSkills: container.skills.skills.filter { $0.isBuiltIn || $0.id == conversation.skillID },
        executionEnvironment: container.settings.effectiveSandboxEnabled ? container.settings.sandboxConnection : nil
    )
}
