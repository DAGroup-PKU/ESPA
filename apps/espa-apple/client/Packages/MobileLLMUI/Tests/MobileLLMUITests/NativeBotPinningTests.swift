// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import XCTest
@testable import MobileLLMUI

@MainActor
final class NativeBotPinningTests: XCTestCase {
    func testPinningUsesCurrentProfileRevisionAndPreservesOtherBotSettings() async throws {
        let workspace = NativeChatWorkspace()
        let target = NativeBotProfileTarget(botID: "planner", workspaceID: "home", name: "Planner")
        let bot = NativeChatBot(id: target.botID, name: target.name)
        workspace.workspaceID = target.workspaceID
        workspace.bots = [bot]
        workspace.online = true
        let revision = String(repeating: "a", count: 64)
        var original = NativeBotProfile()
        original.name = bot.name
        original.description = "Original description"
        original.instructions = "Original instructions"
        original.defaultModelId = "model-2"
        var sent: [NativeBotProfileRequest] = []
        workspace.manageBot = { request in
            sent.append(request)
            if request.profile == nil {
                let reentrant = try await workspace.setBotPinned(false, target: target)
                XCTAssertFalse(reentrant)
                return .init(bot: bot, profile: original, revision: revision)
            }
            let profile = try XCTUnwrap(request.profile)
            return .init(bot: NativeChatBot(id: bot.id, name: bot.name, pinned: profile.pinned),
                         profile: profile, revision: revision)
        }

        let pinned = try await workspace.setBotPinned(true, target: target)
        XCTAssertTrue(pinned)
        XCTAssertEqual(sent.map(\.action.rawValue), ["read", "update"])
        XCTAssertEqual(sent.map(\.workspaceId), ["home", "home"])
        XCTAssertEqual(sent.map(\.botId), ["planner", "planner"])
        XCTAssertEqual(sent.last?.revision, revision)
        var expected = original
        expected.pinned = true
        XCTAssertEqual(sent.last?.profile, expected)
        XCTAssertFalse(workspace.isUpdatingPin(target))
    }

    func testPinningCancelsWhenTheSameBotIDAppearsInAnotherWorkspace() async throws {
        let workspace = NativeChatWorkspace()
        let target = NativeBotProfileTarget(botID: "planner", workspaceID: "home", name: "Planner")
        let bot = NativeChatBot(id: target.botID, name: target.name)
        workspace.workspaceID = target.workspaceID
        workspace.bots = [bot]
        workspace.online = true
        var actions: [String] = []
        workspace.manageBot = { request in
            actions.append(request.action.rawValue)
            workspace.workspaceID = "other"
            return .init(bot: bot, profile: .init(), revision: String(repeating: "a", count: 64))
        }

        let pinned = try await workspace.setBotPinned(true, target: target)
        XCTAssertFalse(pinned)
        XCTAssertEqual(actions, ["read"])
        XCTAssertFalse(workspace.isUpdatingPin(target))
    }
}
