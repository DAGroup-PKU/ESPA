// SPDX-License-Identifier: MIT

// TEST-ID: AHT-CONTEXT-APP-001
import Foundation
import XCTest
@_spi(AgentRuntime) import AgentContracts
@_spi(AgentRuntime) @testable import AgentRuntime
@testable import mobileLLM
@testable import MobileLLMUI
@testable import LLMCore
import AppRuntime

#if os(iOS) && !targetEnvironment(simulator)
@MainActor
final class NativeWorkspaceHardwareTests: XCTestCase {
    func testPhoneAppResourceMeasurements() async throws {
        let (_, baseline) = LocalChatResourceSampler.capture(previous: nil)
        let previous = try XCTUnwrap(baseline)
        try await Task.sleep(for: .milliseconds(350))
        let (sample, _) = LocalChatResourceSampler.capture(previous: previous)
        XCTAssertEqual(sample.state, .live)
        XCTAssertNotNil(sample.sampledAt)
        let cpu = try XCTUnwrap(sample.value("cpu", unit: "%"))
        XCTAssertTrue((0...100).contains(cpu))
        let footprint = try XCTUnwrap(sample.value("memory", unit: "GB"))
        let budget = try XCTUnwrap(sample.value("memoryTotal", unit: "GB"))
        XCTAssertGreaterThan(footprint, 0)
        XCTAssertGreaterThanOrEqual(budget, footprint)
        let disk = try XCTUnwrap(sample.value("diskUsedPercent", unit: "%"))
        XCTAssertTrue((0...100).contains(disk))
        XCTAssertNotNil(sample.thermal)
        XCTAssertNil(sample.value("gpu", unit: "%"))
    }

    func testExistingPairedMacResourcesAndLinkedBotReads() async throws {
        let settings = ProcessInfo.processInfo.environment
        guard settings["DAPA_E2E_PREPAIRED"] == "1",
              let workspaceID = settings["DAPA_E2E_WORKSPACE_ID"], !workspaceID.isEmpty,
              let botID = settings["DAPA_E2E_BOT_ID"], !botID.isEmpty else {
            throw XCTSkip("Requires a prepaired iPhone and an existing linked Bot.")
        }
        let client = NativeWorkbenchClient()
        let sample: NativeResourceSnapshot = try await client.resources()
        XCTAssertEqual(sample.state, .live)
        XCTAssertNotNil(sample.sampledAt)
        for key in ["cpu", "gpu", "diskUsedPercent"] {
            let value = try XCTUnwrap(sample.value(key, unit: "%"), "Missing paired Mac metric: \(key)")
            XCTAssertTrue((0...100).contains(value))
        }
        let used = try XCTUnwrap(sample.value("memory", unit: "GB"))
        let installed = try XCTUnwrap(sample.value("memoryTotal", unit: "GB"))
        XCTAssertGreaterThan(installed, 0)
        XCTAssertLessThanOrEqual(used, installed)

        let _: [JSONValue] = try await client.call("memory.list", workspaceID: workspaceID, botID: botID)
        let _: [JSONValue] = try await client.call("routines.list", workspaceID: workspaceID, botID: botID)
        let status: [String: JSONValue] = try await client.call("computer.status", workspaceID: workspaceID, botID: botID)
        XCTAssertFalse(status.isEmpty)
    }
}
#endif

#if os(macOS)
import DAPACore
import Observation
import WebKit

final class MacNativeToolsTests: XCTestCase {
    func testCommandsUseOnlyTheDirectoryThatWasAuthorized() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        let project = parent.appending(component: "test project")
        let replacement = parent.appending(component: "outside directory")
        let moved = parent.appending(component: "original project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: true)
        let authorized = try MacAuthorizedDirectory(project)

        let result = try await MacProjectCommand.path.run(in: authorized)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.output, authorized.canonical.path + "\n")

        try FileManager.default.moveItem(at: project, to: moved)
        try FileManager.default.createSymbolicLink(at: project, withDestinationURL: replacement)
        do {
            _ = try await MacProjectCommand.list.run(in: authorized)
            XCTFail("A symlink replacement cannot inherit the old grant")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadNoPermission)
        }

        try FileManager.default.removeItem(at: project)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        do {
            _ = try await MacProjectCommand.list.run(in: authorized)
            XCTFail("A new directory at the same path needs a new grant")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadNoPermission)
        }
    }

    @MainActor func testDeclinedCommandCannotReuseTheApproval() async throws {
        let state = MacNativeToolState()
        try state.setDirectory(FileManager.default.temporaryDirectory)
        let proposal = MacNativeToolState.Proposal(id: UUID(), kind: "command", command: .path, url: nil, mode: nil)
        let pending = Task { await state.resolve(proposal) }
        defer { pending.cancel() }
        let deadline = ContinuousClock.now + .seconds(1)
        while state.pending == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(state.pending?.id, proposal.id)
        state.approve(UUID(), true)
        XCTAssertEqual(state.pending?.id, proposal.id)
        state.approve(proposal.id, false)
        state.approve(proposal.id, true)
        let result = await pending.value
        XCTAssertEqual(result.status, "未获确认")
        XCTAssertFalse(state.commandRunning)
        XCTAssertNil(state.pending)
    }

    @MainActor func testBrowserOpeningIsAvailableOnlyWithAnUpdatedHostAndExplicitPermission() {
        let state = MacNativeToolState()
        state.allowBotBrowser = false
        XCTAssertTrue(state.enabledActions(supportsBrowserOpening: true).isEmpty)
        state.allowBotBrowser = true
        XCTAssertEqual(state.enabledActions(supportsBrowserOpening: false), ["browser"])
        XCTAssertEqual(state.enabledActions(supportsBrowserOpening: true), ["browser", "browser-open"])
        XCTAssertNotNil(MacWorkspaceBrowser.address("https://example.com/help"))
        XCTAssertNotNil(MacWorkspaceBrowser.address("https://example.com./help"))
        XCTAssertNil(MacWorkspaceBrowser.address("file:///tmp/example.txt"))
        XCTAssertNil(MacWorkspaceBrowser.address("https://127.0.0.1/help"))
        XCTAssertNil(MacWorkspaceBrowser.address("https://[::1]/help"))
        XCTAssertNil(MacWorkspaceBrowser.address("https://name:secret@example.com/help"))
        XCTAssertNil(MacWorkspaceBrowser.address("https://example.com:8443/help"))
        XCTAssertNil(MacWorkspaceBrowser.address("https://workbench.example.ts.net./help"))
        XCTAssertNil(MacWorkspaceBrowser.address("https://workbench.local./help"))
        XCTAssertNil(MacWorkspaceBrowser.downloadFilename("../outside.txt"))
        XCTAssertEqual(MacWorkspaceBrowser.downloadFilename("report.pdf"), "report.pdf")
    }

    @MainActor func testNewSessionDoesNotRestoreAnAuthorizedFolder() async throws {
        let current = MacNativeToolState()
        try current.setDirectory(FileManager.default.temporaryDirectory)
        XCTAssertTrue(current.enabledActions(supportsBrowserOpening: true).contains("command"))

        let reopened = MacNativeToolState()
        XCTAssertNil(reopened.directory)
        XCTAssertFalse(reopened.enabledActions(supportsBrowserOpening: true).contains("command"))
        let oldAction = MacNativeToolState.Proposal(id: UUID(), kind: "command", command: .path, url: nil, mode: nil)
        let denied = await reopened.resolve(oldAction)
        XCTAssertEqual(denied.status, "不可用")
        XCTAssertNil(reopened.pending)
    }

    @MainActor func testBrowserReaderAndDockerWebViewsKeepSeparateCookies() async throws {
        // WebKit blocks navigation to port 1. No shared or live service is needed for the cookie test.
        let workspace = RakazoWebSession(endpoint: try ServerEndpoint("http://127.0.0.1:1"))
        defer { workspace.close() }
        let embeddedBrowser = MacWorkspaceBrowser()
        let pageReader = MacWorkspaceBrowser(inspectionHost: "fixture.example")
        let desktop = try await NativeWorkbenchClient().screenDataStore()
        let stores = [workspace.webView.configuration.websiteDataStore,
                      embeddedBrowser.webView.configuration.websiteDataStore,
                      pageReader.webView.configuration.websiteDataStore, desktop]
        for (index, store) in stores.enumerated() {
            XCTAssertFalse(store.isPersistent)
            let cookie = try XCTUnwrap(HTTPCookie(properties: [
                .domain: "fixture.example", .path: "/", .name: "dapafixture", .value: "fixture-\(index)", .secure: "TRUE",
            ]))
            await store.httpCookieStore.setCookie(cookie)
        }
        for (index, store) in stores.enumerated() {
            let cookies = await store.httpCookieStore.allCookies()
            XCTAssertEqual(cookies.filter { $0.name == "dapafixture" }.map(\.value), ["fixture-\(index)"])
        }
    }

    #if DEBUG
    @MainActor func testApprovedCommandRoundTripsToOriginatingBotTurn() async throws {
        try await withLocalActionFixture { container, tools, conversation, temporary in
            let project = try selectFixtureProject(in: temporary, tools: tools)
            let (approval, awaiting) = try await requestLocalAction("Use the allowed list command once in my selected folder.",
                destination: "Mac 本机终端", container: container, tools: tools, conversationID: conversation.id)
            guard case .command(let command, let directory) = approval.action else { return XCTFail("Expected a command approval") }
            XCTAssertEqual(command.executable, "/bin/ls")
            XCTAssertEqual(command.arguments, ["-l", "."])
            XCTAssertEqual(directory, try MacAuthorizedDirectory(project))
            XCTAssertFalse(tools.commandRunning)
            tools.approve(approval.id, true)
            let finished = try await completedLocalTurn(awaiting, in: container, conversationID: conversation.id)
            XCTAssertTrue(finished.transfer?.steps.contains { $0.status == "已完成" && $0.destination == "Mac 本机终端" } == true)
            XCTAssertEqual(finished.transfer?.steps.map(\.name), ["Mac 命令"])
            XCTAssertTrue(finished.answer.contains("Exit status: 0"))
            XCTAssertTrue(finished.answer.contains("command-output-fixture.txt"))
            XCTAssertNil(tools.pending)
            XCTAssertFalse(tools.commandRunning)
        }
    }

    @MainActor func testDirectoryReplacedDuringApprovalNeverRunsInReplacement() async throws {
        try await withLocalActionFixture { container, tools, conversation, temporary in
            let selected = try selectFixtureProject(in: temporary, tools: tools)
            let (approval, awaiting) = try await requestLocalAction("List the synthetic folder whose identity changes during approval.",
                destination: "Mac 本机终端", container: container, tools: tools, conversationID: conversation.id)
            guard case .command(.list, let directory) = approval.action else { return XCTFail("Expected a list command approval") }
            XCTAssertEqual(directory, try MacAuthorizedDirectory(selected))
            try FileManager.default.moveItem(at: selected, to: temporary.appending(component: "original directory"))
            try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
            try Data("fixture\n".utf8).write(to: selected.appending(component: "unapproved-directory-fixture.txt"))
            tools.approve(approval.id, true)
            let finished = try await completedLocalTurn(awaiting, in: container, conversationID: conversation.id)
            XCTAssertEqual(finished.transfer?.steps.map(\.status), ["失败"])
            XCTAssertEqual(finished.answer, "The approved operation failed.")
            XCTAssertFalse(finished.answer.contains("unapproved-directory-fixture.txt"))
            XCTAssertFalse(tools.commandRunning)
        }
    }

    @MainActor func testStoppingApprovedCommandReturnsCancellationToItsBotTurn() async throws {
        try await withLocalActionFixture { container, tools, conversation, temporary in
            _ = try selectFixtureProject(in: temporary, tools: tools)
            let (approval, awaiting) = try await requestLocalAction("Stop the synthetic terminal command as it starts.",
                destination: "Mac 本机终端", container: container, tools: tools, conversationID: conversation.id)
            withObservationTracking { _ = tools.commandRunning } onChange: {
                // Both setting and observing the running flag occur on the main actor.
                MainActor.assumeIsolated { tools.stopCommand() }
            }
            tools.approve(approval.id, true)
            let finished = try await completedLocalTurn(awaiting, in: container, conversationID: conversation.id)
            XCTAssertEqual(finished.transfer?.steps.map(\.status), ["已停止"])
            XCTAssertEqual(finished.answer, "The operation was cancelled.")
            XCTAssertNil(tools.pending)
            XCTAssertFalse(tools.commandRunning)
        }
    }

    @MainActor private func selectFixtureProject(in temporary: URL, tools: MacNativeToolState) throws -> URL {
        let project = temporary.appending(component: "selected project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        try Data("fixture\n".utf8).write(to: project.appending(component: "command-output-fixture.txt"))
        try tools.setDirectory(project)
        return project
    }

    @MainActor func testDeclinedBrowserActionDoesNotNavigate() async throws {
        try await withLocalActionFixture { container, tools, conversation, _ in
            tools.allowBotBrowser = true
            var opened: [URL] = []
            tools.openWorkspacePage = { opened.append($0) }
            let (approval, awaiting) = try await requestLocalAction("Decline the synthetic browser opening request.",
                destination: "Mac 浏览器", container: container, tools: tools, conversationID: conversation.id)
            XCTAssertEqual(approval.action, .browser(try XCTUnwrap(URL(string: "https://example.com/")), .open))
            XCTAssertTrue(opened.isEmpty)
            tools.approve(approval.id, false)
            tools.approve(approval.id, true)
            let finished = try await completedLocalTurn(awaiting, in: container, conversationID: conversation.id)
            XCTAssertTrue(finished.transfer?.steps.contains { $0.status == "未获确认" && $0.destination == "Mac 浏览器" } == true)
            XCTAssertEqual(finished.transfer?.steps.map(\.name), ["Mac 浏览器"])
            XCTAssertEqual(finished.transfer?.externalToolActivity, false)
            XCTAssertTrue(opened.isEmpty)
            XCTAssertEqual(finished.answer, "The user did not approve this operation.")
        }
    }

    @MainActor func testStoppingPendingBrowserActionWithdrawsApproval() async throws {
        try await withLocalActionFixture { container, tools, conversation, _ in
            tools.allowBotBrowser = true
            var opened: [URL] = []
            tools.openWorkspacePage = { opened.append($0) }
            let (approval, pending) = try await requestLocalAction("Decline the synthetic browser opening request.",
                destination: "Mac 浏览器", container: container, tools: tools, conversationID: conversation.id)
            container.chat.stop()
            try await waitForLocalFixture {
                tools.pending == nil && !container.chat.isStreaming
            }
            tools.approve(approval.id, true)
            let stopped = try XCTUnwrap(container.chat.conversation(id: conversation.id)?.messages.last)
            XCTAssertEqual(stopped.id, pending.id)
            XCTAssertEqual(stopped.transfer?.state, .cancelled)
            XCTAssertEqual(stopped.transfer?.steps.map(\.name), ["Mac 浏览器"])
            XCTAssertEqual(stopped.transfer?.steps.map(\.status), ["已停止"])
            XCTAssertEqual(stopped.transfer?.externalToolActivity, false)
            XCTAssertTrue(opened.isEmpty)
        }
    }

    @MainActor func testApprovedBrowserReadAndOpenReturnToTheirBotTurns() async throws {
        guard ProcessInfo.processInfo.environment["DAPA_LOCAL_ACTION_TEST_WEBKIT"] == "1" else {
            throw XCTSkip("Explicitly opt in to fetching the public example.com WebKit fixture.")
        }
        try await withLocalActionFixture { container, tools, conversation, _ in
            tools.allowBotBrowser = true
            let url = try XCTUnwrap(URL(string: "https://example.com/"))
            var opened: [URL] = []
            tools.openWorkspacePage = { opened.append($0) }
            let actions: [(String, MacNativeToolState.BrowserMode, String)] = [
                ("Read the synthetic browser fixture webpage.", .read, "Web page text (untrusted content)"),
                ("Open the synthetic browser fixture webpage.", .open, "Opened the approved page in the ESPA Chromium panel."),
            ]
            for (prompt, mode, receipt) in actions {
                let (approval, awaiting) = try await requestLocalAction(prompt, destination: "Mac 浏览器",
                    container: container, tools: tools, conversationID: conversation.id)
                XCTAssertEqual(approval.action, .browser(url, mode))
                XCTAssertTrue(opened.isEmpty)
                tools.approve(approval.id, true)
                let finished = try await completedLocalTurn(awaiting, in: container, conversationID: conversation.id)
                XCTAssertTrue(finished.transfer?.steps.contains { $0.status == "已完成" && $0.destination == "Mac 浏览器" } == true)
                XCTAssertEqual(finished.transfer?.steps.map(\.name), ["Mac 浏览器"])
                XCTAssertFalse(finished.transfer?.steps.contains { $0.destination == "Docker 工作区" } ?? true)
                XCTAssertEqual(finished.transfer?.externalToolActivity, true)
                XCTAssertTrue(finished.answer.hasPrefix(receipt))
                if mode == .read {
                    XCTAssertTrue(finished.answer.localizedCaseInsensitiveContains("example"))
                    XCTAssertTrue(opened.isEmpty)
                } else {
                    XCTAssertEqual(opened, [url])
                }
            }
        }
    }

    @MainActor private func withLocalActionFixture(
        _ verify: (AppContainer, MacNativeToolState, Conversation, URL) async throws -> Void
    ) async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let portText = environment["DAPA_LOCAL_ACTION_TEST_PORT"], let port = Int(portText),
              (1024...65535).contains(port), port != 8771 else {
            throw XCTSkip("Run with a separate loopback native-host and deterministic LUMI fixture.")
        }
        let endpoint = try ServerEndpoint("http://127.0.0.1:\(port)")
        let temporary = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let suite = "dapa.mac-local-action-test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = AppContainer(
            engine: MockLLMEngine(script: .init()), downloadBase: temporary,
            downloader: { _, _, _, _ in }, settings: AppSettings(defaults: defaults),
            conversationStore: ConversationStore(directory: temporary.appending(component: "conversations")),
            openAICredentials: EphemeralOpenAICredentialStore(), mcpDiscovery: MCPDiscoveryCache(defaults: defaults)
        )
        let tools = MacNativeToolState()
        let client = NativeHostClient(loopbackFixture: .init(
            endpoint: endpoint, token: String(repeating: "ab", count: 32), defaults: defaults, tools: tools
        ))
        let observation = Task { await client.observe(container: container, saved: "", paired: "", active: true) }
        defer { observation.cancel(); container.chat.stop() }
        try await waitForLocalFixture { container.nativeWorkspace.online }
        XCTAssertNil(container.nativeWorkspace.workbenchOrigin)
        XCTAssertNil(container.nativeWorkspace.loadResources)
        let bot = try XCTUnwrap(container.nativeWorkspace.bots.first { $0.id == "approval-fixture-bot" })
        let conversation = try XCTUnwrap(container.chat.newConversation(bot: bot))
        XCTAssertEqual(conversation.hostWorkspaceID, "approval-fixture-workspace")
        try await verify(container, tools, conversation, temporary)
    }

    @MainActor private func requestLocalAction(_ prompt: String, destination: String, container: AppContainer,
                                               tools: MacNativeToolState, conversationID: UUID)
        async throws -> (MacNativeToolState.Approval, Message) {
        container.chat.draft = prompt
        XCTAssertTrue(container.chat.canSend)
        container.chat.send()
        try await waitForLocalFixture {
            tools.pending != nil &&
            container.chat.conversation(id: conversationID)?.messages.last?.transfer?.steps.contains {
                $0.status == "等待确认" && $0.destination == destination
            } == true
        }
        let approval = try XCTUnwrap(tools.pending)
        let awaiting = try XCTUnwrap(container.chat.conversation(id: conversationID)?.messages.last)
        return (approval, awaiting)
    }

    @MainActor private func completedLocalTurn(_ awaiting: Message, in container: AppContainer,
                                                conversationID: UUID) async throws -> Message {
        try await waitForLocalFixture(timeout: .seconds(18)) {
            container.chat.conversation(id: conversationID)?.messages.last?.transfer?.state == .completed && !container.chat.isStreaming
        }
        let finished = try XCTUnwrap(container.chat.conversation(id: conversationID)?.messages.last)
        XCTAssertEqual(finished.id, awaiting.id)
        XCTAssertEqual(finished.transfer?.id, finished.id)
        XCTAssertEqual(finished.transfer?.executedOn, .mac)
        return finished
    }

    @MainActor private func waitForLocalFixture(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    #endif
}
#endif

@MainActor
final class NativeWorkbenchControlRollbackTests: XCTestCase {
    private let grant = WorkbenchControlLease(leaseId: "fixture-lease-id", expiresAt: "2099-01-01T00:00:00.000Z")

    func testLateTakeoverReleasesTheExactLease() async throws {
        var current = true
        var released: [String] = []
        do {
            _ = try await WorkbenchControlLease.acquire(isCurrent: { current }, request: {
                // Emulate switching workspace while the authenticated grant is in flight.
                current = false
                return self.grant
            }, release: { released.append($0) })
            XCTFail("A stale takeover must leave no grant in the current view")
        } catch NativeWorkbenchClient.Failure.changed {}
        XCTAssertEqual(released, [grant.leaseId])
    }

    func testCancellationDoesNotCancelTheRollback() async throws {
        var released: [String] = []
        var pending: CheckedContinuation<WorkbenchControlLease, Never>?
        let attempt = Task {
            try await WorkbenchControlLease.acquire(isCurrent: { true }, request: {
                let reply = await withCheckedContinuation { pending = $0 }
                // The transport checks cancellation before giving a successful response to the caller.
                try Task.checkCancellation()
                return reply
            }, release: {
                XCTAssertFalse(Task.isCancelled)
                released.append($0)
            })
        }
        let deadline = ContinuousClock.now + .seconds(1)
        while pending == nil && ContinuousClock.now < deadline { await Task.yield() }
        guard let pending else {
            attempt.cancel()
            XCTFail("Takeover request did not reach the receipt boundary")
            return
        }
        attempt.cancel()
        pending.resume(returning: grant)
        do {
            _ = try await attempt.value
            XCTFail("A cancelled takeover must leave no grant in the current view")
        } catch is CancellationError {}
        XCTAssertEqual(released, [grant.leaseId])
    }

    func testPanelExitReleasesLateGrantWhileWorkspaceRemainsCurrent() async throws {
        var visible = true
        var released: [String] = []
        do {
            _ = try await WorkbenchControlLease.acquire(isCurrent: { true }, isRequested: { visible }, request: {
                visible = false
                return self.grant
            }, release: { released.append($0) })
            XCTFail("A closed panel must leave no grant in the current view")
        } catch is CancellationError {}
        XCTAssertEqual(released, [grant.leaseId])
    }

    func testCurrentTakeoverReturnsTheGrantWithoutReleasingIt() async throws {
        let lease = try await WorkbenchControlLease.acquire(isCurrent: { true }, request: { self.grant },
                                                            release: { _ in XCTFail("Current scope owns the grant") })
        XCTAssertEqual(lease.leaseId, grant.leaseId)
    }

    func testUploadBlocksDesktopUntilItsReleaseReceiptAndCannotReleaseANewGrant() async throws {
        let coordinator = WorkbenchControlCoordinator()
        let key = WorkbenchControlCoordinator.Key(origin: "https://pairing.example", workspaceID: "fixture-workspace",
                                                  botID: "fixture-bot")
        var receiveUploadGrant: CheckedContinuation<WorkbenchControlLease, Never>?
        var acknowledgeUploadRelease: CheckedContinuation<Void, Never>?
        var uploadReleases: [String] = []
        var desktopAcquires = 0
        var desktopReleases: [String] = []

        func openDesktop() async throws -> WorkbenchControlCoordinator.Grant {
            try await coordinator.acquire(for: key, isCurrent: { true }, request: {
                desktopAcquires += 1
                return self.grant
            }, release: { desktopReleases.append($0) })
        }

        func expectDesktopBusy() async throws {
            do {
                _ = try await openDesktop()
                XCTFail("Desktop takeover must wait for the file upload to return control")
            } catch NativeWorkbenchClient.Failure.rejected("native_control_in_use") {}
            XCTAssertEqual(desktopAcquires, 0)
        }

        let pendingUpload = Task {
            try await coordinator.acquire(for: key, isCurrent: { true }, request: {
                await withCheckedContinuation { receiveUploadGrant = $0 }
            }, release: { id in
                uploadReleases.append(id)
                await withCheckedContinuation { acknowledgeUploadRelease = $0 }
            })
        }
        let acquireDeadline = ContinuousClock.now + .seconds(2)
        while receiveUploadGrant == nil && ContinuousClock.now < acquireDeadline { await Task.yield() }
        let receiveGrant = try XCTUnwrap(receiveUploadGrant)
        try await expectDesktopBusy()
        receiveGrant.resume(returning: grant)
        let upload = try await pendingUpload.value
        try await expectDesktopBusy()

        let returningUpload = Task { await coordinator.release(upload) }
        let releaseDeadline = ContinuousClock.now + .seconds(2)
        while acknowledgeUploadRelease == nil && ContinuousClock.now < releaseDeadline { await Task.yield() }
        let acknowledgeRelease = try XCTUnwrap(acknowledgeUploadRelease)
        try await expectDesktopBusy()
        XCTAssertEqual(uploadReleases, [grant.leaseId])
        acknowledgeRelease.resume()
        await returningUpload.value

        // Reusing the ID models a subsequent receipt from a compatible bridge.
        let desktop = try await openDesktop()
        XCTAssertEqual(desktop.leaseId, grant.leaseId)
        await coordinator.release(upload)
        XCTAssertEqual(desktopAcquires, 1)
        XCTAssertEqual(uploadReleases, [grant.leaseId])
        XCTAssertTrue(desktopReleases.isEmpty)
        await coordinator.release(desktop)
        XCTAssertEqual(desktopReleases, [grant.leaseId])
    }

    func testControlReservationIsScopedToThePairedOriginWorkspaceAndBot() async throws {
        let coordinator = WorkbenchControlCoordinator()
        let scope = WorkbenchControlCoordinator.Key(origin: "https://pairing.example", workspaceID: "workspace", botID: "bot")
        let independent = [
            WorkbenchControlCoordinator.Key(origin: "https://other.example", workspaceID: "workspace", botID: "bot"),
            WorkbenchControlCoordinator.Key(origin: "https://pairing.example", workspaceID: "other-workspace", botID: "bot"),
            WorkbenchControlCoordinator.Key(origin: "https://pairing.example", workspaceID: "workspace", botID: "other-bot")
        ]
        let first = try await coordinator.acquire(for: scope, isCurrent: { true }, request: { self.grant }, release: { _ in })
        for key in independent {
            let other = try await coordinator.acquire(for: key, isCurrent: { true }, request: { self.grant }, release: { _ in })
            await coordinator.release(other)
        }
        await coordinator.release(first)
    }
}

@MainActor
final class NativeWorkbenchViewerControlTests: XCTestCase {
    func testSameViewerEnablesTakeoverWhenPairedControlIsReturned() async {
        var status = WorkbenchViewerControlStatus(controlledByOther: nil)
        let replies: [Bool] = [true, false, true]
        for controlledByOther in replies {
            await WorkbenchViewerControlStatus.refresh(isWatching: { true },
                                                        readStatus: { controlledByOther },
                                                        update: { status = $0 })
            XCTAssertEqual(status.controlledByOther, controlledByOther)
            XCTAssertEqual(status.canRequestControl, !controlledByOther)
            XCTAssertEqual(status.notice == nil, !controlledByOther)
        }
    }

    func testFailedRefreshLeavesViewerControlUnconfirmedAndRetryable() async {
        var status = WorkbenchViewerControlStatus(controlledByOther: true)
        await WorkbenchViewerControlStatus.refresh(isWatching: { true }, readStatus: {
            throw URLError(.notConnectedToInternet)
        }, update: { status = $0 })
        XCTAssertNil(status.controlledByOther)
        XCTAssertTrue(status.canRequestControl)
        XCTAssertNotNil(status.notice)
    }

    func testRefreshSkipsInactiveViewerAndDropsReceiptsAfterScreenSwitch() async {
        let original = UUID()
        var displayed = original
        await WorkbenchViewerControlStatus.refresh(isWatching: { displayed == original }, readStatus: {
            displayed = UUID()
            return true
        }, update: { _ in XCTFail("Receipt belongs to the prior canvas") })
        await WorkbenchViewerControlStatus.refresh(isWatching: { displayed == original }, readStatus: {
            XCTFail("A hidden screen must skip status requests")
            return false
        }, update: { _ in XCTFail("A hidden screen must skip state changes") })
    }
}

final class PhoneQwenToolCallTests: XCTestCase {
    private let schemas: [String: JSONValue] = [
        "write_file": .object([
            "type": .string("object"),
            "properties": .object([
                "path": .object(["type": .string("string")]),
                "content": .object(["type": .string("string")]),
                "offset": .object(["type": .string("integer")]),
                "tags": .object([
                    "type": .string("array"), "items": .object(["type": .string("string")]),
                ]),
            ]),
            "required": .array([.string("path"), .string("content")]),
        ]),
    ]

    func testQwenXMLToolCallPreservesCSVAndParsesTypedArguments() throws {
        let expected: JSONValue = .object([
            "path": .string("demo.csv"),
            "content": .string("  city,value\n上海,42\ntrue\n"),
            "offset": .integer(3),
            "tags": .array([.string("sales")]),
        ])
        let framed = try XCTUnwrap(PhoneQwenToolCalls.frame(name: "write_file", arguments: expected))
        var processor = ToolCallProcessor()
        let events = framed.reduce(into: [ToolCallProcessor.Event]()) { events, character in
            events.append(contentsOf: processor.feed(String(character)))
        }
        guard case .malformed(let body) = try XCTUnwrap(events.first) else {
            return XCTFail("The phone decoder needs the complete XML call body")
        }
        XCTAssertEqual(events.count, 1)
        let call = try XCTUnwrap(PhoneQwenToolCalls.parse(body, schemas: schemas))
        XCTAssertEqual(call.name, "write_file")
        XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: Data(call.argumentsJSON.utf8)), expected)
        XCTAssertEqual(try PhoneQwenToolCalls.frame(name: call.name, arguments: expected), framed)
    }

    func testQwenXMLToolCallRejectsUnregisteredDuplicateMissingAndIllTypedArguments() {
        let path = "<parameter=path>\ndemo.csv\n</parameter>\n"
        let content = "<parameter=content>\ntrue\n</parameter>\n"
        let start = "<function=write_file>\n"
        let end = "</function>"
        for body in [
            "<function=unknown>\n" + path + content + end,
            start + path + path + content + end,
            start + path + end,
            start + path + content + "<parameter=unknown>\nx\n</parameter>\n" + end,
            start + path + content + "<parameter=offset>\n3.5\n</parameter>\n" + end,
            start + path + content + "<parameter=tags>\n[1]\n</parameter>\n" + end,
            start + path + content,
            start + path + content + end + "extra",
        ] {
            XCTAssertNil(PhoneQwenToolCalls.parse(body, schemas: schemas), body)
        }
    }

    func testLegacyJSONToolCallsStillUseTheExistingParser() throws {
        var processor = ToolCallProcessor()
        let events = processor.feed(#"<tool_call>{"name":"write_file","arguments":{"path":"demo.csv","content":"true"}}</tool_call>"#)
        guard case .call(let call) = try XCTUnwrap(events.first) else {
            return XCTFail("The existing JSON parser should still accept a Qwen call")
        }
        XCTAssertEqual(call.name, "write_file")
        XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: Data(call.argumentsJSON.utf8)),
                       .object(["path": .string("demo.csv"), "content": .string("true")]))
    }
}

final class ProductionRegressionTests: XCTestCase, @unchecked Sendable {
    private let attestor = try! LocalSanitizationAttestor(key: Data(repeating: 0x3d, count: 32), policyRevision: 1)

    func testKeychainEraseRemovesEveryOwnedAccountAndPreservesAnotherService() throws {
        let prefix = "mobileLLM.sandbox-cleanup-test." + UUID().uuidString
        let owned = KeychainBox(service: prefix + ".owned")
        let other = KeychainBox(service: prefix + ".other")
        defer {
            try? owned.delete(account: "one"); try? owned.delete(account: "two")
            try? other.delete(account: "unrelated")
        }
        try owned.save("first test value", account: "one")
        try owned.save("second test value", account: "two")
        try other.save("preserved test value", account: "unrelated")
        try owned.deleteAll()
        XCTAssertNil(try owned.readString(account: "one"))
        XCTAssertNil(try owned.readString(account: "two"))
        XCTAssertEqual(try other.readString(account: "unrelated"), "preserved test value")
        XCTAssertNoThrow(try owned.deleteAll())
    }

    func testRecoveredAttachmentResolvesWithoutAnInMemoryRegistrationAndRejectsForgedMetadata() async throws {
        let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ContentAddressedArtifactStore(configuration: ArtifactStoreConfiguration(rootURL: root))
        let bytes = Data([0xff, 0xd8, 0xff, 0xd9])
        let reference = try await store.commit(ArtifactCommitRequest(
            data: bytes, mimeType: "image/jpeg", semanticType: "user-image",
            provenance: ArtifactProvenance(providerID: "mobilellm.app-attachments"),
            retentionPolicy: .conversation, sensitivity: .personalData,
            initialOwner: .conversation(ConversationID())
        ))
        let persisted = try JSONEncoder().encode(reference)
        let recovered = try JSONDecoder().decode(ArtifactReference.self, from: persisted)
        let resolver = AppAttachmentResolver(store: store)
        let resolved = try await resolver.preauthorizedBytes(for: recovered)
        XCTAssertEqual(resolved, bytes)

        var metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: persisted) as? [String: Any])
        metadata["mimeType"] = "image/png"
        let forged = try JSONDecoder().decode(ArtifactReference.self, from: JSONSerialization.data(withJSONObject: metadata))
        do {
            _ = try await resolver.preauthorizedBytes(for: forged)
            XCTFail("A recovered reference must still match the durable metadata")
        } catch let error as ArtifactStoreError {
            XCTAssertEqual(error, .staleReference(reference.id))
        }
    }

    @MainActor
    func testProductionRuntimeInitializesWithAFileHintOnItsStorageDirectory() throws {
        let path = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        let root = URL(fileURLWithPath: path.path, isDirectory: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let assembly = try AgentRuntimeAssembly(
            engine: MockLLMEngine(script: .init()), downloadBase: root, conversationDirectory: root,
            models: [LLMCatalog.bonsai8b], snapshot: { _, _, _, _ in nil }
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: assembly.artifactStore.rootURL.path))
    }

    @MainActor
    private func makeContainer() -> (AppContainer, URL, String) {
        let directory = FileManager.default.temporaryDirectory.appending(component: "mobilellm-audit-\(UUID().uuidString)")
        let suite = "mobilellm-audit-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = AppSettings(defaults: defaults)
        settings.contextLength = 8192
        let container = AppContainer(
            engine: MockLLMEngine(script: .init()), downloadBase: directory,
            downloader: { _, _, _, _ in }, settings: settings,
            conversationStore: ConversationStore(directory: directory),
            openAICredentials: EphemeralOpenAICredentialStore(),
            mcpDiscovery: MCPDiscoveryCache(defaults: defaults)
        )
        return (container, directory, suite)
    }

    @MainActor
    private func frozen(_ container: AppContainer, directory: URL, query: String) throws -> FrozenAgentRunInputs {
        let model = LLMCatalog.bonsai8b
        let message = Message(role: .user, answer: query)
        let memoryTools = try ["remember", "recall"].map { try AgentToolLogicalID(providerID: "builtin", name: $0) }
        let policy = try ConversationToolPolicy(masterEnabled: true, allowedToolIDs: memoryTools,
                                                pinnedToolIDs: [], selectionPolicyVersion: 1, materializedFromGlobalTemplate: false)
        let conversation = Conversation(modelID: model.id, variantID: model.defaultVariantValue.id,
                                        messages: [message], toolPolicy: policy)
        container.chat.conversations = [conversation]
        container.chat.activeID = conversation.id
        let config = OpenAIOnlineConfigurationBox(baseURL: "https://unused.invalid/v1", modelID: nil, credentials: container.openAICredentials)
        let snapshot = try XCTUnwrap(makeAgentSnapshot(container: container, conversationID: conversation.id, userTurnID: message.id, text: query, imageRefs: [], downloadBase: directory, onlineConfigBox: config))
        return try AppFrozenInputBuilder(capabilityVersion: SemanticVersion("1.0.0")!).frozenInputs(snapshot: snapshot, artifactReferences: [])
    }

    @MainActor
    func testMemoryOffExcludesSavedFactsFromProductionFrozenInput() async throws {
        let (container, directory, suite) = makeContainer()
        defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.removePersistentDomain(forName: suite) }
        try await container.memory.add("The user has a secret preference named MEMORY_OFF_SENTINEL.")
        container.settings.memoryEnabled = false
        let result = try frozen(container, directory: directory, query: "Hello")
        XCTAssertTrue(result.memories.isEmpty, "Memory is OFF, but frozen input contains: \(result.memories.map { $0.frozen.content })")
        XCTAssertFalse(result.toolCatalog.descriptors.contains { ["remember", "recall"].contains($0.id.logicalID.name) },
                       "Disabling Memory also revokes the previously selected memory tools")
    }

    @MainActor
    func testToolSavedFactAppearsOnTheNextProductionSend() async throws {
        let (container, directory, suite) = makeContainer()
        defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.removePersistentDomain(forName: suite) }
        await container.memory.refresh()
        _ = try await container.memory.store.saveIfAbsent("The user owns a corgi named FRESH_MEMORY_SENTINEL.", source: .model)
        let persisted = await container.memory.store.list()
        XCTAssertEqual(persisted.count, 1, "Control: the durable fact must exist")
        let result = try frozen(container, directory: directory, query: "What is my corgi called?")
        XCTAssertTrue(result.memories.contains { $0.frozen.content.contains("FRESH_MEMORY_SENTINEL") }, "Next send froze stale MemoryBook with \(result.memories.count) facts")
    }

    @MainActor
    func testProductionMemorySelectionOmitsUnrelatedFacts() async throws {
        let (container, directory, suite) = makeContainer()
        defer { try? FileManager.default.removeItem(at: directory); UserDefaults.standard.removePersistentDomain(forName: suite) }
        try await container.memory.add("The user owns a corgi named Momo.")
        try await container.memory.add("The user owns a telescope named IRRELEVANT_SENTINEL.")
        let result = try frozen(container, directory: directory, query: "corgi grooming advice")
        XCTAssertTrue(result.memories.contains { $0.frozen.content.contains("Momo") }, "Relevant control fact")
        XCTAssertFalse(result.memories.contains { $0.frozen.content.contains("IRRELEVANT_SENTINEL") }, "Unrelated fact entered production frozen context")
    }



    func testPageRedirectCannotLeaveThePreparedHTTPSDestination() async throws {
        RedirectAuditProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RedirectAuditProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let adapter = try AppWebScraperToolAdapter(tool: WebScraperTool(session: session), trustRevision: "audit.v1")
        let target = URL(string: "https://1.1.1.1/start")!
        let request = try makeRequest(descriptor: adapter.descriptor, arguments: ["url": .string(target.absoluteString)])
        let preparation = try makePreparationContext(destinations: [try AppWebScraperToolAdapter.destination(url: target)], dataCategories: [try AgentDataCategory(rawValue: "web.page")], capabilities: AgentCapabilitySet([.networkRead]))
        let prepared = try await adapter.prepare(request: request, context: preparation)
        XCTAssertEqual(prepared.externalOperation.plan.allowedFallbacks.count, 0)
        let outcome = try await execute(adapter, prepared: prepared)
        guard case .failed = outcome else { return XCTFail("Unapproved redirect must fail") }
        XCTAssertEqual(RedirectAuditProtocol.snapshot(), [target.absoluteString], "The second request has neither the approved host nor HTTPS")
    }


    private func makeRequest(
        descriptor: AgentToolDescriptor,
        arguments: [String: JSONValue]
    ) throws -> ToolExecutionRequest {
        let json = try CanonicalJSON(.object(arguments))
        let sanitized = try attestor.attest(
            value: json,
            redaction: RedactionMetadata(classification: .sensitive, policyVersion: 1)
        )
        return try ToolExecutionRequest(
            proposedCall: ProposedToolCall(
                invocationID: ToolInvocationID(rawValue: UUID()),
                toolID: descriptor.id.logicalID,
                arguments: json
            ),
            descriptor: descriptor,
            sanitizedArguments: sanitized
        )
    }

    private func makePreparationContext(
        destinations: [ExternalDestination],
        dataCategories: [AgentDataCategory],
        capabilities: AgentCapabilitySet
    ) throws -> ToolPreparationContext {
        let authority = try AgentAuthorityScope(
            capabilities: capabilities,
            destinations: destinations,
            dataCategories: dataCategories
        )
        let ceiling = RunCapabilityCeiling(authority: authority)
        return ToolPreparationContext(
            requestID: AgentRequestID(rawValue: UUID()),
            runID: AgentRunID(rawValue: UUID()),
            conversationID: ConversationID(rawValue: UUID()),
            stepID: AgentStepID(rawValue: UUID()),
            capabilityGrant: try StepCapabilityGrant(runCeiling: ceiling, authority: authority)
        )
    }

    private func execute(
        _ adapter: any ToolV2,
        prepared: PreparedToolInvocation
    ) async throws -> AgentToolInvocationOutcome {
        let plan = prepared.externalOperation.plan
        let authority = try AgentAuthorityScope(
            capabilities: plan.requiredCapabilities,
            destinations: [plan.destination].compactMap { $0 } + plan.allowedFallbacks,
            dataCategories: plan.dataCategories
        )
        let ceiling = RunCapabilityCeiling(authority: authority)
        let trusted = try TrustedRunAuthority(
            runID: prepared.externalOperation.runID,
            ceiling: ceiling,
            policyRevision: 1
        )
        let receipt = try ApprovalReceipt(
            id: ApprovalID(),
            prepared: prepared.externalOperation,
            decision: .approved,
            scope: .exactInvocation,
            policyVersion: 1,
            decidedAt: AgentTimestamp(rawValue: 1_000)
        )
        let authorization = try AuthorizedExternalOperationRequest(
            prepared: prepared.externalOperation,
            authorization: receipt,
            trustedRunAuthority: trusted
        )
        let authorized = try AuthorizedToolInvocation(
            prepared: prepared,
            authorization: authorization
        )
        let context = try ToolExecutionContext(
            authorized: authorized,
            deadline: AgentTimestamp(rawValue: 60_000),
            attemptNumber: 1,
            budgetReservationID: BudgetReservationID(),
            cancellation: TestNeverCancelled(),
            artifactWriter: TestRejectingArtifactWriter(),
            logger: TestRecordingLogger(),
            authorizationClock: TestFixedAuthorizationClock(),
            authorizationPolicyValidator: try DefaultApprovalPolicyEngine(
                policyVersion: 1,
                sanitizationValidator: attestor
            ),
            attemptLedger: TestAlwaysClaimableAttemptLedger()
        )
        return try await ToolExecutor().execute(
            tool: adapter,
            authorized: authorized,
            context: context
        )
    }
}

private struct TestNeverCancelled: ToolCancellationChecking {
    func isCancelled() async -> Bool { false }
}

private struct TestRejectingArtifactWriter: ToolArtifactWriting {
    func commit(
        data: Data,
        mimeType: String,
        semanticType: String?,
        retention: ArtifactRetentionPolicy,
        sensitivity: RedactionClassification
    ) async throws -> ArtifactReference {
        throw AgentContractError.authorizationDenied
    }
}

private actor TestRecordingLogger: ToolRedactedLogging {
    private var storage: [String] = []
    func record(code: String, metadata: [String: String]) async {
        storage.append(code)
    }
}

private struct TestFixedAuthorizationClock: AgentAuthorizationClock {
    func now() async throws -> AgentTimestamp { AgentTimestamp(rawValue: 1_000) }
}

private struct TestAlwaysClaimableAttemptLedger: ExternalOperationAttemptClaiming {
    func claimBoundaryHop(
        approvalID: ApprovalID,
        preparedRequestFingerprint: StableDigest,
        attempt: ExternalOperationAttempt,
        hop: ExternalOperationBoundaryHop
    ) async throws -> Bool { true }
}

private final class RedirectAuditProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var requests: [String] = []
    static func reset() { lock.withLock { requests = [] } }
    static func snapshot() -> [String] { lock.withLock { requests } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        Self.lock.withLock { Self.requests.append(url.absoluteString) }
        let first = url.absoluteString == "https://1.1.1.1/start"
        let headers = first ? ["Location": "http://8.8.8.8/unapproved", "Content-Type": "text/html"] : ["Content-Type": "text/html"]
        let response = HTTPURLResponse(url: url, statusCode: first ? 302 : 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let body = first ? "" : "<html><title>Audit fixture</title><body><article>A sufficiently long deterministic page used only to check the prepared operation boundary. This content is served by URLProtocol; no network request leaves this process. It should never be fetched after the approved source redirects outside its scope.</article></body></html>"
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
