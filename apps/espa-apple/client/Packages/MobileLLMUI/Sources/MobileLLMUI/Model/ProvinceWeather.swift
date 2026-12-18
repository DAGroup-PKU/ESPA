// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import Foundation

extension PhoneWebSearch {
    struct ProvinceWeatherRequest: Equatable {
        let name: String
        let code: Int
        let dayOffset: Int
    }

    private static let provinces: [(String, Int)] = [
        ("河北", 130000), ("山西", 140000), ("内蒙古", 150000), ("辽宁", 210000),
        ("吉林", 220000), ("黑龙江", 230000), ("江苏", 320000), ("浙江", 330000),
        ("安徽", 340000), ("福建", 350000), ("江西", 360000), ("山东", 370000),
        ("河南", 410000), ("湖北", 420000), ("湖南", 430000), ("广东", 440000),
        ("广西", 450000), ("海南", 460000), ("四川", 510000), ("贵州", 520000),
        ("云南", 530000), ("西藏", 540000), ("陕西", 610000), ("甘肃", 620000),
        ("青海", 630000), ("宁夏", 640000), ("新疆", 650000)
    ]

    static func provinceWeatherRequest(_ text: String) -> ProvinceWeatherRequest? {
        guard text.range(of: #"天气|气温|预报"#, options: .regularExpression) != nil,
              text.range(of: #"各(?:个)?(?:地级)?市|各地|全省|全区|逐市|每个市"#, options: .regularExpression) != nil,
              text.range(of: #"昨日|昨天|后天|过去|历史|实况|实时|逐小时|预警|空气质量|未来|下周|\d{1,2}月\d{1,2}日|\d{4}-\d{2}-\d{2}"#,
                         options: .regularExpression) == nil else { return nil }
        let tomorrow = text.contains("明天") || text.contains("明日")
        if tomorrow && (text.contains("今天") || text.contains("今日")) { return nil }
        let matches = provinces.filter { text.contains($0.0) }
        guard matches.count == 1, let (name, code) = matches.first else { return nil }
        return .init(name: name, code: code, dayOffset: tomorrow ? 1 : 0)
    }

    static func provinceWeatherFollowUp(_ question: String, previous: String) -> String? {
        guard question.trimmingCharacters(in: .whitespacesAndNewlines)
                  .range(of: #"^(?:那|那么)?(?:各(?:个)?市(?:区)?|各地)(?:的天气|天气|呢|怎么样)?[？?。]?$"#,
                         options: .regularExpression) != nil,
              let request = provinceWeatherRequest(previous + " 各市") else { return nil }
        return (request.dayOffset == 1 ? "明天" : "今天") + request.name + "各市天气"
    }

    struct ProvinceCity: Equatable {
        let name: String
        let latitude: Double
        let longitude: Double
    }

    private struct Districts: Decodable {
        struct Feature: Decodable {
            struct Properties: Decodable {
                let name: String
                let center: [Double]?
                let level: String
            }
            let properties: Properties
        }
        let features: [Feature]
    }

    private struct CityForecast: Decodable {
        struct Daily: Decodable {
            let time: [String]
            let weather_code: [Int?]
            let temperature_2m_min: [Double?]
            let temperature_2m_max: [Double?]
            let precipitation_sum: [Double?]
            let wind_speed_10m_max: [Double?]
        }

        let latitude: Double
        let longitude: Double
        let daily: Daily
    }

    static func provinceWeather(_ request: ProvinceWeatherRequest) async throws -> String {
        let regions = URLComponents(string: "https://geo.datav.aliyun.com/areas_v3/bound/\(request.code)_full.json")!
        let features = try JSONDecoder().decode(
            Districts.self, from: await download(regions, timeout: 7, maximumBytes: 4 * 1024 * 1024)
        ).features
        let cities = features.compactMap { entry -> ProvinceCity? in
            let item = entry.properties
            // The provider lists the province's divisions in a single response. Include all
            // prefecture rows, and directly administered county-level cities where supplied.
            guard item.level == "city" || item.level == "district",
                  let center = item.center, center.count == 2,
                  (-90...90).contains(center[1]), (-180...180).contains(center[0]),
                  item.name.range(of: #"^[\p{Han}]{2,22}$"#, options: .regularExpression) != nil else { return nil }
            return .init(name: item.name, latitude: center[1], longitude: center[0])
        }
        guard !cities.isEmpty, cities.count <= 40, Set(cities.map(\.name)).count == cities.count else {
            throw NativeWebSearchError.noSources
        }

        let timeZone = TimeZone(identifier: "Asia/Shanghai")!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let date = calendar.date(byAdding: .day, value: request.dayOffset, to: .now) else {
            throw NativeWebSearchError.noSources
        }
        let day = date.formatted(Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day())
        var forecast = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        forecast.queryItems = [
            .init(name: "latitude", value: cities.map { String($0.latitude) }.joined(separator: ",")),
            .init(name: "longitude", value: cities.map { String($0.longitude) }.joined(separator: ",")),
            .init(name: "daily", value: "weather_code,temperature_2m_min,temperature_2m_max,precipitation_sum,wind_speed_10m_max"),
            .init(name: "timezone", value: timeZone.identifier),
            .init(name: "start_date", value: day), .init(name: "end_date", value: day)
        ]
        let data = try await download(forecast, timeout: 10)
        guard let url = forecast.url,
              let report = try provinceWeatherReport(data, cities: cities, province: request.name, day: day, source: url)
        else { throw NativeWebSearchError.noSources }
        return report
    }

    static func provinceWeatherReport(
        _ data: Data, cities: [ProvinceCity], province: String, day: String, source: URL
    ) throws -> String? {
        let decoder = JSONDecoder()
        let forecasts = if cities.count == 1, let single = try? decoder.decode(CityForecast.self, from: data) {
            [single]
        } else {
            try decoder.decode([CityForecast].self, from: data)
        }
        // Multi-location responses are ordered. Check both the number of locations and each
        // grid point, so a missing or reordered forecast cannot be attributed to the wrong city.
        guard forecasts.count == cities.count else { return nil }
        var rows = [String]()
        var missing = [String]()
        for (city, result) in zip(cities, forecasts) {
            let daily = result.daily
            guard abs(result.latitude - city.latitude) < 0.35, abs(result.longitude - city.longitude) < 0.35,
                  let index = daily.time.firstIndex(of: day),
                  daily.weather_code.indices.contains(index), daily.temperature_2m_min.indices.contains(index),
                  daily.temperature_2m_max.indices.contains(index), daily.precipitation_sum.indices.contains(index),
                  daily.wind_speed_10m_max.indices.contains(index),
                  let code = daily.weather_code[index], let low = daily.temperature_2m_min[index],
                  let high = daily.temperature_2m_max[index], low <= high else {
                missing.append(city.name)
                continue
            }
            let rain = daily.precipitation_sum[index].map { "\($0.formatted(.number.precision(.fractionLength(0...1))))" } ?? "—"
            let wind = daily.wind_speed_10m_max[index].map { "\($0.formatted(.number.precision(.fractionLength(0...1))))" } ?? "—"
            let temperatures = "\(low.formatted(.number.precision(.fractionLength(0...1)))) ～ \(high.formatted(.number.precision(.fractionLength(0...1))))"
            rows.append("| \(city.name) | \(weatherLabel(code, chinese: true) ?? "天气类型未报告") | \(temperatures) | \(rain) | \(wind) |")
        }
        guard !rows.isEmpty else { return nil }
        var result = """
        **\(province)各市天气预报 · \(day)**

        | 城市 | 天气 | 低温～高温（°C） | 降水量（mm） | 最大风速（km/h） |
        | --- | --- | --- | --- | --- |
        """ + "\n" + rows.joined(separator: "\n")
        if !missing.isEmpty { result += "\n\n暂无可核实数据： " + missing.joined(separator: "、") + "。" }
        result += "\n\n按北京时间统计，预报点位为各市中心。来源：[Open-Meteo 预报数据](<\(source.absoluteString)>)。"
        return result
    }

    static func weatherLabel(_ code: Int, chinese: Bool) -> String? {
        let labels: (String, String)
        switch code {
        case 0: labels = ("晴", "clear")
        case 1: labels = ("大致晴朗", "mostly clear")
        case 2: labels = ("局部多云", "partly cloudy")
        case 3: labels = ("阴", "overcast")
        case 45, 48: labels = ("雾", "fog")
        case 51, 53, 55: labels = ("毛毛雨", "drizzle")
        case 56, 57: labels = ("冻毛毛雨", "freezing drizzle")
        case 61, 63, 65: labels = ("雨", "rain")
        case 66, 67: labels = ("冻雨", "freezing rain")
        case 71, 73, 75, 77: labels = ("雪", "snow")
        case 80, 81, 82: labels = ("阵雨", "rain showers")
        case 85, 86: labels = ("阵雪", "snow showers")
        case 95: labels = ("雷雨", "thunderstorms")
        case 96, 99: labels = ("雷雨伴冰雹", "thunderstorms with hail")
        default: return nil
        }
        return chinese ? labels.0 : labels.1
    }
}
