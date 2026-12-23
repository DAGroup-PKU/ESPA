// SPDX-License-Identifier: MIT

#if canImport(EventKit)
import EventKit
import XCTest
@testable import LLMCore

final class EventKitAdapterTests: XCTestCase {
    func testFirstCalendarWriteRequestsAddOnlyAccessOnce() async throws {
        var requests = 0
        try await EventKitStore.requireEventWriteAccess(status: .notDetermined) {
            requests += 1
            return true
        }
        XCTAssertEqual(requests, 1)
    }

    func testExistingWriteOnlyAndFullCalendarGrantsCanAddEventsWithoutPrompting() async throws {
        for status in [EKAuthorizationStatus.writeOnly, .fullAccess] {
            try await EventKitStore.requireEventWriteAccess(status: status) {
                XCTFail("An existing write grant must not request access again")
                return false
            }
        }
    }

    func testDeclinedOrRestrictedCalendarWriteDoesNotProceed() async throws {
        do {
            try await EventKitStore.requireEventWriteAccess(status: .notDetermined) { false }
            XCTFail("A declined request must not permit an event write")
        } catch EventStoreError.calendarAccessDenied {
        }

        for status in [EKAuthorizationStatus.denied, .restricted] {
            do {
                try await EventKitStore.requireEventWriteAccess(status: status) {
                    XCTFail("A blocked permission must not prompt again")
                    return true
                }
                XCTFail("Blocked access must not permit an event write")
            } catch EventStoreError.calendarAccessDenied {
            }
        }
    }
}
#endif
