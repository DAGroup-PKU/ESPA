// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import DAPACore
import Foundation
import XCTest

final class NearbyInvitationTests: XCTestCase {
    private let fingerprint = String(repeating: "ab", count: 32)

    func testAddressesShareStableWorkSpaceWithoutAStoredWebCredential() throws {
        let invite = try NearbyInvitation(fingerprint: fingerprint, hosts: [
            "ESPA-Mac.local", "192.168.1.8", "fd12:3456::202", "100.101.102.103", "espa-mac.local"
        ])
        XCTAssertEqual(invite.hosts, ["espa-mac.local", "192.168.1.8", "fd12:3456::202", "100.101.102.103"])
        XCTAssertEqual(try NearbyInvitation(url: invite.url), invite)
        XCTAssertEqual(invite.transportURL(for: "fd12:3456::202")?.absoluteString, "https://[fd12:3456::202]:8772")
        XCTAssertEqual(invite.transportURL(for: "fe80::202%en0")?.absoluteString, "https://[fe80::202%25en0]:8772")
        XCTAssertEqual(try NearbyInvitation(fingerprint: fingerprint, hosts: []).workspaceOrigin, invite.workspaceOrigin)
        XCTAssertFalse(invite.url.query?.contains("code=") ?? true)
    }

    func testInviteRejectsUserInfoUnroutedHostsAndAmbiguousKeys() throws {
        let invalidHosts = ["localhost", "127.0.0.1", "::1", "::ffff:127.0.0.1", "fd12::3%en0", "fe80::1%en0/path",
                            "https://espa.local", "espa.local/path", "espa.local:8772",
                            "example.com", "espa@other.local", "espa.local."]
        for host in invalidHosts {
            XCTAssertThrowsError(try NearbyInvitation(fingerprint: fingerprint, hosts: [host]), host)
        }
        let invalidURLs = [
            "dapa://nearby?pin=\(fingerprint)&pin=\(fingerprint)",
            "dapa://nearby?pin=\(fingerprint)&host=espa.local&code=123456",
            "dapa://someone@nearby?pin=\(fingerprint)",
            "dapa://nearby/?pin=\(fingerprint)",
            "dapa://nearby?pin=\(fingerprint)#code",
        ]
        for value in invalidURLs {
            XCTAssertThrowsError(try NearbyInvitation(url: XCTUnwrap(URL(string: value))), value)
        }
    }

    func testDiscoveryKeepsBothTailnetAddressesOnAMacWithManyLANAddresses() throws {
        let lan = (1...20).map { "192.168.1.\($0)" }
        let tailnet = ["100.64.0.1", "fd7a:115c:a1e0::8"]
        let addresses = ["ESPA-Mac.local", "espa-mac.local", "::1"] + lan + tailnet
        let hosts = NearbyInvitation.discoveredHosts(addresses)
        XCTAssertEqual(hosts, tailnet + ["espa-mac.local"] + Array(lan.prefix(9)))
        let invitation = try NearbyInvitation(fingerprint: fingerprint, hosts: hosts)
        XCTAssertEqual(invitation.tailnetHosts, tailnet)
        XCTAssertEqual(invitation.transportURL(for: tailnet[1])?.absoluteString, "https://[fd7a:115c:a1e0::8]:8772")
    }

    func testDiscoveryReservesAllRouteTypesWhenAddressListOverflows() throws {
        let repeatedFamily = (1...20).map { "100.64.0.\($0)" }
        let otherRoutes = ["fd7a:115c:a1e0::8", "espa-mac.local", "192.168.1.8", "fd00::8", "fe80::8"]
        let hosts = NearbyInvitation.discoveredHosts(repeatedFamily + otherRoutes)
        XCTAssertEqual(hosts, [repeatedFamily[0]] + otherRoutes + Array(repeatedFamily.dropFirst().prefix(6)))
        let invite = try NearbyInvitation(fingerprint: fingerprint, hosts: hosts)
        XCTAssertEqual(try NearbyInvitation(url: invite.url), invite)
    }

    func testTailnetSelectionAcceptsBothFamiliesAndRejectsOtherHosts() {
        for host in ["100.64.0.0", "100.127.255.255", "[FD7A:115C:A1E0:0000:0:0:0:8]"] {
            XCTAssertTrue(NearbyInvitation.isTailnetAddress(host), host)
        }
        for host in ["espa.local", "100.63.255.255", "100.128.0.0", "192.168.1.50", "fd7a:115c:a1e1::8", "fe80::8%en0"] {
            XCTAssertFalse(NearbyInvitation.isTailnetAddress(host), host)
        }
    }

    func testIPv6LinkLocalUsesBoundedClientScopesAndRetainsAnExplicitScope() throws {
        let invite = try NearbyInvitation(fingerprint: fingerprint, hosts: [
            "mac.local", "fe80::24", "fe80::24%en0", "fe80::25%en7", "fd00::25", "fd7a:115c:a1e0::8"
        ])
        let addresses = invite.transportURLs(linkLocalInterfaces: [
            "bridge0", "bridge1", "en2", "en1", "en0", "en0", "en0/other"
        ])
        XCTAssertEqual(addresses.map(\.absoluteString), [
            "https://mac.local:8772", "https://[fe80::24%25en0]:8772", "https://[fe80::24%25en1]:8772",
            "https://[fe80::25%25en7]:8772", "https://[fd00::25]:8772", "https://[fd7a:115c:a1e0::8]:8772"
        ])
        XCTAssertEqual(invite.transportURLs(linkLocalInterfaces: ["en0"], tailnetOnly: true).map(\.absoluteString),
                       ["https://[fd7a:115c:a1e0::8]:8772"])
        XCTAssertTrue(invite.transportURLs(linkLocalInterfaces: ["bridge0", "en0"]).contains {
            $0.absoluteString == "https://[fe80::24%25bridge0]:8772"
        })
        XCTAssertFalse(invite.transportURLs(linkLocalInterfaces: []).contains {
            $0.absoluteString == "https://[fe80::24]:8772"
        })
    }
}
