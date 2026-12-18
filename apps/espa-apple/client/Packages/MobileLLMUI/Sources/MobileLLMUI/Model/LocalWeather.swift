// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import Foundation
import MapKit

extension PhoneWebSearch {
    struct LocalWeatherRequest: Equatable {
        let place: String
        let days: [Int]
        let current: Bool
        let chinese: Bool
    }

    struct WeatherPlace: Sendable {
        let name: String
        let latitude: Double
        let longitude: Double
        var reference: URL? = nil
    }

    enum PointWeatherError: Error {
        case unresolvedLocation, unverifiedForecast
        case providerUnavailable(String)
    }

    static func localWeatherRequest(_ text: String) -> LocalWeatherRequest? {
        let clean = suggestedQuery(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count <= 100, !clean.contains("://"),
              ChatTransferPrivacy.inspectingText(clean).categoryTitles.isEmpty,
              clean.range(of: #"(?i)各(?:个)?(?:地级)?市|各地|全省|全区|逐市|每个市|预警|警报|台风|空气质量|湿度[^吗呢？?]*对比|历史|往年|上周|下周|逐小时|几点|上午|下午|晚上|是否|会不会|建议|适合|和.+哪|相比|\d{1,2}月\d{1,2}日|\d{4}-\d{2}-\d{2}|\b(?:alert|warning|air quality|historic|hourly|next week|last week|versus|vs)\b"#,
                          options: .regularExpression) == nil else { return nil }

        let zh = clean.range(of: #"天气(?:预报)?|气温|温度"#, options: .regularExpression) != nil
        let en = clean.range(of: #"(?i)\b(?:weather|forecast|temperature)\b"#, options: .regularExpression) != nil
        guard zh || en else { return nil }
        let days = [
            (-1, #"(?i)昨天|昨日|\byesterday(?:'s)?\b"#),
            (0, #"(?i)今天|今日|\btoday(?:'s)?\b"#),
            (1, #"(?i)明天|明日|\btomorrow(?:'s)?\b"#),
            (2, #"(?i)后天|\bday after tomorrow\b"#)
        ]
        // Consume the longer phrase before detecting "tomorrow" inside it.
        var location = clean
        var offsets: [Int] = []
        for (offset, pattern) in days.reversed() {
            guard location.range(of: pattern, options: .regularExpression) != nil else { continue }
            offsets.append(offset)
            location = location.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        let current = location.range(of: #"(?i)现在|目前|当前|实时|实况|\b(?:currently|current|right now|now)\b"#,
                                     options: .regularExpression) != nil
        let decoration = #"(?i)^(?:请问|请|帮我|查一下|看看|我想知道)\s*|当地(?:的)?|的(?=\s*(?:天气|气温|温度))|天气(?:预报)?|气温|温度|现在|目前|当前|实时|实况|怎么样|如何|怎样|是多少|多少[度]?|是什么|(?<=\s)(?:和|及)(?=\s)|\b(?:what(?:'s| is)|how(?:'s| is)|can you|tell me|please|check|the|weather|forecast|temperature|for|in|at|currently|current|right now|now|like|and)\b"#
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "？?！!。．，,、：:和及与的"))
        location = location.replacingOccurrences(of: decoration, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: trim)
        guard (2...64).contains(location.count), location.rangeOfCharacter(from: .letters) != nil,
              location.range(of: #"(?i)我的|这里|这边|附近|所在|未来|查询|预报|比较|影响|原理|统计|[|？?，、；;]|\b(?:here|near me|my location|between|next)\b"#,
                             options: .regularExpression) == nil else { return nil }
        return .init(place: location, days: offsets.isEmpty ? [0] : offsets.sorted(),
                     current: current || offsets.isEmpty || offsets.contains(0), chinese: containsHan(clean))
    }

    static func localWeatherFollowUp(_ text: String, previous: String) -> String? {
        guard let previous = localWeatherRequest(previous),
              let match = try? Regex(#"(?i)^\s*(?:(?:那|那么|what about)\s*)?(今天|今日|明天|明日|后天|昨天|昨日|now|tomorrow|today|yesterday)(?:呢|怎么样|如何)?[？?。.!\s]*$"#)
                .firstMatch(in: text),
              let day = match.output[1].substring.map({ String($0).lowercased() }) else { return nil }
        if containsHan(day) { return day + previous.place + "天气" }
        return previous.place + " weather " + day
    }

    private struct WikiPlaceResponse: Decodable {
        struct Page: Decodable {
            struct Coordinate: Decodable {
                let lat: Double
                let lon: Double
                let primary: String?
                let globe: String
            }
            struct LanguageLink: Decodable {
                let title: String
                enum CodingKeys: String, CodingKey { case title = "*" }
            }
            let pageid: Int?
            let langlinks: [LanguageLink]?
            let pageprops: [String: String]?
            let coordinates: [Coordinate]?
        }
        struct Query: Decodable { let pages: [String: Page] }
        let query: Query
    }

    private static func wikiWeatherPlace(_ request: LocalWeatherRequest) async -> WeatherPlace? {
        let primary = await wikiWeatherPage(title: request.place, language: request.chinese ? "zh" : "en")
        guard let primary else { return nil }
        let page: WikiPlaceResponse.Page
        if primary.coordinates?.isEmpty != false, request.chinese,
           let linkedTitle = primary.langlinks?.first?.title,
           let linked = await wikiWeatherPage(title: linkedTitle, language: "en") {
            page = linked
        } else {
            page = primary
        }
        guard let point = page.coordinates?.first(where: { $0.primary != nil && $0.globe == "earth" }),
              (-90...90).contains(point.lat), (-180...180).contains(point.lon) else { return nil }
        return .init(name: request.place, latitude: point.lat, longitude: point.lon)
    }

    private static func wikiWeatherPage(title: String, language: String) async -> WikiPlaceResponse.Page? {
        var url = URLComponents(string: "https://\(language).wikipedia.org/w/api.php")!
        url.queryItems = [
            .init(name: "action", value: "query"), .init(name: "format", value: "json"),
            .init(name: "prop", value: language == "zh" ? "coordinates|pageprops|langlinks" : "coordinates|pageprops"),
            .init(name: "lllang", value: "en"), .init(name: "ppprop", value: "disambiguation"),
            .init(name: "redirects", value: "1"), .init(name: "converttitles", value: "1"),
            .init(name: "titles", value: title)
        ]
        guard let data = try? await download(url, timeout: 8, userAgent: "ESPA/0.4 (weather location lookup)"),
              let result = try? JSONDecoder().decode(WikiPlaceResponse.self, from: data),
              result.query.pages.count == 1, let page = result.query.pages.values.first,
              page.pageid != nil, page.pageprops?["disambiguation"] == nil else { return nil }
        return page
    }

    @MainActor
    private static func mapWeatherPlaces(_ place: String) async -> [WeatherPlace] {
        let searchRequest = MKLocalSearch.Request()
        searchRequest.naturalLanguageQuery = place
        let search = MKLocalSearch(request: searchRequest)
        return await withTaskCancellationHandler {
            guard let response = try? await search.start() else { return [] }
            return response.mapItems.prefix(8).compactMap { item in
                guard let name = item.name, !name.isEmpty else { return nil }
                let coordinate = item.placemark.coordinate
                guard CLLocationCoordinate2DIsValid(coordinate) else { return nil }
                let components = [name, item.placemark.locality, item.placemark.administrativeArea, item.placemark.country]
                    .compactMap { $0 }
                let canonical = canonicalPlaceName(place)
                let shortName = canonicalPlaceName(name)
                guard !shortName.isEmpty, canonical == shortName
                        || (canonical.contains(shortName) && components.dropFirst().contains { component in
                            let region = canonicalPlaceName(component)
                            return !region.isEmpty && region != shortName && canonical.contains(region)
                        })
                        || (shortName.hasSuffix("市") && String(shortName.dropLast()) == canonical) else { return nil }
                var seen = Set<String>()
                let label = components.filter { seen.insert($0).inserted }.joined(separator: " · ")
                return WeatherPlace(name: label, latitude: coordinate.latitude, longitude: coordinate.longitude)
            }
        } onCancel: {
            Task { @MainActor in search.cancel() }
        }
    }

    private static func canonicalPlaceName(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .init(identifier: "en_US_POSIX"))
            .filter { $0.isLetter || $0.isNumber }
    }

    private struct CityLocationResponse: Decodable {
        struct Location: Decodable {
            let name: String
            let latitude: Double
            let longitude: Double
            let admin1: String?
            let country: String?
            let population: Int?
        }
        let results: [Location]?
    }

    private static func cityWeatherPlaces(_ request: LocalWeatherRequest) async -> [WeatherPlace] {
        var url = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")!
        url.queryItems = [
            .init(name: "name", value: request.place), .init(name: "count", value: "8"),
            .init(name: "language", value: request.chinese ? "zh" : "en")
        ]
        guard let data = try? await download(url, timeout: 5),
              let reply = try? JSONDecoder().decode(CityLocationResponse.self, from: data) else { return [] }
        let query = canonicalPlaceName(request.place)
        let matches = (reply.results ?? []).filter { city in
            let name = canonicalPlaceName(city.name)
            return (name == query || name == query + "市") && (-90...90).contains(city.latitude)
                && (-180...180).contains(city.longitude)
        }.sorted { ($0.population ?? 0) > ($1.population ?? 0) }
        let population = matches.first?.population ?? 0
        return matches.filter { population < 50_000 || ($0.population ?? 0) >= population / 10 }.map { city in
            .init(name: [city.name, city.admin1, city.country].compactMap { $0 }.joined(separator: " · "),
                         latitude: city.latitude, longitude: city.longitude)
        }
    }

    private static func referenceWeatherPlace(_ request: LocalWeatherRequest) -> WeatherPlace? {
        let locations: [(aliases: [String], name: String, latitude: Double, longitude: Double, article: String)] = [
            (["斯坦福大学", "史丹佛大學", "史丹佛大学", "Stanford University"], "Stanford, California", 37.42823, -122.16886, "Stanford_University"),
            (["麻省理工学院", "麻省理工學院", "Massachusetts Institute of Technology"], "Cambridge, Massachusetts", 42.35982, -71.09210, "Massachusetts_Institute_of_Technology"),
            (["哈佛大学", "哈佛大學", "Harvard University"], "Cambridge, Massachusetts", 42.37444, -71.11694, "Harvard_University")
        ]
        let key = canonicalPlaceName(request.place)
        guard let location = locations.first(where: { $0.aliases.map(canonicalPlaceName).contains(key) }) else { return nil }
        return .init(name: request.place + " · " + location.name, latitude: location.latitude,
                     longitude: location.longitude, reference: URL(string: "https://en.wikipedia.org/wiki/" + location.article))
    }

    private static func weatherPlaces(_ request: LocalWeatherRequest) async -> [WeatherPlace] {
        // Resolve exact named places, native map entries and city names independently.
        // Never substitute the first fuzzy match for an unresolved landmark.
        await withTaskGroup(of: (Int, [WeatherPlace]).self, returning: [WeatherPlace].self) { group in
            group.addTask {
                if let exact = await wikiWeatherPlace(request) { return (0, [exact]) }
                return (0, [])
            }
            group.addTask { (1, await mapWeatherPlaces(request.place)) }
            group.addTask { (2, await cityWeatherPlaces(request)) }
            group.addTask {
                try? await Task.sleep(for: .seconds(10))
                return (3, [])
            }
            var exact: [WeatherPlace] = []
            var map: [WeatherPlace] = []
            var cities: [WeatherPlace] = []
            var completed = 0
            for await (provider, places) in group {
                if provider == 3 { break }
                if provider == 0 {
                    exact = places
                    let landmark = request.place.range(of: #"(?i)大学|学院|机场|体育场|博物馆|\b(?:university|college|airport|museum|stadium)\b"#,
                                                       options: .regularExpression) != nil
                    if landmark, !exact.isEmpty {
                        group.cancelAll()
                        return exact
                    }
                }
                if provider == 1 { map = places }
                if provider == 2 { cities = places }
                completed += 1
                if completed == 3 { break }
            }
            group.cancelAll()
            if cities.count > 1 { return cities }
            if !exact.isEmpty { return exact }
            if !map.isEmpty { return map }
            if !cities.isEmpty { return cities }
            return referenceWeatherPlace(request).map { [$0] } ?? []
        }
    }

    private struct PointForecast: Decodable {
        struct Daily: Decodable {
            let time: [Int]
            let weather_code: [Int?]
            let temperature_2m_min: [Double?]
            let temperature_2m_max: [Double?]
            let precipitation_probability_max: [Int?]
            let precipitation_sum: [Double?]
            let wind_speed_10m_max: [Double?]
        }
        struct Current: Decodable {
            let time: Int
            let weather_code: Int?
            let temperature_2m: Double?
            let relative_humidity_2m: Int?
            let wind_speed_10m: Double?
        }
        let latitude: Double
        let longitude: Double
        let timezone: String
        let utc_offset_seconds: Int
        let current: Current?
        let daily: Daily
    }

    static func pointWeather(_ request: LocalWeatherRequest) async throws -> (report: String, provider: String) {
        let places = await weatherPlaces(request)
        try Task.checkCancellation()
        guard let place = places.first else { throw PointWeatherError.unresolvedLocation }
        // Nearby candidates are usually multiple buildings or entrances of a single place.
        let alternatives = places.dropFirst().filter {
            abs($0.latitude - place.latitude) > 0.5 || abs($0.longitude - place.longitude) > 0.5
        }
        if let alternative = alternatives.first {
            let clarification = request.chinese
                ? "找到了多个可能的地点。你指的是 **\(place.name)**，还是 **\(alternative.name)**？请补充城市或国家。"
                : "I found more than one match. Do you mean **\(place.name)** or **\(alternative.name)**? Please include the city or country."
            return (clarification, "待确认地点")
        }
        do {
            return (try await openMeteoPointWeather(request, place: place), "Open-Meteo")
        } catch {
            try Task.checkCancellation()
            let summary: String
            switch error {
            case let http as PublicHTTPStatus: summary = "Open-Meteo \(http.localizedDescription)"
            case is DecodingError: summary = "Open-Meteo 数据格式异常"
            case let network as URLError: summary = "Open-Meteo 网络错误 \(network.errorCode)"
            case PointWeatherError.unverifiedForecast: summary = "Open-Meteo 日期或点位无法核实"
            default: summary = "Open-Meteo 未返回可核实数据"
            }
            if (18...72).contains(place.latitude), (-179 ... -64).contains(place.longitude),
               !request.days.contains(-1),
               let result = try? await nwsPointWeather(request, place: place) {
                return (result, "美国国家气象局 · \(summary)")
            }
            try Task.checkCancellation()
            throw PointWeatherError.providerUnavailable(summary)
        }
    }

    private static func openMeteoPointWeather(_ request: LocalWeatherRequest, place: WeatherPlace) async throws -> String {
        var url = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        url.queryItems = [
            .init(name: "latitude", value: String(place.latitude)), .init(name: "longitude", value: String(place.longitude)),
            .init(name: "timezone", value: "auto"), .init(name: "past_days", value: request.days.contains(-1) ? "1" : "0"),
            .init(name: "forecast_days", value: String(max(1, (request.days.max() ?? 0) + 1))),
            .init(name: "current", value: request.current ? "temperature_2m,weather_code,relative_humidity_2m,wind_speed_10m" : nil),
            .init(name: "daily", value: "weather_code,temperature_2m_min,temperature_2m_max,precipitation_probability_max,precipitation_sum,wind_speed_10m_max"),
            .init(name: "timeformat", value: "unixtime")
        ].filter { $0.value != nil }
        let data = try await download(url, timeout: 12)
        guard let source = url.url,
              let report = try pointWeatherReport(data, request: request, place: place, now: .now, source: source)
        else { throw PointWeatherError.unverifiedForecast }
        return report
    }

    private struct NWSPoint: Decodable {
        struct Properties: Decodable {
            let forecast: URL
            let observationStations: URL?
            let timeZone: String
        }
        let properties: Properties
    }

    private struct NWSForecast: Decodable {
        struct Properties: Decodable {
            struct Period: Decodable {
                struct Probability: Decodable { let value: Int? }
                let startTime: Date
                let endTime: Date
                let temperature: Int
                let temperatureUnit: String
                let windSpeed: String
                let probabilityOfPrecipitation: Probability
                let shortForecast: String
            }
            let updateTime: Date
            let periods: [Period]
        }
        let properties: Properties
    }

    private struct NWSStations: Decodable {
        let observationStations: [URL]
    }

    private struct NWSObservation: Decodable {
        struct Geometry: Decodable { let coordinates: [Double] }
        struct Properties: Decodable {
            struct Measurement: Decodable {
                let unitCode: String
                let value: Double?
            }
            let timestamp: Date
            let textDescription: String?
            let temperature: Measurement
            let relativeHumidity: Measurement?
            let windSpeed: Measurement?
        }
        let geometry: Geometry
        let properties: Properties
    }

    private static func nwsObservation(stations: URL?, place: WeatherPlace, zone: TimeZone,
                                       chinese: Bool, agent: String) async -> String? {
        guard let stations, let url = URLComponents(url: stations, resolvingAgainstBaseURL: false),
              url.scheme == "https", url.host == "api.weather.gov", url.user == nil, url.password == nil, url.port == nil,
              url.path.range(of: #"^/gridpoints/[A-Z]{3}/\d+,\d+/stations$"#, options: .regularExpression) != nil,
              let data = try? await download(url, timeout: 5, maximumBytes: 1_048_576, userAgent: agent),
              let sites = try? JSONDecoder().decode(NWSStations.self, from: data) else { return nil }
        let nearby = CLLocation(latitude: place.latitude, longitude: place.longitude)
        let result = await withTaskGroup(of: (NWSObservation, URL, Double)?.self) { group in
            for station in sites.observationStations.prefix(3) {
                guard let address = URLComponents(url: station, resolvingAgainstBaseURL: false),
                      address.scheme == "https", address.host == "api.weather.gov",
                      address.user == nil, address.password == nil, address.port == nil,
                      address.path.range(of: #"^/stations/[A-Z0-9]{3,12}$"#, options: .regularExpression) != nil,
                      let endpoint = URLComponents(url: station.appending(path: "observations/latest"),
                                                   resolvingAgainstBaseURL: false) else { continue }
                group.addTask {
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    guard let data = try? await download(endpoint, timeout: 5, userAgent: agent),
                          let observation = try? decoder.decode(NWSObservation.self, from: data),
                          let source = endpoint.url, observation.geometry.coordinates.count >= 2,
                          (-1_200...5_400).contains(Date.now.timeIntervalSince(observation.properties.timestamp)),
                          observation.properties.temperature.unitCode == "wmoUnit:degC",
                          observation.properties.temperature.value != nil else { return nil }
                    let latitude = observation.geometry.coordinates[1]
                    let longitude = observation.geometry.coordinates[0]
                    guard (-90...90).contains(latitude), (-180...180).contains(longitude) else { return nil }
                    let distance = nearby.distance(from: CLLocation(latitude: latitude, longitude: longitude))
                    return distance <= 25_000 ? (observation, source, distance) : nil
                }
            }
            var closest: (NWSObservation, URL, Double)?
            for await candidate in group {
                guard let candidate, candidate.2 < (closest?.2 ?? .infinity) else { continue }
                closest = candidate
            }
            return closest
        }
        guard let (observation, source, distance) = result,
              let temperature = observation.properties.temperature.value else { return nil }
        let reading = observation.properties
        let time = DateFormatter()
        time.locale = Locale(identifier: "en_US_POSIX")
        time.timeZone = zone
        time.dateFormat = "yyyy-MM-dd HH:mm"
        let label = reading.textDescription.flatMap { $0.isEmpty ? nil : nwsWeatherLabel($0, chinese: chinese) }
        let base = chinese
            ? "当地 \(time.string(from: reading.timestamp))，约 \(number(distance / 1_000)) 公里外的 [气象站](<\(source.absoluteString)>) 观测到 \(number(temperature)) °C"
            : "At \(time.string(from: reading.timestamp)) local time, a [station](<\(source.absoluteString)>) about \(number(distance / 1_000)) km away measured \(number(temperature)) °C"
        var fields = [base]
        if let label { fields.append(label) }
        if let humidity = reading.relativeHumidity, humidity.unitCode == "wmoUnit:percent", let value = humidity.value {
            fields.append((chinese ? "湿度 " : "humidity ") + "\(number(value))%")
        }
        if let wind = reading.windSpeed, let value = wind.value {
            if wind.unitCode == "wmoUnit:km_h-1" || wind.unitCode == "wmoUnit:m_s-1" {
                let kph = wind.unitCode == "wmoUnit:m_s-1" ? value * 3.6 : value
                fields.append((chinese ? "风速 " : "wind ") + "\(number(kph)) km/h")
            }
        }
        return fields.joined(separator: chinese ? "，" : ", ") + (chinese ? "。" : ".")
    }

    private static func nwsWeatherLabel(_ value: String, chinese: Bool) -> String {
        guard chinese else { return value }
        switch value.lowercased() {
        case "clear", "sunny": return "晴"
        case "mostly clear", "mostly sunny": return "大致晴朗"
        case "partly cloudy", "partly sunny": return "局部多云"
        case "mostly cloudy": return "大部分多云"
        case "cloudy", "overcast": return "阴"
        case "light rain": return "小雨"
        case "chance light rain": return "可能有小雨"
        case "rain", "heavy rain": return value.lowercased() == "heavy rain" ? "大雨" : "雨"
        case "rain showers", "showers": return "阵雨"
        case "fog", "mist": return "雾"
        default: return value
        }
    }

    private static func nwsPointWeather(_ request: LocalWeatherRequest, place: WeatherPlace) async throws -> String? {
        let latitude = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), place.latitude)
        let longitude = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), place.longitude)
        guard let pointURL = URLComponents(string: "https://api.weather.gov/points/\(latitude),\(longitude)") else { return nil }
        let agent = "ESPA/0.4 (public location forecast)"
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let point = try decoder.decode(NWSPoint.self, from: await download(pointURL, timeout: 7, userAgent: agent)).properties
        guard let forecastURL = URLComponents(url: point.forecast, resolvingAgainstBaseURL: false),
              forecastURL.scheme == "https", forecastURL.host == "api.weather.gov",
              forecastURL.user == nil, forecastURL.password == nil, forecastURL.port == nil,
              forecastURL.path.range(of: #"^/gridpoints/[A-Z]{3}/\d+,\d+/forecast$"#, options: .regularExpression) != nil,
              let zone = TimeZone(identifier: point.timeZone) else { return nil }
        async let observation = request.current
            ? nwsObservation(stations: point.observationStations, place: place, zone: zone, chinese: request.chinese, agent: agent)
            : nil
        let forecast = try decoder.decode(NWSForecast.self, from: await download(forecastURL, timeout: 7, userAgent: agent)).properties
        let now = Date.now
        guard (-1_200...43_200).contains(now.timeIntervalSince(forecast.updateTime)) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let dayFormat = Date.ISO8601FormatStyle(timeZone: zone).year().month().day()
        let clockFormat = DateFormatter()
        clockFormat.locale = Locale(identifier: "en_US_POSIX")
        clockFormat.dateFormat = "HH:mm"
        clockFormat.timeZone = zone
        let zh = request.chinese
        var lines: [String] = []
        for day in request.days {
            guard let start = calendar.date(byAdding: .day, value: day, to: calendar.startOfDay(for: now)),
                  let end = calendar.date(byAdding: .day, value: 1, to: start) else { continue }
            let rows = forecast.periods.filter { $0.startTime < end && $0.endTime > max(start, now) }
            guard !rows.isEmpty else { continue }
            lines.append("**\(start.formatted(dayFormat))**")
            for row in rows {
                let time = clockFormat.string(from: max(start, row.startTime)) + "–"
                    + (row.endTime >= end ? "24:00" : clockFormat.string(from: row.endTime))
                let value = Double(row.temperature)
                let celsius = row.temperatureUnit == "F" ? (value - 32) * 5 / 9 : value
                guard row.temperatureUnit == "F" || row.temperatureUnit == "C" else { continue }
                let temp = celsius.formatted(.number.precision(.fractionLength(0...1)))
                let rain = row.probabilityOfPrecipitation.value.map { "\($0)%" } ?? "—"
                lines.append("- \(time) · \(nwsWeatherLabel(row.shortForecast, chinese: zh)) · \(temp) °C · \(zh ? "降水概率" : "precipitation chance") \(rain) · \(zh ? "风" : "wind") \(row.windSpeed)")
            }
        }
        guard lines.contains(where: { $0.hasPrefix("- ") }) else { return nil }
        let header = zh ? "**\(place.name)当地分时预报**" : "**\(place.name) local forecast**"
        let observationText = await observation
        let currentNote: String
        if let observationText {
            currentNote = "\n\n" + observationText
        } else if request.current {
            currentNote = zh ? "\n\n当前观测暂不可核实，以下是气象局分时预报。" : "\n\nCurrent observations could not be verified. These are the official forecast periods."
        } else {
            currentNote = ""
        }
        let footer = zh
            ? "时区 \(zone.identifier)。来源 [美国国家气象局](<\(point.forecast.absoluteString)>)。"
            : "Time zone \(zone.identifier). Source [US National Weather Service](<\(point.forecast.absoluteString)>)."
        return header + currentNote + "\n\n" + lines.joined(separator: "\n\n") + "\n\n" + footer
    }

    static func pointWeatherReport(_ data: Data, request: LocalWeatherRequest, place: WeatherPlace,
                                   now: Date, source: URL) throws -> String? {
        let forecast = try JSONDecoder().decode(PointForecast.self, from: data)
        guard abs(forecast.latitude - place.latitude) < 0.35,
              abs(forecast.longitude - place.longitude) < 0.35,
              let zone = TimeZone(identifier: forecast.timezone),
              abs(zone.secondsFromGMT(for: now) - forecast.utc_offset_seconds) <= 3_600 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let isoDay = Date.ISO8601FormatStyle(timeZone: zone).year().month().day()
        let today = now.formatted(isoDay)
        let zh = request.chinese
        let daily = forecast.daily
        var report = "**\(place.name)\(zh ? "天气" : " weather")**"
        var substantiated = false
        if request.current {
            let reading = forecast.current
            if let current = reading, let temperature = current.temperature_2m, let code = current.weather_code,
               (-1_200...5_400).contains(now.timeIntervalSince1970 - Double(current.time)),
               let label = weatherLabel(code, chinese: zh) {
                let f = DateFormatter()
                f.locale = Locale(identifier: "en_US_POSIX")
                f.timeZone = zone
                f.dateFormat = "yyyy-MM-dd HH:mm"
                let time = f.string(from: Date(timeIntervalSince1970: Double(current.time)))
                let wind = current.wind_speed_10m.map { "\(number($0)) km/h" } ?? (zh ? "暂无" : "unavailable")
                let humidity = current.relative_humidity_2m.map { "\($0)%" } ?? (zh ? "暂无" : "unavailable")
                report += zh
                    ? "\n\n当地 \(time) 的当前天气估计为\(label)，\(number(temperature)) °C，湿度 \(humidity)，风速 \(wind)。"
                    : "\n\nCurrent estimate as of \(time) local time: \(label), \(number(temperature)) °C, humidity \(humidity), wind \(wind)."
                substantiated = true
            } else {
                report += zh ? "\n\n当前天气数据暂不可核实。" : "\n\nCurrent conditions could not be verified."
            }
        }
        for offset in request.days {
            guard let date = calendar.date(byAdding: .day, value: offset, to: now) else { continue }
            let day = date.formatted(isoDay)
            guard let index = daily.time.firstIndex(where: {
                      // Open-Meteo daily Unix timestamps use a fixed response offset.
                      Date(timeIntervalSince1970: TimeInterval($0) + Double(forecast.utc_offset_seconds))
                          .formatted(Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day()) == day
                  }),
                  daily.weather_code.indices.contains(index), daily.temperature_2m_min.indices.contains(index),
                  daily.temperature_2m_max.indices.contains(index), daily.precipitation_probability_max.indices.contains(index),
                  daily.precipitation_sum.indices.contains(index), daily.wind_speed_10m_max.indices.contains(index),
                  let code = daily.weather_code[index], let label = weatherLabel(code, chinese: zh),
                  let low = daily.temperature_2m_min[index], let high = daily.temperature_2m_max[index], low <= high else {
                report += zh ? "\n\n**\(day)** · 暂无可核实的逐日数据。" : "\n\n**\(day)** · Daily data could not be verified."
                continue
            }
            let probability = daily.precipitation_probability_max[index].map { "\($0)%" } ?? "—"
            let rain = daily.precipitation_sum[index].map { "\(number($0)) mm" } ?? "—"
            let wind = daily.wind_speed_10m_max[index].map { "\(number($0)) km/h" } ?? "—"
            let display = day == today ? "\(day)（\(zh ? "当地今天" : "local today")）" : day
            report += zh
                ? "\n\n**\(display)** · \(label)，\(number(low))～\(number(high)) °C，最高降水概率 \(probability)，预计降水量 \(rain)，最大风速 \(wind)。"
                : "\n\n**\(display)** · \(label), \(number(low))–\(number(high)) °C, maximum precipitation chance \(probability), total precipitation \(rain), maximum wind \(wind)."
            substantiated = true
        }
        guard substantiated else { return nil }
        report += zh
            ? "\n\n时区 \(zone.identifier)。来源 [Open-Meteo 天气数据](<\(source.absoluteString)>)。"
            : "\n\nTime zone \(zone.identifier). Source [Open-Meteo weather data](<\(source.absoluteString)>)."
        if let reference = place.reference {
            report += zh ? " [地点坐标参考](<\(reference.absoluteString)>)." : " [Location reference](<\(reference.absoluteString)>)."
        }
        return report
    }

    private static func number(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...1)))
    }
}
