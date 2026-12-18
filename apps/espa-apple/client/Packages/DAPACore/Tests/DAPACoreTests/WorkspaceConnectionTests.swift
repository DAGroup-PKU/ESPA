// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation
import XCTest
@testable import DAPACore

private final class WorkspaceIdentityProtocol: URLProtocol {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var contentType = "application/json"
    nonisolated(unsafe) static var payload = Data()
    nonisolated(unsafe) static var received: URLRequest?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.received = request
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: Self.status,
            httpVersion: nil, headerFields: ["Content-Type": Self.contentType])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.payload)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class WorkspaceConnectionTests: XCTestCase {
    func testInvitationContainsOnlyPublicOriginAndRoundTrips() throws {
        for value in ["https://pa.example.com", "http://100.64.0.42:5173", "http://mac.local:5173"] {
            let endpoint = try ServerEndpoint(value)
            let invitation = WorkspaceInvitation(endpoint: endpoint)
            XCTAssertEqual(try WorkspaceInvitation(url: invitation.url).endpoint, endpoint)
            XCTAssertEqual(URLComponents(url: invitation.url, resolvingAgainstBaseURL: false)?.queryItems?.count, 2)
        }
    }

    func testInvitationRejectsTokensCredentialOriginsDuplicateAndUnknownFields() {
        for value in ["dapa://connect?v=1&origin=https://user:secret@pa.example.com",
                      "dapa://connect?v=1&origin=https://pa.example.com?token=private",
                      "dapa://connect?v=1&origin=https://pa.example.com&token=private",
                      "dapa://connect?v=1&origin=https://pa.example.com&origin=https://other.example.com",
                      "dapa://connect?v=2&origin=https://pa.example.com",
                      "dapa://connect/hidden?v=1&origin=https://pa.example.com",
                      "dapa://connect?v=1&origin=http://public.example.com",
                      "https://connect?v=1&origin=https://pa.example.com"] {
            XCTAssertThrowsError(try WorkspaceInvitation(url: URL(string: value)!), value)
        }
    }

    func testProtectedInvitationRoundTripsOnlyWithExplicitPairingOnHTTPS() throws {
        let https = try ServerEndpoint("https://pa.example.com")
        let invitation = WorkspaceInvitation(endpoint: https, protectsPairing: true)
        XCTAssertTrue(invitation.protectsPairing)
        XCTAssertEqual(try WorkspaceInvitation(url: invitation.url), invitation)
        let legacy = WorkspaceInvitation(endpoint: https)
        XCTAssertFalse(try WorkspaceInvitation(url: legacy.url).protectsPairing)
        let http = try ServerEndpoint("http://mac.local:5173")
        XCTAssertFalse(WorkspaceInvitation(endpoint: http, protectsPairing: true).protectsPairing)
        XCTAssertThrowsError(try WorkspaceInvitation(
            url: XCTUnwrap(URL(string: "dapa://connect?v=2&origin=http://mac.local:5173&pair=1"))))
        XCTAssertThrowsError(try WorkspaceInvitation(
            url: XCTUnwrap(URL(string: "dapa://connect?v=2&origin=https://pa.example.com&pair=0"))))
    }

    func testFocusedIdentitySendsOnlyTheSelectedGatewaysCookies() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WorkspaceIdentityProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); WorkspaceIdentityProtocol.received = nil }
        let endpoint = try ServerEndpoint("https://pa.example.test:8443")
        func cookie(_ name: String, _ host: String = "pa.example.test", _ value: String = "fixture") throws -> HTTPCookie {
            try XCTUnwrap(HTTPCookie(properties: [
                .name: name, .value: value, .domain: host, .path: "/", .secure: "TRUE",
            ]))
        }
        let gateway = try cookie("CF_Authorization")
        let otherSite = try cookie("CF_Authorization", "other.example.test", "elsewhere")
        let device = try cookie("__Host-dapa_device")
        let appSession = try cookie("better-auth.session_token")
        WorkspaceIdentityProtocol.status = 200
        WorkspaceIdentityProtocol.contentType = "application/json"
        WorkspaceIdentityProtocol.payload = Data(#"{"product":"DAPA","schemaVersion":1,"capabilities":["workbench","focused-bot-workbench"],"version":"fixture"}"#.utf8)

        let found = try await WorkspaceDiscovery.identify(at: endpoint,
            gatewayCookies: [gateway, otherSite, device, appSession], session: session)
        XCTAssertEqual(found.endpoint, endpoint)
        XCTAssertTrue(found.supportsFocusedBotPanels)
        let sent = try XCTUnwrap(WorkspaceIdentityProtocol.received?.value(forHTTPHeaderField: "Cookie"))
        XCTAssertEqual(Set(sent.components(separatedBy: "; ")),
                       ["CF_Authorization=fixture", "__Host-dapa_device=fixture"])
        XCTAssertNil(WorkspaceIdentityProtocol.received?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(WorkspaceIdentityProtocol.received?.httpBody)

        let duplicate = try cookie("CF_Authorization", "pa.example.test", "duplicate")
        _ = try await WorkspaceDiscovery.identify(at: endpoint, gatewayCookies: [gateway, duplicate], session: session)
        XCTAssertNil(WorkspaceIdentityProtocol.received?.value(forHTTPHeaderField: "Cookie"))
    }

    func testDiscoveryRequiresIdentityAndNeverTrustsRemoteOrigin() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WorkspaceIdentityProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); WorkspaceIdentityProtocol.received = nil }
        WorkspaceIdentityProtocol.status = 200
        WorkspaceIdentityProtocol.contentType = "application/json"
        WorkspaceIdentityProtocol.payload = Data(#"{"product":"DAPA","schemaVersion":1,"capabilities":["workbench"],"version":"fixture","webOrigin":"https://untrusted.example.com"}"#.utf8)
        let found = try await WorkspaceDiscovery.findLocal(session: session)
        XCTAssertEqual(found.endpoint.displayName, "http://127.0.0.1:5173")
        XCTAssertFalse(found.supportsFocusedBotPanels)
        let request = try XCTUnwrap(WorkspaceIdentityProtocol.received)
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:5173/.well-known/dapa.json")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        for bad in ["<html>ESPA</html>", #"{"product":"Other","schemaVersion":1,"capabilities":["workbench"],"version":"1"}"#,
                    #"{"product":"DAPA","schemaVersion":2,"capabilities":["workbench"],"version":"1"}"#,
                    #"{"product":"DAPA","schemaVersion":1,"capabilities":[],"version":"1"}"#] {
            WorkspaceIdentityProtocol.payload = Data(bad.utf8)
            do { _ = try await WorkspaceDiscovery.findLocal(session: session); XCTFail("Invalid identity was accepted") }
            catch { XCTAssertTrue(error is WorkspaceConnectionError) }
        }
        WorkspaceIdentityProtocol.status = 302
        do { _ = try await WorkspaceDiscovery.findLocal(session: session); XCTFail("Redirect accepted") }
        catch { XCTAssertTrue(error is WorkspaceConnectionError) }
    }
}
