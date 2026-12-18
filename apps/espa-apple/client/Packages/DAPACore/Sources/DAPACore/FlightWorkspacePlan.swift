// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation

public struct FlightWorkspaceSearch: Codable, Equatable, Sendable {
    public static let operatorPage = URL(string: "https://flights.ctrip.com/online/channel/domestic")!
    public static let timeZone = TimeZone(identifier: "Asia/Shanghai")!

    public let departureCity: String
    public let arrivalCity: String
    public let departureDate: Date
    public let adults: Int
    public let children: Int
    public let infants: Int

    public init?(departureCity: String, arrivalCity: String, departureDate: Date,
                 adults: Int, children: Int, infants: Int, now: Date = .now) {
        guard let departure = Self.city(departureCity), let arrival = Self.city(arrivalCity),
              departure.compare(arrival, options: [.caseInsensitive, .widthInsensitive]) != .orderedSame,
              departureDate.timeIntervalSinceReferenceDate.isFinite,
              now.timeIntervalSinceReferenceDate.isFinite,
              (1...9).contains(adults), (0...8).contains(children), (0...8).contains(infants),
              infants <= adults, adults + children + infants <= 9 else { return nil }
        let calendar = Self.operatorCalendar
        let day = calendar.startOfDay(for: departureDate)
        guard day >= calendar.startOfDay(for: now) else { return nil }
        self.departureCity = departure
        self.arrivalCity = arrival
        self.departureDate = day
        self.adults = adults
        self.children = children
        self.infants = infants
    }

    public static var operatorCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    public var taskDraft: String {
        """
        在工作区 Chromium 中打开携程国内机票官方入口 \(Self.operatorPage.absoluteString)，\(searchCriteria)。
        在页面选择单程，使用城市选择器和日期、人数控件，核对结果页实际生效的搜索条件。只查询和比较，可以展开候选舱位。把实际显示的最多 5 个方案列出，明确航班号、实际起降机场与时间、舱位、行李、退改及价格口径。待核实的内容注明待核实，区分单人起价与全体旅客含税总价。登录或验证需要用户接管，查询阶段不填写旅客、不建单、不付款。
        """
    }

    fileprivate var dateText: String {
        let day = Self.operatorCalendar.dateComponents([.year, .month, .day], from: departureDate)
        return String(format: "%04d-%02d-%02d", day.year ?? 0, day.month ?? 0, day.day ?? 0)
    }

    fileprivate var travelerText: String { "\(adults) 位成人、\(children) 位儿童、\(infants) 位婴儿" }

    fileprivate var searchCriteria: String {
        "查询 \(dateText)（中国标准时间）\(departureCity)至\(arrivalCity)的国内单程航班，\(travelerText)"
    }

    private static func city(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespaces)
        let allowed = CharacterSet.letters.union(.nonBaseCharacters).union(CharacterSet(charactersIn: " -·"))
        guard !value.isEmpty, value.utf8.count <= 96,
              value.unicodeScalars.allSatisfy(allowed.contains),
              value.unicodeScalars.contains(where: CharacterSet.letters.contains) else { return nil }
        return value
    }
}

public struct FlightWorkspaceSelection: Codable, Equatable, Sendable {
    public enum Cabin: String, Codable, CaseIterable, Identifiable, Sendable {
        case economy = "经济舱"
        case premiumEconomy = "超级经济舱"
        case business = "公务舱"
        case first = "头等舱"
        public var id: String { rawValue }
    }

    public let search: FlightWorkspaceSearch
    public let flightNumber: String
    public let cabin: Cabin
    public let reviewedTotalCNY: String?

    public init?(search: FlightWorkspaceSearch, flightNumber: String, cabin: Cabin, reviewedTotalCNY: String) {
        let number = flightNumber.trimmingCharacters(in: .whitespaces).uppercased()
        let total = reviewedTotalCNY.trimmingCharacters(in: .whitespaces)
        guard number.range(of: #"\A(?:[A-Z][A-Z0-9]|[0-9][A-Z])[0-9]{1,4}[A-Z]?\z"#,
                           options: .regularExpression) != nil,
              total.isEmpty || (total.range(of: #"\A[0-9]{1,7}(\.[0-9]{1,2})?\z"#,
                                            options: .regularExpression) != nil
                                && (Decimal(string: total, locale: Locale(identifier: "en_US_POSIX")) ?? 0) > 0)
        else { return nil }
        self.search = search
        self.flightNumber = number
        self.cabin = cabin
        self.reviewedTotalCNY = total.isEmpty ? nil : total
    }

    public var taskDraft: String {
        let quote = reviewedTotalCNY.map { "用户核对的全体旅客总价为人民币 \($0) 元" } ?? "用户尚未核对全体旅客总价"
        return """
        在工作区 Chromium 中准备携程国内机票预订。\(search.searchCriteria)。用户选定了 \(flightNumber) 航班、\(cabin.rawValue)，\(quote)。
        先读取已打开的携程页面。若需要重新查询，只从官方入口 \(FlightWorkspaceSearch.operatorPage.absoluteString) 进入。核对航班号、实际机场和时间、日期、人数、舱位、行李、退改及全体旅客含税总价。遇到变更、未知金额或额外收费时停下，列出待核对项。只有明确不会建单的导航才可进入预订详情。到需要旅客资料、登录、验证或可能建单的步骤前暂停，请用户接管操作。本次只准备预订，不提交订单、不付款、不重试不确定的交易。
        """
    }
}

/// The last flight criteria or selection the user explicitly filled into a workspace task.
public enum FlightWorkspaceDraft: Codable, Equatable, Sendable {
    case search(FlightWorkspaceSearch)
    case selection(FlightWorkspaceSelection)

    public var search: FlightWorkspaceSearch {
        switch self {
        case .search(let search): search
        case .selection(let selection): selection.search
        }
    }

    public var selection: FlightWorkspaceSelection? {
        if case .selection(let selection) = self { return selection }
        return nil
    }

    public var taskDraft: String { selection?.taskDraft ?? search.taskDraft }

    public var handoffSummary: String {
        let search = search
        let route = "\(search.departureCity) → \(search.arrivalCity) · \(search.dateText)（中国标准时间）"
        guard let selection else { return "\(route)\n\(search.travelerText)" }
        let total = selection.reviewedTotalCNY.map { "核对时的总价 ¥\($0)" } ?? "总价待核对"
        return "\(route)\n\(search.travelerText)\n\(selection.flightNumber) · \(selection.cabin.rawValue) · \(total)"
    }

    /// Reapply form validation to decoded drafts. Expired travel is never reused or moved to a new date.
    public func validated(at now: Date = .now) -> Self? {
        let source = search
        guard let search = FlightWorkspaceSearch(departureCity: source.departureCity, arrivalCity: source.arrivalCity,
                                                 departureDate: source.departureDate, adults: source.adults,
                                                 children: source.children, infants: source.infants, now: now) else { return nil }
        guard let selection else { return .search(search) }
        guard let reviewed = FlightWorkspaceSelection(search: search, flightNumber: selection.flightNumber,
                                                       cabin: selection.cabin, reviewedTotalCNY: selection.reviewedTotalCNY ?? "")
        else { return nil }
        return .selection(reviewed)
    }
}
