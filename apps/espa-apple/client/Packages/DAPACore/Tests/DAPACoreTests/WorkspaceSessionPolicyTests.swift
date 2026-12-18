// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import XCTest
@testable import DAPACore

final class WorkspaceSessionPolicyTests: XCTestCase {
    func testOnlyPairedGatewayUsesPersistentWebsiteStorage() throws {
        let gateway = try ServerEndpoint("https://fixture.example.ts.net:8443")
        let identity = try XCTUnwrap(WorkspaceSessionPolicy.persistentStoreID(for: gateway))
        XCTAssertEqual(identity, WorkspaceSessionPolicy.persistentStoreID(for: try ServerEndpoint(gateway.displayName)))
        XCTAssertNotEqual(identity, WorkspaceSessionPolicy.persistentStoreID(for: try ServerEndpoint("https://other.example.ts.net:8443")))
        for value in ["http://127.0.0.1:5173", "http://100.100.100.100:5173", "https://pa.example.com", "https://fixture.example.ts.net", "https://fixture.example.ts.net.evil:8443"] {
            XCTAssertNil(WorkspaceSessionPolicy.persistentStoreID(for: try ServerEndpoint(value)))
        }
    }

    func testNamedGatewayRequiresOptInForDeviceChatActions() throws {
        let gateway = try ServerEndpoint("https://pa.example.com")
        XCTAssertNil(WorkspaceSessionPolicy.persistentStoreID(for: gateway))
        XCTAssertNotNil(WorkspaceSessionPolicy.persistentStoreID(for: gateway, explicitlyPaired: true))
        XCTAssertNil(WorkspaceSessionPolicy.persistentStoreID(
            for: try ServerEndpoint("http://mac.local:5173"), explicitlyPaired: true))
        let chat = gateway.url.appending(path: "app").appending(path: "bot-id")
        XCTAssertFalse(WorkspaceSessionPolicy.permitsDeviceChatAction(on: chat, from: chat, endpoint: gateway))
        XCTAssertTrue(WorkspaceSessionPolicy.permitsDeviceChatAction(
            on: chat, from: chat, endpoint: gateway, explicitlyPaired: true))
        XCTAssertFalse(WorkspaceSessionPolicy.permitsDeviceChatAction(
            on: gateway.url, from: chat, endpoint: gateway, explicitlyPaired: true))
        let differentPort = try XCTUnwrap(URL(string: "https://pa.example.com:444/app"))
        XCTAssertFalse(WorkspaceSessionPolicy.permitsDeviceChatAction(
            on: chat, from: differentPort, endpoint: gateway, explicitlyPaired: true))
    }

    func testOnlyExactCloudflareTeamHTTPSWithAccessPathIsRecognized() throws {
        let official = try XCTUnwrap(URL(string: "https://team.cloudflareaccess.com/cdn-cgi/access/login/pa.example.com"))
        XCTAssertEqual(WorkspaceSessionPolicy.cloudflareAccessTeam(for: official), "team.cloudflareaccess.com")
        for invalid in ["http://team.cloudflareaccess.com/cdn-cgi/access/login/a",
                        "https://team.cloudflareaccess.com.evil.test/cdn-cgi/access/login/a",
                        "https://team.cloudflareaccess.com:9000/cdn-cgi/access/login/a",
                        "https://team.cloudflareaccess.com/other",
                        "https://creds@team.cloudflareaccess.com/cdn-cgi/access/login/a"] {
            XCTAssertNil(WorkspaceSessionPolicy.cloudflareAccessTeam(for: try XCTUnwrap(URL(string: invalid))))
        }
    }

    func testDeviceChatActionsRequireDirectChatAtTheSelectedGateway() throws {
        let endpoint = try ServerEndpoint("https://fixture.example.ts.net:8443")
        let source = endpoint.url.appendingPathComponent("app")
        func allows(_ document: String, from frame: String? = nil) throws -> Bool {
            try WorkspaceSessionPolicy.permitsDeviceChatAction(on: XCTUnwrap(URL(string: document)),
                from: frame.map { try XCTUnwrap(URL(string: $0)) } ?? source, endpoint: endpoint)
        }

        XCTAssertTrue(try allows(endpoint.displayName + "/app/bot-id"))
        XCTAssertFalse(try allows(endpoint.displayName + "/app/g/group-id"))
        XCTAssertFalse(try allows(endpoint.displayName + "/"))
        XCTAssertFalse(try allows("https://another.example.ts.net:8443/app"))
        XCTAssertFalse(try allows(endpoint.displayName + "/app", from: "https://fixture.example.ts.net/app"))
        XCTAssertFalse(try allows(endpoint.displayName + "/app", from: "http://fixture.example.ts.net:8443/app"))
    }

    func testPhoneProcessMetricsRequireThePairedGatewayMonitor() throws {
        let endpoint = try ServerEndpoint("https://pa.example.com")
        let monitor = endpoint.url.appending(path: "app/g/team").appending(queryItems: [
            URLQueryItem(name: "view", value: "monitor"),
        ])
        func allows(_ document: URL, from source: URL? = nil, paired: Bool = true) -> Bool {
            WorkspaceSessionPolicy.permitsPhoneProcessMetrics(on: document, from: source ?? endpoint.url,
                endpoint: endpoint, explicitlyPaired: paired)
        }

        XCTAssertTrue(allows(monitor))
        XCTAssertFalse(allows(monitor, paired: false))
        XCTAssertFalse(allows(monitor, from: try XCTUnwrap(URL(string: "https://pa.example.com:444/app"))))
        XCTAssertFalse(allows(monitor, from: try XCTUnwrap(URL(string: "https://elsewhere.example.com/app"))))
        XCTAssertFalse(allows(endpoint.url.appending(path: "app")))
        XCTAssertFalse(allows(endpoint.url.appending(path: "sign-in").appending(queryItems: [
            URLQueryItem(name: "view", value: "monitor"),
        ])))
    }
}
