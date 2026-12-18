// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation
import XCTest
@testable import DAPACore

final class WorkspaceNavigationPolicyTests: XCTestCase {
    private let endpoint = try! ServerEndpoint("https://pa.example.com")
    private func decide(_ value: String, target: WorkspaceNavigationPolicy.Target = .mainFrame,
                        activated: Bool = false, method: String = "GET") -> WorkspaceNavigationPolicy.Decision {
        WorkspaceNavigationPolicy.decide(URL(string: value)!, endpoint: endpoint,
                                         target: target, userActivated: activated, method: method)
    }

    func testWorkspaceOriginIncludesPortAndKeepsItsOwnRequests() {
        XCTAssertEqual(decide("https://pa.example.com/app/chat/1"), .allow)
        XCTAssertEqual(decide("https://pa.example.com:443/api/oauth/callback?code=fixture", method: "POST"), .allow)
        XCTAssertEqual(decide("https://pa.example.com:444/app"), .offerExternal(URL(string: "https://pa.example.com:444/app")!))
    }

    func testBotPanelRoutesStayOnTheChosenOriginWithOnlyRosterIdentifiers() throws {
        let paired = try ServerEndpoint("https://pa.example.com:8443")
        let url = try XCTUnwrap(WorkspaceBotPanel.routines.url(in: paired, workspaceID: "team-1", botID: "bot_2"))
        XCTAssertTrue(paired.contains(url))
        XCTAssertEqual(url.path, "/app/bot_2")
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems, [
            URLQueryItem(name: "dapaBotPanel", value: "routines"),
            URLQueryItem(name: "dapaBotSpace", value: "team-1"),
        ])
        for invalid in ["", "g", "x", "board", "artifacts", "../g", "%2F", "https://other.example/bot", "bot#message", "bot?x"] {
            XCTAssertNil(WorkspaceBotPanel.pages.url(in: paired, workspaceID: "team-1", botID: invalid), invalid)
        }
        XCTAssertNil(WorkspaceBotPanel.pages.url(in: paired, workspaceID: "another&team", botID: "bot_2"))
        for (panel, rawValue) in [(WorkspaceBotPanel.openWork, "open-work"), (.memory, "memory")] {
            let link = try XCTUnwrap(panel.url(in: paired, workspaceID: "team-1", botID: "bot_2"))
            XCTAssertTrue(paired.contains(link))
            XCTAssertEqual(link.path, "/app/bot_2")
            XCTAssertEqual(URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems, [
                URLQueryItem(name: "dapaBotPanel", value: rawValue),
                URLQueryItem(name: "dapaBotSpace", value: "team-1"),
            ])
        }
    }

    func testExternalHelpOnlyOpensAfterUserActionAndDoesNotBecomeAuthorization() {
        let url = URL(string: "https://help.example.com/guide")!
        XCTAssertEqual(decide(url.absoluteString, activated: true), .external(url, authorization: false))
        XCTAssertEqual(decide(url.absoluteString), .offerExternal(url))
        XCTAssertEqual(decide(url.absoluteString, target: .newWindow), .external(url, authorization: false))
    }

    func testOAuthPopupsUseBrowserWithoutForwardingPostBodies() {
        let url = URL(string: "https://accounts.example.com/oauth/authorize?client_id=fixture&state=fixture&redirect_uri=https%3A%2F%2Fpa.example.com%2Fcallback")!
        XCTAssertEqual(decide(url.absoluteString), .external(url, authorization: true))
        XCTAssertEqual(decide(url.absoluteString, method: "POST"), .block)
        XCTAssertEqual(decide(url.absoluteString, target: .newWindow, method: "POST"), .block)
    }

    func testBlocksCredentialURLsSchemesAndExternalCleartext() {
        for url in ["https://user:secret@help.example.com/", "https://user@pa.example.com/",
                    "http://help.example.com/", "file:///tmp/private", "javascript:alert(1)",
                    "data:text/html,private", "custom-app://send?body=private"] {
            XCTAssertEqual(decide(url, target: .newWindow, activated: true), .block, url)
        }
    }

    func testBlankPopupAndBlobRemainWithinBoundaries() {
        XCTAssertEqual(decide("about:blank", target: .newWindow), .allow)
        XCTAssertEqual(decide("about:blank"), .block)
        XCTAssertEqual(decide("about:config", target: .newWindow), .block)
        XCTAssertEqual(decide("blob:https://pa.example.com/fixture"), .allow)
        XCTAssertEqual(decide("blob:https://other.example.com/fixture"), .block)
        XCTAssertEqual(decide("https://frame.example.com/widget", target: .subframe), .allow)
        XCTAssertEqual(decide("http://frame.example.com/widget", target: .subframe), .block)
    }

    func testLoopbackWorkspaceCanStillConnectWithoutOpeningExternalHttp() throws {
        let local = try ServerEndpoint("http://127.0.0.1:5173")
        XCTAssertEqual(WorkspaceNavigationPolicy.decide(URL(string: "http://127.0.0.1:5173/app")!, endpoint: local,
                                                        target: .mainFrame), .allow)
        XCTAssertEqual(WorkspaceNavigationPolicy.decide(URL(string: "http://127.0.0.1:5174/app")!, endpoint: local,
                                                        target: .newWindow), .block)
    }
}
