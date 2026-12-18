// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import XCTest
import Foundation
import LLMCore
@testable import MobileLLMUI

@MainActor
final class DAPALocalProfileTests: XCTestCase {
    func testRestoredOnlineServiceCannotBecomeActive() {
        let suite = "DAPA-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let previous = AppSettings(defaults: defaults, keychain: nil, localOnly: false)
        previous.upsertOnlineService(OnlineService(id: "cloud", name: "Example",
            baseURL: "https://example.com/v1", modelID: "test", isEnabled: true))
        previous.disabledBuiltInTools = []
        previous.mcpServers = [MCPServer(name: "Previous remote tool", url: "https://example.com/mcp")]
        previous.sandboxEnabled = true

        let settings = AppSettings(defaults: defaults, keychain: nil, localOnly: true)
        XCTAssertNil(settings.onlineActiveService)
        XCTAssertFalse(settings.openAIOnlineEnabled)
        XCTAssertFalse(settings.effectiveSandboxEnabled)
        settings.setOnlineServiceEnabled(id: "cloud", enabled: true)
        settings.openAIOnlineEnabled = true
        XCTAssertNil(settings.onlineActiveService)
        XCTAssertEqual(settings.builtInToolConfig.enabled, AppSettings.localToolIDs)
        XCTAssertFalse(settings.mcpServers.isEmpty, "Stored metadata may remain, but must never become an executable server")
        XCTAssertTrue(settings.effectiveMCPServers.isEmpty)
    }

    func testLocalProfileHonorsToolDisableAndKeepsMemoryLocal() {
        let suite = "DAPA-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults, keychain: nil, localOnly: true)
        settings.disabledBuiltInTools = []
        settings.memoryEnabled = false
        XCTAssertFalse(settings.builtInToolConfig.enabled.contains(.remember))
        XCTAssertFalse(settings.builtInToolConfig.enabled.contains(.recall))
        XCTAssertFalse(settings.builtInToolConfig.enabled.contains(.webSearch))
        XCTAssertFalse(settings.builtInToolConfig.enabled.contains(.currentLocation))
        XCTAssertTrue(settings.builtInToolConfig.enabled.contains(.calculator))
    }
}
