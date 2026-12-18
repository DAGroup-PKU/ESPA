// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import DAPACore
import Foundation
import XCTest

final class NearbyRouteCacheTests: XCTestCase {
    private enum Preference { case automatic, tailscale }
    private let first = URL(string: "https://192.168.1.8:8772")!
    private let second = URL(string: "https://[fd00::25]:8772")!

    @MainActor
    func testFailedWriteIsNotReplayedAndNextRequestCanUseAnotherRoute() async throws {
        let invite = try invitation()
        var cache = NearbyRouteCache<Preference>()
        cache.remember(first, invitation: invite, preference: .automatic)
        let initial = cache
        var attempts: [URL] = []
        let write = request(to: first)
        do {
            let _: Data = try await initial.perform(write, using: { request in
                XCTAssertEqual(request.httpMethod, "POST")
                attempts.append(try XCTUnwrap(request.url))
                throw URLError(.networkConnectionLost)
            }, onFailure: { error, id in
                cache.recordTransportFailure(error, routeID: id)
            })
            XCTFail("A dropped write must report its original error")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
        }
        XCTAssertEqual(attempts, [write.url!])
        XCTAssertNil(cache.reusableURL(for: invite, preference: .automatic))

        cache.remember(second, invitation: invite, preference: .automatic)
        let next = request(to: try XCTUnwrap(cache.reusableURL(for: invite, preference: .automatic)))
        let _: Data = await cache.perform(next, using: { request in
            if let url = request.url { attempts.append(url) }
            return Data()
        }, onFailure: { _, _ in XCTFail("Healthy route should not be invalidated") })
        XCTAssertEqual(attempts, [write.url!, next.url!])
    }

    func testLateErrorsCannotDiscardARevalidatedRouteAndCancellationKeepsIt() throws {
        let invite = try invitation()
        var cache = NearbyRouteCache<Preference>()
        let now = Date()
        cache.remember(first, invitation: invite, preference: .automatic, now: now)
        let request = request(to: first)
        let staleID = try XCTUnwrap(cache.routeID(for: request))
        cache.remember(first, invitation: invite, preference: .automatic, now: now)
        let currentID = try XCTUnwrap(cache.routeID(for: request))
        cache.recordTransportFailure(URLError(.cannotConnectToHost), routeID: staleID)
        cache.recordTransportFailure(URLError(.cancelled), routeID: currentID)
        XCTAssertEqual(cache.reusableURL(for: invite, preference: .automatic, now: now), first)
        XCTAssertNil(cache.reusableURL(for: invite, preference: .tailscale, now: now))
        XCTAssertNil(cache.reusableURL(for: invite, preference: .automatic, now: now.addingTimeInterval(15)))
        cache.recordTransportFailure(URLError(.cannotConnectToHost), routeID: currentID)
        XCTAssertNil(cache.current)
    }

    private func invitation() throws -> NearbyInvitation {
        try NearbyInvitation(fingerprint: String(repeating: "ab", count: 32), hosts: ["192.168.1.8", "fd00::25"])
    }

    private func request(to baseURL: URL) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent("__dapa/native/v1/workbench"))
        request.setValue(NearbyInvitation.origin, forHTTPHeaderField: "Origin")
        request.httpMethod = "POST"
        return request
    }
}
