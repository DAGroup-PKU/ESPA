// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import Foundation
import LLMCore

enum HuggingFacePapers {
    static let homepage = "https://huggingface.co/papers"
    typealias Download = PublicResourceRead.Download
    private static let collectionNames = ["daily papers", "daily paper"]
    private static let mirrorHost = "hf-mirror.com"

    struct Report {
        let text: String
        var mirror: String? = nil
        var failed = false
    }

    struct Request: Equatable {
        enum Period: Equatable { case exact, today, latest }
        let day: String
        let limit: Int
        let english: Bool
        let landingOnly: Bool
        let includesSummary: Bool
        let invalidDate: Bool
        let period: Period
        var allowsLatestAvailable: Bool { period == .latest }

        init?(_ input: String, now: Date = .now, calendar: Calendar = .autoupdatingCurrent) {
            let listingURL = #"(?i)(?<![a-z0-9./:@_-])https://huggingface\.co/papers(?:/date/\d{4}-\d{2}-\d{2})?/?(?=$|[\s，。！？；、）)\]】>])"#
            let organization = #"(?i)(?<![a-z0-9])(?:hugging\s*face|hf)(?![a-z0-9])"#
            let section = #"(?i)(?<![a-z])(?:daily[\s-]*)?papers?(?![a-z])|(?:每日\s*)?论文|每日文章"#
            let lookup = PhoneWebSearch.suggestedQuery(PublicSearchText.lookupText(input))
            let hasOrganization = lookup.range(of: organization, options: .regularExpression) != nil
            let text = hasOrganization ? PublicSearchText.canonicalizingResource(in: lookup, names: collectionNames) : lookup
            let listingRange = text.range(of: listingURL, options: .regularExpression)
            let subject = text.replacingOccurrences(of: organization, with: " ", options: .regularExpression)
            guard listingRange != nil || (hasOrganization && subject.range(of: section, options: .regularExpression) != nil)
            else { return nil }
            let link = #"(?i)官网|官方网站|入口|网址|链接|\b(?:official|homepage|link|website|url)\b"#

            let question = listingRange.map { text.replacingCharacters(in: $0, with: " ") } ?? text
            let urlDate = listingRange.flatMap { URL(string: String(text[$0]))?.lastPathComponent } ?? ""
            let dated = PublicSearchDate.explicitDays(in: question) + PublicSearchDate.explicitDays(in: urlDate)
            let year = calendar.component(.year, from: now)
            let absoluteDays = dated.compactMap { $0.isoDay(defaultYear: year) }
            let offsets = PublicSearchDate.relativeOffsets(in: question)
            let days = Set(absoluteDays + offsets.map { PublicSearchDate.localDay(now, offset: $0, calendar: calendar) })
            invalidDate = days.count > 1 || absoluteDays.count != dated.count
            day = days.first ?? PublicSearchDate.localDay(now, calendar: calendar)
            period = !dated.isEmpty || offsets.contains(where: { $0 != 0 }) ? .exact : offsets.isEmpty ? .latest : .today
            let undated = question.replacingOccurrences(of: PublicSearchDate.explicitPattern + "|" + PublicSearchDate.relativePattern,
                                                          with: " ", options: .regularExpression)
            let count = try? Regex(#"(?i)(?:\btop\s+(\d{1,3})\b|前\s*([0-9]{1,3}|[一二两三四五六七八九十])\s*(?:名|篇|条)?|([0-9]{1,3}|[一二两三四五六七八九十])\s*(?:名|篇|条))"#)
                .firstMatch(in: undated)
            let rawCount = count.flatMap { $0.output[1].substring ?? $0.output[2].substring ?? $0.output[3].substring }.map(String.init)
            let chineseNumbers = ["一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9, "十": 10]
            limit = min(10, max(1, rawCount.flatMap { Int($0) ?? chineseNumbers[$0] } ?? 3))
            let asksForList = #"(?i)今天|今日|最新|榜单|热门|点赞|列出|有哪些|有什么|有啥|值得|\b(?:today|latest|trending|top|upvotes?|what\s+are)\b"#
            landingOnly = text.range(of: link, options: .regularExpression) != nil
                && dated.isEmpty && offsets.isEmpty && rawCount == nil
                && text.range(of: asksForList, options: .regularExpression) == nil
            // Keep the official listing route for conversational requests about the whole issue.
            // Any words left over still belong to a separate question, such as a topic or submission.
            let listingLanguage = #"""
                (?ix)
                告诉我|说说|请问|请|麻烦|帮我|帮忙|给我|看一下|一下|找|搜索|查询|查|看看|看下|列出|列一下|整理
                |推荐|介绍|讲讲|讲一下|聊聊|总结|概括|概述|想知道|想看|能不能|能否|可以
                |值得(?:一看|看|关注)的?|都有哪些|都有啥|有哪些|有什么|有没有|有啥|怎么样|怎样|如何|呢|吗|么|吧|呀|啊
                |是什么|是哪些|是哪几篇|是啥|都是|什么内容|内容|哪几篇|几篇|一些|有些|新出的|新的|新|更新了?|上新|发布了?|出了
                |(?:平台)?上|['’]s(?![a-z])
                |今天|今日|当前|最新|最近|近期|现在|最热门|热门|最热|热度|点赞数|点赞|排名|排序|按|官方|榜单|榜|文章|前|以及|的|是|和|给出
                |\b(?:please|tell|show|find|look\s+up|search|check|list|get|give|recommend|summari[sz]e|me|the|from|on|today(?:['’]s)?|todays|current|latest
                    |new|recent|any|most|popular|trending|ranked|by|upvotes?|papers?|of|for|and|is|are|what(?:['’]s)?|whats|(?:what|how)\s+are)\b
                """#
            let unranked = count.map { undated.replacingCharacters(in: $0.range, with: " ") } ?? undated
            let remaining = unranked
                .replacingOccurrences(of: organization, with: " ", options: .regularExpression)
                .replacingOccurrences(of: section, with: " ", options: .regularExpression)
                .replacingOccurrences(of: link, with: " ", options: .regularExpression)
                .replacingOccurrences(of: listingLanguage, with: " ", options: .regularExpression)
            guard !remaining.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains) else { return nil }
            english = question.unicodeScalars.contains(where: CharacterSet.letters.contains) && !PhoneWebSearch.containsHan(input)
            includesSummary = PublicSearchText.resultFields(in: input).map {
                input[$0].range(of: #"(?i)摘要|\bsummar(?:y|ies)\b"#, options: .regularExpression) != nil
            } ?? true
        }
    }

    static func contextualQuery(_ text: String, previous: String) -> String? {
        let normalized = PublicSearchText.canonicalizingResource(in: text, names: collectionNames)
        guard Request(text) == nil, Request(previous) != nil,
              normalized.range(of: #"(?i)每日\s*论文|\bdaily[\s-]+papers?\b"#, options: .regularExpression) != nil
        else { return nil }
        let query = "Hugging Face " + text
        return Request(query) == nil ? nil : query
    }

    private struct Entry: Decodable {
        let paper: Paper?
        let title: String?
        let summary: String?

        struct Paper: Decodable {
            let id: String
            let upvotes: Int?
            let submittedOnDailyAt: String?
            let aiSummary: String?

            enum CodingKeys: String, CodingKey {
                case id, upvotes, submittedOnDailyAt
                case aiSummary = "ai_summary"
            }
        }
    }

    static func fetch(_ url: URLComponents) async throws -> Data {
        try await PhoneWebSearch.download(url, timeout: url.host == mirrorHost ? 6 : 4, maximumBytes: 1_024 * 1_024)
    }

    static func answer(_ request: Request, download: Download = fetch) async throws -> Report {
        if request.invalidDate {
            return .init(text: request.english ? "Please specify one valid date for the Daily Papers issue."
                         : "请指定一个有效日期，以便查询当期每日论文。", failed: true)
        }
        if request.landingOnly {
            return .init(text: request.english ? "Official page: [Hugging Face Daily Papers](\(homepage))."
                         : "Hugging Face 的每日论文榜单在这里：[Hugging Face Daily Papers](\(homepage))。")
        }
        do {
            let issue: Issue?
            do {
                issue = try await papers(on: request.day, download: download)
            } catch let status as PhoneWebSearch.PublicHTTPStatus where status.code == 400 && request.period != .exact {
                // The date endpoint may reject a local day before the publisher opens its issue.
                // Confirm an earlier available issue through the official feed before reporting it.
                issue = nil
            }
            if let issue, !issue.entries.isEmpty { return await report(issue, on: request.day, requested: request) }
            if request.period != .exact, let day = try await latestAvailable(before: request.day, download: download) {
                let latest = try await papers(on: day, download: download)
                if !latest.entries.isEmpty {
                    if request.allowsLatestAvailable {
                        return await report(latest, on: day, requested: request, earlierIssueNote: issue == nil)
                    }
                    // Today's issue usually opens during the US day. Rather than only linking the latest
                    // issue, list it under a heading with its own date and a note that today's is not out.
                    if request.period == .today {
                        return await report(latest, on: day, requested: request)
                    }
                    let text = request.english
                        ? "No issue for \(request.day) could be confirmed from the feed. The latest available issue is [\(day)](\(homepage)/date/\(day))."
                        : "暂未查到 \(request.day) 的榜单。可读取的最近一期为 [\(day)](\(homepage)/date/\(day))。"
                    return .init(text: text + mirrorNote(latest.mirror, english: request.english), mirror: latest.mirror)
                }
            }
            try Task.checkCancellation()
            guard let issue else { throw PhoneWebSearch.PublicHTTPStatus(code: 400) }
            let source = issue.mirror == nil ? "Hugging Face" : "HF Mirror"
            let text = request.english
                ? "\(source) returned no Daily Papers for \(request.day). [Official Daily Papers](\(homepage))"
                : "\(source) 暂未返回 \(request.day) 的每日论文。[查看官方榜单](\(homepage))"
            return .init(text: text, mirror: issue.mirror)
        } catch {
            try Task.checkCancellation()
            let text = request.english
                ? "I couldn’t verify the Hugging Face Daily Papers list for \(request.day). [Open the official page](\(homepage)/date/\(request.day))"
                : "暂时无法核实 Hugging Face 的 \(request.day) 每日论文榜单。[打开官方页面](\(homepage)/date/\(request.day))"
            return .init(text: text, failed: true)
        }
    }

    private static func latestAvailable(before day: String, download: Download) async throws -> String? {
        // The unfiltered endpoint can include more than one issue. Verify its latest issue with a dated request.
        let recent = try await feed(.init(name: "limit", value: "25"), download: download)
        return recent.entries.compactMap { entry in
            entry.paper?.submittedOnDailyAt.flatMap { timestamp in
                let date = String(timestamp.prefix(10))
                guard date < day, date.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return nil }
                return date
            }
        }.max()
    }

    private struct Issue {
        let entries: [Entry]
        let mirror: String?
    }

    private static func feed(_ parameter: URLQueryItem, download: Download) async throws -> Issue {
        var url = URLComponents(string: "https://huggingface.co/api/daily_papers")!
        url.queryItems = [parameter]
        let read = try await PublicResourceRead.fetch(url, mirrorHost: mirrorHost, download: download)
        return .init(entries: try JSONDecoder().decode([Entry].self, from: read.data), mirror: read.mirror)
    }

    private static func papers(on day: String, download: Download) async throws -> Issue {
        let issue = try await feed(.init(name: "date", value: day), download: download)
        var seen = Set<String>()
        let verified = issue.entries.filter { entry in
            guard let paper = entry.paper, let title = entry.title, !title.isEmpty,
                  paper.submittedOnDailyAt.map({ String($0.prefix(10)) }) == day,
                  paper.id.range(of: #"^\d{4}\.\d{4,5}(?:v\d+)?$"#, options: .regularExpression) != nil
            else { return false }
            return seen.insert(paper.id).inserted
        }
        guard issue.entries.isEmpty || !verified.isEmpty else { throw NativeWebSearchError.noVerifiedSourcesForDay(day) }
        return .init(entries: verified.sorted { ($0.paper?.upvotes ?? 0) > ($1.paper?.upvotes ?? 0) }, mirror: issue.mirror)
    }

    private static func report(_ issue: Issue, on day: String, requested: Request,
                               earlierIssueNote: Bool = false) async -> Report {
        let entries = issue.entries.prefix(requested.limit)
        let fallback = day != requested.day
            ? (requested.english
                ? (earlierIssueNote ? "The latest available issue is below.\n\n"
                                    : "No papers were returned for \(requested.day). The latest available issue is below.\n\n")
                : (earlierIssueNote ? "以下是可读取的最近一期。\n\n"
                                    : "\(requested.day) 暂未列出论文。以下是最近一期。\n\n")) : ""
        let heading = requested.english ? "**Hugging Face Daily Papers · \(day)** (by upvotes)"
                                        : "**Hugging Face 每日论文 · \(day)**（按点赞数排序）"
        let sources = entries.compactMap { entry -> NativeWebSearchEvidence.Source? in
            guard let paper = entry.paper, let title = entry.title else { return nil }
            return .init(title: title, url: "\(homepage)/\(paper.id)",
                         excerpt: paper.aiSummary ?? entry.summary ?? "", publishedDay: day)
        }
        await WebsiteTrafficCapture.current?.sources(sources)
        let rows = entries.enumerated().compactMap { index, entry -> String? in
            guard let paper = entry.paper, let title = entry.title else { return nil }
            let votes = requested.english ? "\(paper.upvotes ?? 0) upvotes" : "\(paper.upvotes ?? 0) 赞"
            let summary = paper.aiSummary.flatMap { $0.isEmpty ? nil : $0 } ?? entry.summary ?? ""
            let excerpt = cleanLine(summary, limit: 235)
            let label = requested.english ? "Summary" : "英文摘要"
            let description = requested.includesSummary && !excerpt.isEmpty ? "\n   \(label) · \(excerpt)" : ""
            return "\(index + 1). [\(cleanLine(title, limit: 180))](\(homepage)/\(paper.id)) · \(votes)\(description)"
        }
        let source = requested.english ? "Full official list" : "官方完整榜单"
        let officialLink = "[\(source)](\(homepage)/date/\(day))"
        let mirrorLink = issue.mirror.map { host in
            let label = requested.english ? "Full list on HF Mirror" : "镜像完整榜单"
            return " · [\(label)](https://\(host)/papers/date/\(day))"
        } ?? ""
        let text = fallback + heading + mirrorNote(issue.mirror, english: requested.english) + "\n\n"
            + rows.joined(separator: "\n\n") + "\n\n" + officialLink + mirrorLink
        return .init(text: text, mirror: issue.mirror)
    }

    private static func mirrorNote(_ host: String?, english: Bool) -> String {
        guard host != nil else { return "" }
        return english ? "\n\nRead via HF Mirror. Upvote counts may lag the live site."
            : "\n\n数据来自 HF Mirror。点赞数可能滞后于官网。"
    }

    private static func cleanLine(_ raw: String, limit: Int) -> String {
        let line = HTMLUtil.searchSnippetText(raw).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let clipped = line.count > limit ? String(line.prefix(limit - 1)) + "…" : line
        return clipped.replacingOccurrences(of: "[", with: "［").replacingOccurrences(of: "]", with: "］")
            .replacingOccurrences(of: "<", with: "‹").replacingOccurrences(of: ">", with: "›")
    }
}
