// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation
import XCTest
@testable import DAPACore

final class ServerEndpointTests: XCTestCase {
    func testAcceptsCloudAndExplicitLocalOrigins() throws {
        for input in ["https://pa.example.com", "http://127.0.0.1:5173",
                      "http://192.168.1.12:5173", "http://10.4.5.6:5173",
                      "http://172.16.0.1", "http://mac.local:5173", "http://[::1]:5173"] {
            XCTAssertNoThrow(try ServerEndpoint(input), input)
        }
        XCTAssertEqual(try ServerEndpoint(" HTTPS://PA.EXAMPLE.COM:443/ ").displayName,
                       "https://pa.example.com")
    }

    func testRejectsCredentialURLsAndUnexpectedSchemes() {
        for input in ["http://public.example.com", "https://user:secret@pa.example.com",
                      "https://pa.example.com/?token=secret", "https://pa.example.com/#secret",
                      "https://pa.example.com/app", "javascript:alert(1)", "file:///tmp/a",
                      "http://172.32.0.1", "http://169.254.169.254", "http://0177.0.0.1",
                      "http://127.0.0.999", "http://2130706433", "http://0.0.0.0",
                      "https://pa.example.com:0", "https://pa.example.com:65536",
                      "https://good.example\\@bad.example", "https://a.example\n.evil.test"] {
            XCTAssertThrowsError(try ServerEndpoint(input), input)
        }
    }

    func testTailscaleRangeAndSharingBoundaries() throws {
        for value in ["100.64.0.0", "100.64.0.42", "100.127.255.255"] {
            let endpoint = try ServerEndpoint("http://\(value):5173")
            XCTAssertFalse(endpoint.isLoopback)
        }
        for value in ["100.63.255.255", "100.128.0.0", "100.064.0.1"] {
            XCTAssertThrowsError(try ServerEndpoint("http://\(value):5173"))
        }
        for value in ["http://localhost:5173", "http://127.0.0.1:5173", "http://[::1]:5173"] {
            XCTAssertTrue(try ServerEndpoint(value).isLoopback)
        }
        XCTAssertFalse(try ServerEndpoint("https://pa.example.com").isLoopback)
    }

    func testNavigationRequiresExactOriginIncludingPort() throws {
        let endpoint = try ServerEndpoint("https://pa.example.com")
        for input in ["https://pa.example.com/app/chat/1", "https://pa.example.com:443/api/auth/sign-in"] {
            XCTAssertTrue(endpoint.contains(try XCTUnwrap(URL(string: input))))
        }
        for input in ["https://pa.example.com.evil.test", "http://pa.example.com",
                      "https://pa.example.com:444", "https://u:p@pa.example.com", "file:///tmp/a"] {
            XCTAssertFalse(endpoint.contains(try XCTUnwrap(URL(string: input))))
        }
    }
}
