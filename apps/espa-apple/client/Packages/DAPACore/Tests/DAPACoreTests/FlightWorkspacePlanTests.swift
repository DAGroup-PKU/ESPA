// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation
import XCTest
@testable import DAPACore

final class FlightWorkspacePlanTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_799_856_000)

    func testSearchUsesOfficialPublicEntryAndChinaDateForReviewedDraft() throws {
        let departure = Date(timeInterval: 5 * 3600, since: now)
        let search = try XCTUnwrap(FlightWorkspaceSearch(departureCity: " 北京 ", arrivalCity: "深圳",
                                                       departureDate: departure, adults: 2, children: 1, infants: 0, now: now))
        XCTAssertEqual(search.departureCity, "北京")
        XCTAssertEqual(search.departureDate, FlightWorkspaceSearch.operatorCalendar.startOfDay(for: departure))
        XCTAssertEqual(FlightWorkspaceSearch.operatorPage.absoluteString, "https://flights.ctrip.com/online/channel/domestic")
        XCTAssertTrue(search.taskDraft.contains("2 位成人、1 位儿童、0 位婴儿"))
        XCTAssertTrue(search.taskDraft.contains("不建单、不付款"))
    }

    func testRefusesInvalidSearchInputsAndPastDates() {
        func search(_ from: String = "北京", _ to: String = "深圳", date: Date? = nil,
                    adults: Int = 1, children: Int = 0, infants: Int = 0) -> FlightWorkspaceSearch? {
            FlightWorkspaceSearch(departureCity: from, arrivalCity: to, departureDate: date ?? now,
                                  adults: adults, children: children, infants: infants, now: now)
        }
        XCTAssertNil(search("北京\nhttps://invalid.test"))
        XCTAssertNil(search(" 北京 ", "北京"))
        XCTAssertNil(search(date: now.addingTimeInterval(-86_400)))
        XCTAssertNil(search(adults: 0))
        XCTAssertNil(search(infants: 2))
    }

    func testSelectionCarriesOnlyReviewedFlightAndQuoteWithoutOrderOrPayment() throws {
        let search = try XCTUnwrap(FlightWorkspaceSearch(departureCity: "北京", arrivalCity: "深圳",
                                                       departureDate: now, adults: 1, children: 0, infants: 0, now: now))
        let selection = try XCTUnwrap(FlightWorkspaceSelection(search: search, flightNumber: "ca1234",
                                                               cabin: .business, reviewedTotalCNY: "810.50"))
        XCTAssertEqual(selection.flightNumber, "CA1234")
        XCTAssertTrue(selection.taskDraft.contains("CA1234 航班、公务舱"))
        XCTAssertTrue(selection.taskDraft.contains("用户核对的全体旅客总价为人民币 810.50 元"))
        XCTAssertTrue(selection.taskDraft.contains("不提交订单、不付款"))
        let withoutPrice = try XCTUnwrap(FlightWorkspaceSelection(search: search, flightNumber: "9C8611",
                                                                 cabin: .economy, reviewedTotalCNY: ""))
        XCTAssertNil(withoutPrice.reviewedTotalCNY)
        XCTAssertTrue(withoutPrice.taskDraft.contains("用户尚未核对全体旅客总价"))
        XCTAssertNil(FlightWorkspaceSelection(search: search, flightNumber: "CA1234\n下单",
                                              cabin: .business, reviewedTotalCNY: "810"))
        XCTAssertNil(FlightWorkspaceSelection(search: search, flightNumber: "CA1234", cabin: .business,
                                              reviewedTotalCNY: "0"))
    }

    func testSavedSelectionRestoresTheExactReviewedItineraryAndQuote() throws {
        let search = try XCTUnwrap(FlightWorkspaceSearch(departureCity: "北京", arrivalCity: "深圳",
                                                        departureDate: now, adults: 2, children: 1, infants: 1, now: now))
        let selection = try XCTUnwrap(FlightWorkspaceSelection(search: search, flightNumber: "CA1234",
                                                              cabin: .business, reviewedTotalCNY: "810.50"))
        let plan = FlightWorkspaceDraft.selection(selection)
        let data = try JSONEncoder().encode(plan)
        let decoded = try JSONDecoder().decode(FlightWorkspaceDraft.self, from: data)
        XCTAssertEqual(decoded.validated(at: now), plan)
        XCTAssertEqual(decoded.taskDraft, selection.taskDraft)
        XCTAssertTrue(decoded.handoffSummary.contains("北京 → 深圳"))
        XCTAssertTrue(decoded.handoffSummary.contains("2 位成人、1 位儿童、1 位婴儿"))
        XCTAssertTrue(decoded.handoffSummary.contains("CA1234 · 公务舱 · 核对时的总价 ¥810.50"))
        XCTAssertNil(decoded.validated(at: now.addingTimeInterval(86_400)))

        let invalid = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "CA1234", with: "不合法")
        let corrupted = try JSONDecoder().decode(FlightWorkspaceDraft.self, from: Data(invalid.utf8))
        XCTAssertNil(corrupted.validated(at: now))
    }
}
