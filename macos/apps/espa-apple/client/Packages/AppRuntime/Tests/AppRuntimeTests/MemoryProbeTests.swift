// SPDX-License-Identifier: MIT

import XCTest
@testable import AppRuntime

final class MemoryProbeTests: XCTestCase {
    private let gib: UInt64 = 1 << 30
    private let mib: UInt64 = 1 << 20

    func testMacOSPassiveLowHeadroomDoesNotBlockOrClampTargetAllocation() {
        // Real 16 GiB Apple M3 sample: passive vm_stat headroom is 4.64 GiB while
        // compressed/file-backed pages are reclaimable by macOS VM on demand.
        let reading = EngineMemoryReading(
            total: 16 * gib,
            used: 0,
            headroom: 4_983_000_000,
            reserve: 1_717_986_918,
            time: 1_798_183_008
        )
        let target65 = reading.target(65)
        XCTAssertEqual(reading.allocationRoom(percent: 65, enforceHeadroom: false), target65)
        XCTAssertFalse(reading.isCriticallyOver(65, graceBytes: 256 * mib, criticalHeadroom: 0))

        // Even transient 0-byte passive headroom must not trigger a false macOS abort.
        let zeroHeadroom = EngineMemoryReading(
            total: 16 * gib, used: 4 * gib, headroom: 0, reserve: 1_717_986_918, time: 1_798_183_008
        )
        XCTAssertEqual(zeroHeadroom.allocationRoom(percent: 65, enforceHeadroom: false), target65 - 4 * gib)
        XCTAssertFalse(zeroHeadroom.isCriticallyOver(65, graceBytes: 256 * mib, criticalHeadroom: 0))
    }

    func testMacOSStillEnforcesConfiguredUserBudgetCeiling() {
        let total = 16 * gib
        let target65 = total * 65 / 100
        let grace = 256 * mib

        let atGrace = EngineMemoryReading(total: total, used: target65 + grace, headroom: 8 * gib, reserve: gib, time: 0)
        XCTAssertEqual(atGrace.allocationRoom(percent: 65, enforceHeadroom: false), 0)
        XCTAssertFalse(atGrace.isCriticallyOver(65, graceBytes: grace, criticalHeadroom: 0))

        let overGrace = EngineMemoryReading(total: total, used: target65 + grace + 1, headroom: 8 * gib, reserve: gib, time: 0)
        XCTAssertEqual(overGrace.allocationRoom(percent: 65, enforceHeadroom: false), 0)
        XCTAssertTrue(overGrace.isCriticallyOver(65, graceBytes: grace, criticalHeadroom: 0))
    }

    func testIOSJetsamHeadroomGateRemainsStrictlyEnforced() {
        let reading = EngineMemoryReading(
            total: 12 * gib, used: 2 * gib, headroom: 1_536 * mib, reserve: 512 * mib, time: 0
        )
        // Only 1 GiB growth room above 512 MiB Jetsam reserve.
        XCTAssertEqual(reading.allocationRoom(percent: 65, enforceHeadroom: true), 1 * gib)
        XCTAssertFalse(reading.isCriticallyOver(65, graceBytes: 256 * mib, criticalHeadroom: 256 * mib))

        let imminentJetsam = EngineMemoryReading(
            total: 12 * gib, used: 0, headroom: 200 * mib, reserve: 512 * mib, time: 0
        )
        XCTAssertEqual(imminentJetsam.allocationRoom(percent: 65, enforceHeadroom: true), 0)
        XCTAssertTrue(imminentJetsam.isCriticallyOver(65, graceBytes: 256 * mib, criticalHeadroom: 256 * mib))
    }

    func testPercentClampingAndOverflowBoundaries() {
        let reading = EngineMemoryReading(total: 16 * gib, used: 0, headroom: 100, reserve: 500, time: 0)
        XCTAssertEqual(reading.target(0), 16 * gib * 25 / 100)
        XCTAssertEqual(reading.target(100), 16 * gib * 80 / 100)
        XCTAssertEqual(reading.remaining(65), 0)

        let huge = EngineMemoryReading(total: UInt64.max / 100, used: UInt64.max, headroom: 0, reserve: 0, time: 0)
        XCTAssertEqual(huge.targetRemaining(80), 0)
        XCTAssertTrue(huge.isCriticallyOver(80, graceBytes: 256 * mib, criticalHeadroom: 0))
    }

    #if os(macOS)
    func testMacOSPlatformFlagDisablesPassiveHeadroomGate() {
        XCTAssertFalse(MemoryProbe.enforcesHeadroomGate)
    }
    #else
    func testNonMacOSPlatformFlagEnablesJetsamHeadroomGate() {
        XCTAssertTrue(MemoryProbe.enforcesHeadroomGate)
    }
    #endif
}
