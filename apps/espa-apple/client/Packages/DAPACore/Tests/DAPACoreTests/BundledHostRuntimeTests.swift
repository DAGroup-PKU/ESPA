// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation
import XCTest
@testable import DAPACore

#if os(macOS)
final class BundledHostRuntimeTests: XCTestCase {
    private func run(_ source: String, command: BundledHostRuntime.Command = .start, deviceID: String? = nil, permissionApp: HostAppPermission.App? = nil) async throws -> [HostRuntimeEvent] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("host.py")
        try source.write(to: script, atomically: true, encoding: .utf8)
        let runtime = BundledHostRuntime(python: URL(fileURLWithPath: "/usr/bin/python3"), script: script)
        var events: [HostRuntimeEvent] = []
        for try await event in runtime.events(for: command, deviceID: deviceID, permissionApp: permissionApp) { events.append(event) }
        return events
    }

    func testStreamsProgressAndValidatesLocalCompletion() async throws {
        let result = try await run("""
        import json, os, sys
        assert sys.argv[1] == 'start'
        assert 'OPENAI_API_KEY' not in os.environ
        assert sys.dont_write_bytecode and os.environ['PYTHONDONTWRITEBYTECODE']=='1'
        print(json.dumps({'phase':'starting','message':'Synthetic progress','progress':0.5}),flush=True)
        print(json.dumps({'ok':True,'origin':'http://127.0.0.1:5173'}),flush=True)
        """)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.first?.progress, 0.5)
        XCTAssertEqual(result.last?.ok, true)
    }

    func testDockerStatusFailureIsActionable() async throws {
        let result = try await run("""
        import json, sys
        assert sys.argv[1] == 'status'
        print(json.dumps({'ok':False,'code':'docker_missing','message':'Install Docker'}))
        sys.exit(2)
        """, command: .status)
        XCTAssertEqual(result.last?.code, "docker_missing")
        XCTAssertEqual(result.last?.ok, false)
    }

    func testRejectsUntrustedOriginsMalformedOversizedAndIncompleteOutput() async {
        for source in ["print('not json')", "print('x'*65537)",
            "print('{\"phase\":\"starting\"}')", "print('{\"ok\":true,\"origin\":\"https://untrusted.example.com\"}')",
            "print('{\"phase\":\"download\",\"progress\":2}')"] {
            do { _ = try await run(source); XCTFail("Invalid response accepted") }
            catch { XCTAssertTrue(error is HostRuntimeError) }
        }
    }

    func testLiteBundleDoesNotPretendItCanStartAHost() {
        XCTAssertNil(BundledHostRuntime.find(resources: nil))
        XCTAssertNil(BundledHostRuntime.find(resources: FileManager.default.temporaryDirectory))
    }

    func testPairingManagerUsesBundledLauncherAndOnlyOffersExistingGatewayManagement() async throws {
        let resources = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: resources) }
        XCTAssertNil(BundledHostRuntime.findPairingManager(resources: resources))
        let script = resources.appendingPathComponent("mobile.py")
        try "fixture".write(to: script, atomically: true, encoding: .utf8)
        XCTAssertNil(BundledHostRuntime.findPairingManager(resources: resources))
        let runtimeAssets = resources.appendingPathComponent("NativeHostRuntime")
        try FileManager.default.createDirectory(at: runtimeAssets, withIntermediateDirectories: true)
        try """
        set -eu
        [[ "$#" -eq 2 && "$1" == "\(script.path)" && "$2" == mobile-status ]]
        echo '{"ok":true,"enabled":false,"devices":[]}'
        """.write(to: runtimeAssets.appendingPathComponent("launch-python.sh"), atomically: true, encoding: .utf8)
        let runtime = try XCTUnwrap(BundledHostRuntime.findPairingManager(resources: resources))
        for try await event in runtime.events(for: .mobileStatus) {
            XCTAssertEqual(event.enabled, false)
            XCTAssertNil(event.code)
        }
        for command in [BundledHostRuntime.Command.start, .mobileEnable, .helpersUpdate] {
            do {
                for try await _ in runtime.events(for: command) {}
                XCTFail("The pairing manager accepted a host installation command")
            } catch HostRuntimeError.unavailable {}
        }
    }

    func testPairedMobileStatusAndShortLivedCode() async throws {
        let off = try await run("print('{\"ok\":true,\"enabled\":false,\"devices\":[]}')", command: .mobileStatus)
        XCTAssertEqual(off.last?.enabled, false)
        let paired = try await run("""
        import json, datetime
        expiry=(datetime.datetime.now(datetime.timezone.utc)+datetime.timedelta(seconds=120)).isoformat()
        print(json.dumps({'ok':True,'enabled':True,'origin':'https://fixture.example.ts.net:8443','devices':[],'code':'123456','expiresAt':expiry}))
        """, command: .mobilePair)
        XCTAssertEqual(paired.last?.code, "123456")
        XCTAssertNotNil(paired.last?.pairingExpiration)
    }

    func testMobileOriginAndRevocationArgumentsAreRestricted() async throws {
        for value in ["http://fixture.example.ts.net:8443", "https://fixture.example.ts.net", "https://fixture.example.ts.net.evil:8443", "https://user:password@fixture.ts.net:8443"] {
            XCTAssertNil(BundledHostRuntime.mobileEndpoint(value))
        }
        let result = try await run("""
        import json,sys
        assert sys.argv[1:] == ['mobile-revoke','--id','fixture-device']
        print(json.dumps({'ok':True,'enabled':True,'origin':'https://fixture.example.ts.net:8443','devices':[]}))
        """, command: .mobileRevoke, deviceID: "fixture-device")
        XCTAssertEqual(result.last?.devices, [])
        for value in ["--all", "; touch /tmp/unwanted", "../../device", ""] {
            do { _ = try await run("raise RuntimeError('must not execute')", command: .mobileRevoke, deviceID: value); XCTFail("Invalid ID accepted") }
            catch { XCTAssertTrue(error is HostRuntimeError) }
        }
    }

    func testBotEditorCommandTargetsOneDeviceAndDecodesItsGrant() async throws {
        let device = "01234567-89ab-cdef-0123-456789abcdef"
        let result = try await run("""
        import json,sys
        assert sys.argv[1:] == ['mobile-allow-bot-editor', '--id', '\(device)']
        print(json.dumps({'ok':True,'enabled':True,'origin':'https://fixture.ts.net:8443',
                          'devices':[{'id':'\(device)','name':'Fixture phone','botEditor':True}]}))
        """, command: .mobileAllowBotEditor, deviceID: device)
        XCTAssertEqual(result.last?.devices?.first?.botEditor, true)
        do {
            _ = try await run("raise RuntimeError('must not execute')", command: .mobileAllowBotEditor, deviceID: "all")
            XCTFail("A bulk edit grant was accepted")
        } catch HostRuntimeError.invalidResponse {}
    }

    func testExpiredAndMalformedPairingCodesAreRejected() async {
        for code in ["12345", "abc123", "123456"] {
            let source = """
            import json, datetime
            expiry='2000-01-01T00:00:00Z' if '\(code)'=='123456' else (datetime.datetime.now(datetime.timezone.utc)+datetime.timedelta(seconds=120)).isoformat()
            print(json.dumps({'ok':True,'enabled':True,'origin':'https://fixture.example.ts.net:8443','devices':[],'code':'\(code)','expiresAt':expiry}))
            """
            do { _ = try await run(source, command: .mobilePair); XCTFail("Expired or malformed pairing accepted") }
            catch { XCTAssertTrue(error is HostRuntimeError) }
        }
    }

    func testTailscaleSetupLinkOnlyAcceptsOfficialHTTPSHost() throws {
        for value in ["https://login.tailscale.com/admin/dns", "http://login.tailscale.com/admin/dns", "https://login.tailscale.com.evil/admin", "https://secret@login.tailscale.com/admin", "https://login.tailscale.com:8443/admin"] {
            let data = try JSONSerialization.data(withJSONObject: ["ok": false, "setupURL": value])
            let event = try JSONDecoder().decode(HostRuntimeEvent.self, from: data)
            XCTAssertEqual(event.tailscaleSetupURL != nil, value == "https://login.tailscale.com/admin/dns")
        }
    }

    func testPermissionStatusIsMetadataAndRequestUsesFixedLiteralApp() async throws {
        let status = try await run("""
        import json,sys
        assert sys.argv[1:] == ['permissions-status']
        print(json.dumps({'ok':True,'apps':[{'id':'calendar','status':'allowed'},{'id':'reminders','status':'denied'},{'id':'mail','status':'not_determined'}]}))
        """, command: .permissionsStatus)
        XCTAssertEqual(status.last?.apps?.count, 3)
        let requested = try await run("""
        import json,sys
        assert sys.argv[1:] == ['permissions-request','--app','calendar']
        print(json.dumps({'ok':True,'apps':[{'id':'calendar','status':'pending'}]}))
        """, command: .permissionsRequest, permissionApp: .calendar)
        XCTAssertEqual(requested.last?.apps?.first?.status, .pending)
        for command in [BundledHostRuntime.Command.start, .permissionsStatus] {
            do { _ = try await run("raise RuntimeError('must not execute')", command: command, permissionApp: .mail); XCTFail("Unexpected app argument accepted") }
            catch { XCTAssertTrue(error is HostRuntimeError) }
        }
    }

    func testPermissionStatusRejectsUnknownAndIncompleteStates() async {
        for payload in [
            "{\"ok\":true,\"apps\":[{\"id\":\"calendar\",\"status\":\"allowed\"}]}",
            "{\"ok\":true,\"apps\":[{\"id\":\"shell\",\"status\":\"allowed\"}]}",
            "{\"ok\":true,\"apps\":[{\"id\":\"calendar\",\"status\":\"success\"}]}"
        ] {
            do { _ = try await run("print('\(payload)')", command: .permissionsStatus); XCTFail("Invalid permission response accepted") }
            catch { XCTAssertTrue(error is HostRuntimeError) }
        }
        do { _ = try await run("raise RuntimeError('must not execute')", command: .permissionsRequest); XCTFail("Missing app accepted") }
        catch { XCTAssertTrue(error is HostRuntimeError) }
    }

    func testPermissionBusyRaceOnlyAcceptsOneExistingPendingRequest() async throws {
        let source = """
        import json
        print(json.dumps({'ok':True,'busy':True,'requestId':'a'*32,'apps':[{'id':'mail','status':'pending'}]}))
        """
        let event = try await run(source, command: .permissionsRequest, permissionApp: .calendar)
        XCTAssertEqual(event.last?.apps?.first?.id, .mail)
        for invalid in [source.replacingOccurrences(of: "'pending'", with: "'allowed'"), source.replacingOccurrences(of: "'a'*32", with: "'bad'")] {
            do { _ = try await run(invalid, command: .permissionsRequest, permissionApp: .calendar); XCTFail("Wrong-app success accepted") }
            catch { XCTAssertTrue(error is HostRuntimeError) }
        }
    }

    func testExplicitHelperUpdateProgressNeverBecomesBrowserNavigation() async throws {
        let result = try await run("""
        import json,sys
        assert sys.argv[1:] == ['helpers-update']
        print(json.dumps({'phase':'components','message':'Updating synthetic components'}))
        print(json.dumps({'ok':True,'message':'Components ready'}))
        """, command: .helpersUpdate)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.last?.ok, true)
        do { _ = try await run("print('{\"ok\":true,\"origin\":\"https://untrusted.example\"}')", command: .helpersUpdate); XCTFail("Unexpected navigation origin accepted") }
        catch { XCTAssertTrue(error is HostRuntimeError) }
    }
}
#endif
