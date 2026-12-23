// SPDX-License-Identifier: MIT

import Foundation
import LLMCore
import NaturalLanguage

extension PhoneWebSearch {
    static func needsDetailedAnswer(_ question: String) -> Bool {
        question.range(of: #"(?i)各(?:个)?(?:地级)?市|各地|全省|逐一|每个|分别|完整|全面|详细|对比|区别|利弊|原因|为什么|如何.*(?:以及|和)|以及|\b(?:compare|contrast|each|every|comprehensive|in detail|why|pros and cons|step by step|versus|vs)\b"#,
                       options: .regularExpression) != nil
            || question.filter { "？?；;".contains($0) }.count > 1
    }

    static let continuationGuide = "Finish the cut-off answer in the same language. Start exactly where it stops without repeating earlier text. Cover remaining requested items only using the same source records and citation ranks. End when the answer is complete."

    static func keywordAnswerGuide(for question: String, detailed: Bool) -> String {
        let wantsEnglish = question.range(of: #"(?i)(?:用|使用|以)(?:英文|英语)(?:回答|回复|作答)|(?:回答|回复|作答)(?:请用|用|使用)(?:英文|英语)|\b(?:answer|respond|reply)\s+in\s+english\b"#,
                                          options: .regularExpression) != nil
        let wantsChinese = question.range(of: #"(?i)\b(?:answer|respond|reply)\s+in\s+(?:simplified\s+)?chinese\b"#,
                                          options: .regularExpression) != nil
        if wantsChinese || (containsHan(question) && !wantsEnglish) {
            let format = detailed ? "按用户要求逐项作答，需要时使用列表或表格。"
                : "先直接回答问题，再给必要的细节。定义或单项事实用一两句说明。"
            return "请用简体中文回答，即使来源是其他语言。专有名词可保留原文。" + format
                + "只写用户询问的内容。仅使用来源正文支持的事实，优先采用当事机构或作者的一手资料。每项事实注明对应来源编号，例如 [1]。"
                + "用户说找、查或搜时，直接给出查到的具体条目、事实或数值及其日期。除非用户问步骤，请勿用定义、工具介绍或获取方式代替结果。"
                + "不要用相似页面解释另一个功能。来源不足时说明哪部分未核实，不要据此断言功能不存在。区分发布日期、事实适用日期和地点的本地时间。"
        }
        let format = detailed
            ? "Answer each requested item directly. Use a list or table only when it helps. "
            : "Give the direct answer first, then necessary details. For a definition or single fact, use one or two sentences. "
        let language = wantsEnglish ? "Answer in English. " : "Answer in the user's language. "
        return language + format + "Use only facts supported by source text. Prefer first-party records and cite each fact by source rank, like [1]. " +
            "When asked to find something, return the actual verified items, facts or values. Give instructions only when the user asks how. " +
            "Do not substitute a similarly named feature for the one asked about. Missing coverage is not evidence that it does not exist. Distinguish publication dates, effective dates and local time. Report only relevant gaps."
    }

    static func handsSearchBackToUser(_ answer: String, question: String) -> Bool {
        guard question.range(of: #"(?i)怎么|如何|获取方式|步骤|教程|\b(?:how to|how do I|steps|tutorial)\b"#,
                             options: .regularExpression) == nil else { return false }
        let handoff = #"(?i)(?:建议|请)(?:你|您)?(?:自行|自己)(?:搜索|查询|查看|访问)|(?:具体|完整)的?.{0,20}(?:需要|需)(?:直接|自行|自己)?(?:访问|查询|搜索)|\b(?:you (?:need|will need) to (?:visit|look up|search)|you can search for it yourself)\b"#
        let missing = #"(?i)没有(?:找到|包含|列出)|未能(?:找到|核实|取得)|并非.{0,25}(?:本身|列表|结果)|(?:无法|不能)(?:获取|核实|给出)|\b(?:could(?:n't| not) (?:find|verify)|does not (?:include|list))\b"#
        return answer.range(of: handoff, options: .regularExpression) != nil
            && answer.range(of: missing, options: .regularExpression) != nil
    }

    static func research(_ query: String) async throws -> NativeWebSearchEvidence {
        guard NativeBrowserIntent.permitsPublicLookup(query) else { throw NativeWebSearchError.invalidQuery }
        if let primary = await organizationEvidence(query) { return primary }
        if let repository = await gitHubRepositoryEvidence(query) { return repository }
        try Task.checkCancellation()
        // Researchers and code projects: scholarly and repository records lead, the web search follows.
        guard scholarQuery(query) != nil || projectName(query) != nil else {
            return try await research(query, search: { try await combinedSearch($0) }, read: { await publicPageExcerpt($0) })
        }
        async let scholar = scholarEvidence(query)
        async let project = projectEvidence(query)
        async let general: Result<NativeWebSearchEvidence, Error> = {
            do { return .success(try await research(query, search: { try await combinedSearch($0) },
                                                    read: { await publicPageExcerpt($0) })) }
            catch { return .failure(error) }
        }()
        let records = await [project, scholar].compactMap { $0 }
        let web = await general
        try Task.checkCancellation()
        guard !records.isEmpty else { return try web.get() }
        var seen = Set<String>()
        var sources: [NativeWebSearchEvidence.Source] = []
        for source in records.flatMap(\.sources) + ((try? web.get())?.sources ?? []) where seen.insert(source.url).inserted {
            sources.append(source)
        }
        let providers = (records.map(\.provider) + [(try? web.get())?.provider].compactMap { $0 })
            .flatMap { $0.components(separatedBy: " / ") }
        var ordered: [String] = []
        for provider in providers where !ordered.contains(provider) { ordered.append(provider) }
        return .init(provider: ordered.joined(separator: " / "), sources: sources)
    }

    static func gitHubRepositoryName(_ query: String) -> String? {
        let pattern = #"(?i)^\s*(?:查一下\s*|看看\s*)?GitHub\s*(?:上\s*|上的\s*)?([a-z0-9_.-]{1,100}(?:/[a-z0-9_.-]{1,100})?)\s*(?:项目|仓库)?\s*(?:是做什么的|是做什么|是什么|有啥用|有什么用|是干嘛的|干嘛的)?\s*[？?。！!]*\s*$"#
        let range = NSRange(query.startIndex..., in: query)
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let result = expression.firstMatch(in: query, range: range),
              let name = Range(result.range(at: 1), in: query) else { return nil }
        return String(query[name])
    }

    private static func gitHubRepositoryEvidence(_ query: String) async -> NativeWebSearchEvidence? {
        struct Search: Decodable {
            struct Repository: Decodable { let name: String; let full_name: String; let description: String? }
            let items: [Repository]
        }
        guard let name = gitHubRepositoryName(query),
              var url = URLComponents(string: "https://api.github.com/search/repositories") else { return nil }
        url.queryItems = [.init(name: "q", value: name + " in:name"), .init(name: "sort", value: "stars"),
                          .init(name: "order", value: "desc"), .init(name: "per_page", value: "8")]
        guard let data = try? await download(url, timeout: 6, maximumBytes: 128 * 1024),
              let results = try? JSONDecoder().decode(Search.self, from: data) else { return nil }
        guard let repository = results.items.first(where: { row in
            let candidate = name.contains("/") ? row.full_name : row.name
            return candidate.caseInsensitiveCompare(name) == .orderedSame
                && row.full_name.range(of: #"^[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+$"#, options: .regularExpression) != nil
        }), let description = repository.description, !description.isEmpty else { return nil }
        let source = NativeWebSearchEvidence.Source(title: repository.full_name,
            url: "https://github.com/" + repository.full_name, excerpt: description)
        return .init(provider: "GitHub", sources: [source])
    }

    private static func combinedSearch(_ query: String) async throws -> NativeWebSearchEvidence {
        if marketOverview(query) || newsDays(in: query) != nil { return try await search(query) }
        let engines: [SearchEngine] = containsHan(query) ? [.bing, .yahoo] : [.duckduckgo, .yahoo, .bing]
        let batches = await withTaskGroup(of: (Int, NativeWebSearchEvidence?).self) { group in
            group.addTask { (0, try? await search(query)) }
            for (index, engine) in engines.enumerated() {
                group.addTask { (index + 1, await searchPublicEngine(engine, query: query)) }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(9))
                return (-1, nil)
            }
            var pending = engines.count + 1
            var evidence: [(Int, NativeWebSearchEvidence)] = []
            for await (index, result) in group {
                guard index >= 0 else { break }
                if let result { evidence.append((index, result)) }
                pending -= 1
                if pending == 0 { break }
            }
            group.cancelAll()
            return evidence.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
        try Task.checkCancellation()
        guard !batches.isEmpty else { throw NativeWebSearchError.noSources }
        return mergeResearch(batches)
    }

    public static func publicSearchQuery(_ text: String) -> String? {
        guard let query = NativeWebSearchEvidence.confirmedQuery(text),
              NativeBrowserIntent.permitsPublicLookup(query) else { return nil }
        return query
    }

    public static func singleSearchURL(_ engine: SearchEngine, query: String, bingChina: Bool) -> URLComponents? {
        guard NativeBrowserIntent.permitsPublicLookup(query),
              let target = WebSearchTool.endpoint(engine: engine, query: ""),
              var url = URLComponents(url: target, resolvingAgainstBaseURL: false),
              var parameters = url.queryItems,
              let index = parameters.firstIndex(where: { $0.value == "" }) else { return nil }
        if engine == .bing, bingChina { url.host = "cn.bing.com" }
        parameters[index].value = query
        url.queryItems = parameters
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return url
    }

    private static func searchPublicEngine(_ engine: SearchEngine, query: String) async -> NativeWebSearchEvidence? {
        guard let url = singleSearchURL(engine, query: query, bingChina: containsHan(query)),
              let data = try? await download(url, timeout: 6, maximumBytes: 768 * 1_024, userAgent: WebSearchTool.userAgent),
              let html = String(data: data, encoding: .utf8) else { return nil }
        let provider = switch engine {
        case .bing: "Bing"
        case .duckduckgo: "DuckDuckGo"
        case .yahoo: "Yahoo"
        default: engine.rawValue
        }
        let candidates = WebSearchTool.parse(engine: engine, html: html).prefix(10).compactMap { hit -> NativeWebSearchEvidence.Source? in
            guard let url = NativeWebSearchEvidence.publicWebURL(hit.url), url.hasPrefix("https:") else { return nil }
            return .init(title: hit.title, url: url, excerpt: hit.snippet)
        }
        return try? relevant(bingResult: .init(provider: provider, sources: candidates), query: query)
    }

    static func research(
        _ query: String,
        search: @escaping @Sendable (String) async throws -> NativeWebSearchEvidence,
        read: @escaping @Sendable (URL) async -> String?,
        now: Date = .now, calendar: Calendar = .autoupdatingCurrent
    ) async throws -> NativeWebSearchEvidence {
        let detailed = needsDetailedAnswer(query)
        let specialized = marketOverview(query) || newsDays(in: query, now: now, calendar: calendar) != nil
        let day = specialized ? nil : requestedResearchDay(query, now: now, calendar: calendar)
        let subject = !specialized && day == nil ? definitionSubject(query) : nil
        let refinements: [String]
        if specialized {
            refinements = []
        } else if let day, let dated = datedQuery(query, day: day) {
            refinements = [dated]
        } else {
            refinements = detailed || subject != nil ? expandedQueries(query) : []
        }
        let evidence: NativeWebSearchEvidence
        var retriedInitialSearch = false
        if refinements.isEmpty {
            do {
                evidence = try await search(subject ?? query)
            } catch {
                try Task.checkCancellation()
                guard !specialized, let retry = expandedQueries(query).first else { throw error }
                retriedInitialSearch = true
                evidence = try await search(retry)
            }
        } else {
            let candidates = [subject ?? query] + refinements
            let batches = await withTaskGroup(of: (Int, NativeWebSearchEvidence?).self) { group in
                for (index, term) in candidates.enumerated() {
                    group.addTask { (index, try? await search(term)) }
                }
                var batch: [(Int, NativeWebSearchEvidence)] = []
                for await (index, value) in group {
                    if let value { batch.append((index, value)) }
                }
                return batch.sorted { $0.0 < $1.0 }.map { $0.1 }
            }
            try Task.checkCancellation()
            guard !batches.isEmpty else { throw NativeWebSearchError.noSources }
            evidence = mergeResearch(batches)
        }
        try Task.checkCancellation()
        if marketOverview(query) { return evidence }

        let candidates = specialized ? evidence.sources : rankTopicSources(evidence.sources, for: query)
        var sources = await enrichResearch(candidates, query: query, day: day, detailed: detailed,
                                           verifyPages: !specialized, read: read)
        sources = filterExactPhrases(sources, for: query)
        try Task.checkCancellation()
        if let subject, !containsHan(subject) {
            let name = definitionTerms(subject)
            let exactPages = sources.filter {
                $0.basis == .sourcePage && definitionTerms($0.title) == name && hasSubstantiveExcerpt($0)
            }
            if !exactPages.isEmpty {
                return try usableResearch(provider: evidence.provider, sources: exactPages, day: nil)
            }
        }
        if !specialized, day == nil, refinements.isEmpty, !retriedInitialSearch, !sources.contains(where: { $0.basis == .sourcePage }),
           let retry = expandedQueries(query).first, let more = try? await search(retry) {
            let known = Set(sources.map(\.url))
            let fresh = more.sources.filter { !known.contains($0.url) }
            sources += await enrichResearch(rankTopicSources(fresh, for: query), query: query,
                                            day: nil, detailed: true, verifyPages: true, read: read)
            try Task.checkCancellation()
            return try usableResearch(provider: mergeResearch([evidence, more]).provider,
                                      sources: rankTopicSources(filterExactPhrases(sources, for: query), for: query), day: nil)
        }
        if day != nil { sources = sources.filter { supportsDatedTopic($0, for: query) } }
        return try usableResearch(provider: evidence.provider,
                                  sources: specialized ? sources : rankTopicSources(sources, for: query), day: day)
    }

    private static func topicTerms(_ value: String) -> Set<String> {
        let stop: Set<String> = ["the", "for", "and", "about", "today", "latest", "find", "please", "show", "search",
                                 "what", "how", "does", "is", "are", "with", "from", "official", "page",
                                 "什么", "哪些", "怎么", "帮我", "最新", "今天", "如何", "一下", "查询", "搜索", "官网"]
        let separated = value.replacingOccurrences(of: #"(?<=[a-zA-Z0-9])(?=\p{Han})|(?<=\p{Han})(?=[a-zA-Z0-9])"#,
                                                  with: " ", options: .regularExpression)
        let words = separated.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let tokens = words.flatMap { word -> [String] in
            guard containsHan(word), word.count > 1 else { return [word] }
            return [word] + zip(word, word.dropFirst()).map { String([$0, $1]) }
        }
        return Set(tokens).subtracting(stop)
    }

    static func definitionSubject(_ query: String) -> String? {
        guard !needsDetailedAnswer(query) else { return nil }
        let question = query.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "?？。.!！")))
        let patterns = [
            #"(?i)^(?:what (?:is|are)|define)\s+(?:the\s+)?(.+)$"#,
            #"^(?:请问\s*|解释一下\s*)?(.+?)\s*(?:是什么|是指什么|是做什么的|是干什么的)$"#,
        ]
        for pattern in patterns {
            guard let match = try? Regex(pattern).firstMatch(in: question),
                  let subject = match.output[1].substring else { continue }
            let words = subject.replacingOccurrences(of: #"(?<=[a-zA-Z0-9])\s*的\s*(?=[a-zA-Z0-9])"#,
                                                      with: " ", options: .regularExpression)
            guard !words.contains(where: { "，,。；;！？?".contains($0) }),
                  let cleaned = NativeWebSearchEvidence.confirmedQuery(words),
                  NativeBrowserIntent.permitsPublicLookup(cleaned) else { return nil }
            return cleaned
        }
        return nil
    }

    private static func supportsDatedTopic(_ source: NativeWebSearchEvidence.Source, for query: String) -> Bool {
        func words(_ text: String) -> Set<String> {
            let tokenizer = NLTokenizer(unit: .word)
            tokenizer.string = text
            if containsHan(text) { tokenizer.setLanguage(.simplifiedChinese) }
            return Set(tokenizer.tokens(for: text.startIndex..<text.endIndex).compactMap { range in
                let word = text[range]
                guard word.count > 1, word.contains(where: \.isLetter) else { return nil }
                return word.lowercased()
            })
        }
        let subject = query.replacingOccurrences(
            of: #"(?i)今天|今日|昨天|昨日|每日|每周|每月|最新|\b(?:today|yesterday|daily|weekly|monthly|latest)(?:'s)?\b"#,
            with: " ", options: .regularExpression
        )
        let terms = words(subject).subtracting(["请问", "什么", "哪些", "查询", "搜索", "about", "the", "please", "search", "find"])
        guard !terms.isEmpty else { return false }
        let headlineTerms = terms.intersection(words(source.title))
        return !headlineTerms.isDisjoint(with: words(source.excerpt))
    }

    static func rankTopicSources(_ sources: [NativeWebSearchEvidence.Source], for query: String) -> [NativeWebSearchEvidence.Source] {
        // Structured records keep their order ahead of everything the keyword ranking sorts.
        let records = sources.filter { $0.basis == .record }
        let sources = sources.filter { $0.basis != .record }
        let queryTerms = topicTerms(query)
        guard !queryTerms.isEmpty, sources.count > 1 else { return records + sources }
        let subjectWords = (definitionSubject(query) ?? query).lowercased().split { !$0.isASCII || !$0.isLetter }
        let domainTerms = queryTerms.union(zip(subjectWords, subjectWords.dropFirst()).map { String($0.0) + String($0.1) })
        let scores = sources.enumerated().map { index, row -> (Int, Int, NativeWebSearchEvidence.Source) in
            let titleTerms = topicTerms(HTMLUtil.searchSnippetText(row.title))
            // A hostname match alone is weak. Reward it only alongside subject coverage in the title.
            let titleScore = queryTerms.intersection(titleTerms).count
            let host = URL(string: row.url)?.host ?? ""
            let hostLabels = host.lowercased().split(separator: ".").dropLast().filter { $0.count > 2 }.map(String.init)
            let hostScore = titleScore > 0 && !domainTerms.isDisjoint(with: hostLabels) ? 4 : 0
            let passageScore = row.basis == .sourcePage ? queryTerms.intersection(topicTerms(row.excerpt)).count : 0
            return (index, titleScore * 2 + hostScore + passageScore, row)
        }
        return records + scores.sorted {
            if ($0.2.basis == .sourcePage) != ($1.2.basis == .sourcePage) { return $0.2.basis == .sourcePage }
            return $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1
        }.map { $0.2 }
    }

    static func isTopicSite(_ source: NativeWebSearchEvidence.Source, for query: String) -> Bool {
        guard let host = URL(string: source.url)?.host else { return false }
        let terms = topicTerms(query).filter { $0.count >= 3 }
        return !terms.isDisjoint(with: topicTerms(host)) && !terms.isDisjoint(with: topicTerms(source.title))
    }

    static func filterExactPhrases(_ sources: [NativeWebSearchEvidence.Source], for query: String) -> [NativeWebSearchEvidence.Source] {
        let pattern = #/["“「]([^"”」]+)["”」]/#
        let phrases = query.matches(of: pattern).prefix(3).map { normalizedPhrase(String($0.output.1)) }.filter { $0.count >= 3 }
        guard !phrases.isEmpty else { return sources }
        return sources.filter { source in
            let sourceText = normalizedPhrase([source.title, source.excerpt].joined(separator: "\n"))
            return phrases.allSatisfy { sourceText.contains($0) }
        }
    }

    private static func normalizedPhrase(_ text: String) -> String {
        HTMLUtil.searchSnippetText(text).lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    static func relevantPassage(_ body: String, query: String) -> String? {
        if query.hasSuffix(" 地址 交通") {
            let location = #"地[ 　]*址\s*[:：]|(?:地铁|公交)(?:\s*\d|[^。]{0,25}(?:号线|下车|车站|站[，、。]))|乘[车坐][^。]{0,32}(?:号线|下车)"#
            let directions = body.split(whereSeparator: \.isNewline).filter {
                $0.range(of: location, options: .regularExpression) != nil
            }
            guard !directions.isEmpty else { return nil }
            return String(directions.prefix(5).joined(separator: " ").prefix(1_200))
        }
        let subject = definitionSubject(query)
        let namedDefinition = subject.map { !containsHan($0) } ?? false
        let terms = namedDefinition ? definitionTerms(subject ?? query) : topicTerms(subject ?? query)
        let rows = body.split(whereSeparator: \.isNewline).map(String.init).filter { $0.count >= 32 }
        let minimumMatches = namedDefinition ? max(1, terms.count) : subject == nil ? 1 : min(3, max(1, terms.count))
        let passages = rows.enumerated().map { index, line in
            let lineTerms = namedDefinition ? definitionTerms(line) : topicTerms(line)
            return (index: index, matches: terms.intersection(lineTerms).count, line: line)
        }.filter { $0.matches >= minimumMatches }
        guard let best = passages.max(by: {
            $0.matches == $1.matches ? $0.index > $1.index : $0.matches < $1.matches
        }) else { return nil }
        return String(best.line.prefix(1_200))
    }

    private static func definitionTerms(_ text: String) -> Set<String> {
        Set(topicTerms(text).map { term in
            guard term.count > 3, term.hasSuffix("s"),
                  !["ss", "is", "us", "ews", "ics"].contains(where: term.hasSuffix) else { return term }
            return String(term.dropLast())
        })
    }

    static func mergeResearch(_ batches: [NativeWebSearchEvidence]) -> NativeWebSearchEvidence {
        var rows = [NativeWebSearchEvidence.Source]()
        var seen = Set<String>()
        for index in 0..<(batches.map { $0.sources.count }.max() ?? 0) {
            for batch in batches where batch.sources.indices.contains(index) {
                let source = batch.sources[index]
                if seen.insert(source.url).inserted { rows.append(source) }
            }
        }
        let providers = Set(batches.flatMap { $0.provider.components(separatedBy: " / ") })
        return .init(provider: providers.sorted().joined(separator: " / "), sources: rows)
    }

    private static func enrichResearch(
        _ sources: [NativeWebSearchEvidence.Source], query: String, day: String?, detailed: Bool, verifyPages: Bool,
        read: @escaping @Sendable (URL) async -> String?
    ) async -> [NativeWebSearchEvidence.Source] {
        // Titles and undated snippets are leads. Inspect the underlying page when evidence
        // density is low, explicitly dated coverage is needed, or the question has multiple parts.
        let candidates = Array(sources.prefix(10))
        let selected = candidates.indices.filter { verifyPages || detailed || day != nil || !hasSubstantiveExcerpt(candidates[$0]) }
            .prefix(verifyPages || detailed || day != nil ? 5 : 3)
        let excerpts = await withTaskGroup(of: (Int, String?).self, returning: [Int: String].self) { group in
            var requestedURLs = Set<String>()
            for index in selected {
                guard requestedURLs.insert(candidates[index].url).inserted,
                      let url = URL(string: candidates[index].url), url.scheme == "https",
                      url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { continue }
                group.addTask { (index, await read(url)) }
            }
            var found: [Int: String] = [:]
            for await (index, text) in group {
                if let text, text.count >= 32 { found[index] = text }
            }
            return found
        }
        return candidates.enumerated().map { index, source -> NativeWebSearchEvidence.Source in
            if let body = excerpts[index] {
                if let excerpt = day.flatMap({ datedExcerpt(body, day: $0) }) ?? relevantPassage(body, query: query) {
                    return .init(title: source.title, url: source.url, excerpt: excerpt,
                                 publishedDay: verifyPages ? nil : source.publishedDay, basis: .sourcePage)
                }
            }
            guard verifyPages else { return source }
            return .init(title: source.title, url: source.url, excerpt: source.excerpt,
                         publishedDay: source.publishedDay, basis: .searchIndex)
        }
    }

    private static func usableResearch(provider: String, sources: [NativeWebSearchEvidence.Source],
                                       day: String?) throws -> NativeWebSearchEvidence {
        let usable = sources.filter { source in
            guard let day else {
                return hasSubstantiveExcerpt(source) || (source.basis == .searchIndex && !source.title.isEmpty)
            }
            guard source.basis == .sourcePage, hasSubstantiveExcerpt(source) else { return false }
            return datedExcerpt(source.excerpt, day: day) != nil
        }
        if !usable.isEmpty {
            var hostCounts: [String: Int] = [:]
            var varied: [NativeWebSearchEvidence.Source] = []
            var additional: [NativeWebSearchEvidence.Source] = []
            for source in usable {
                let host = URL(string: source.url)?.host?.lowercased() ?? ""
                let key = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
                hostCounts[key, default: 0] += 1
                if hostCounts[key, default: 0] <= 2 { varied.append(source) }
                else { additional.append(source) }
            }
            let ordered = varied + additional
            return .init(provider: provider, sources: ordered.filter { $0.basis != .searchIndex }
                         + ordered.filter { $0.basis == .searchIndex })
        }
        if let day { throw NativeWebSearchError.noVerifiedSourcesForDay(day) }
        throw NativeWebSearchError.noSources
    }

    static func requestedResearchDay(_ query: String, now: Date, calendar: Calendar) -> String? {
        // Apply a strict day only to questions about facts or events explicitly tied to it.
        // Requests such as "today, look up how Swift works" are not date-limited.
        guard query.range(of: #"(?i)天气|气温|预报|比分|赛果|收盘|开盘|行情|价格|股价|汇率|发布|公告|新闻|事件|更新|地震|航班|日报|周报|月报|排名|榜单|(?:每日|每周|每月)\s*(?:论文|简报|报告|公报)|(?:降雨|降雪|发射|比赛).*(?:结果|了吗)|\b(?:weather|temperature|forecast|score|result|closing|opening|price|rate|ranking|ranked|leaderboard|announc\w+|launch\w+|released?|news|earthquake|flight)\b|\b(?:daily|weekly|monthly)\s+(?:papers?|briefs?|bulletins?|reports?)\b"#,
                          options: .regularExpression) != nil else { return nil }
        // For named-place forecasts "today" belongs to that place. The structured forecast
        // handles it. If no location or local date can be verified, a generic date would be wrong.
        if localWeatherRequest(query) != nil { return nil }
        if let explicit = PublicSearchDate.explicitDays(in: query).first {
            return explicit.isoDay(defaultYear: calendar.component(.year, from: now))
        }
        let offsets = PublicSearchDate.relativeOffsets(in: query)
        guard offsets.count == 1, let offset = offsets.first, offset <= 0 else { return nil }
        return PublicSearchDate.localDay(now, offset: offset, calendar: calendar)
    }

    private static func datedQuery(_ query: String, day: String) -> String? {
        let neutral = query.replacingOccurrences(of: PublicSearchDate.relativePattern + "|" + PublicSearchDate.explicitPattern,
                                                  with: "", options: .regularExpression)
        let candidate = neutral.trimmingCharacters(in: .whitespacesAndNewlines)
        let dated = NativeWebSearchEvidence.confirmedQuery(candidate + " " + day)
        return dated == NativeWebSearchEvidence.confirmedQuery(query) ? nil : dated
    }

    private static func datedExcerpt(_ body: String, day: String) -> String? {
        let numerical = day.split(separator: "-").compactMap { Int($0) }
        guard numerical.count == 3 else { return nil }
        let (year, month, date) = (numerical[0], numerical[1], numerical[2])
        let variants = #"(?<!\d)(?:"# + String(year) + #"[-/.]0?"# + String(month) + #"[-/.]0?"#
            + String(date) + "|" + String(year) + #"\s*年\s*0?"# + String(month) + #"\s*月\s*0?"#
            + String(date) + #"\s*[日号])(?!\d)"#
        guard let dateRange = body.range(of: variants, options: .regularExpression) else { return nil }
        let start = body.index(dateRange.lowerBound, offsetBy: -95, limitedBy: body.startIndex) ?? body.startIndex
        return String(body[start...].prefix(850))
    }

    static func expandedQueries(_ query: String) -> [String] {
        let clauses = query.components(separatedBy: CharacterSet(charactersIn: "？?；;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { $0.count >= 8 }
        let subject = definitionSubject(query)
        let suffix = containsHan(subject ?? query) ? " 官方 详细资料"
            : subject == nil ? " detailed primary sources" : " official documentation"
        let candidates: [String]
        if clauses.count > 1 {
            candidates = clauses.dropFirst().prefix(2).map { $0 + suffix }
        } else if let match = try? Regex(#"^\s*([^？?，,；;]{2,32}?)\s*(?:和|与|及|\band\b|\bversus\b)\s*([^？?，,；;]{2,32}?)(?:的|\s+)\s*(职责|区别|定义|价格|功能|参数|历史|requirements|roles|responsibilities|costs|features)(?:分别|各自|是什么|是怎样|有哪些|有何|\s|[？?。.]|$)"#)
                    .firstMatch(in: query),
                  let left = match.output[1].substring, let right = match.output[2].substring,
                  let aspect = match.output[3].substring {
            candidates = [left, right].map { "\($0.trimmingCharacters(in: .whitespaces)) \(aspect)\(suffix)" }
        } else {
            candidates = [(subject ?? query) + suffix]
        }
        return candidates.compactMap { candidate in
            guard let alternate = NativeWebSearchEvidence.confirmedQuery(candidate),
                  NativeBrowserIntent.isPublicSearchRequest("联网搜索 " + alternate) else { return nil }
            return alternate
        }
    }

    private static func hasSubstantiveExcerpt(_ source: NativeWebSearchEvidence.Source) -> Bool {
        let text = HTMLUtil.searchSnippetText(source.excerpt).trimmingCharacters(in: .whitespacesAndNewlines)
        let title = HTMLUtil.searchSnippetText(source.title).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count >= (containsHan(text) ? 16 : 38) && text != title
            && text.range(of: #"(?i)^(?:查看详情|点击查看|暂无摘要|read more|more details|access denied|just a moment)[\s。.…]*$"#,
                          options: .regularExpression) == nil
    }

    static func organizationSubjects(_ query: String) -> [String] {
        guard let match = try? Regex(#"^\s*([A-Z][A-Z0-9]{2,9})(?:\s*(?:与|和|及|and)\s*([A-Z][A-Z0-9]{2,9}))?\s*的?\s*(?:职责|职能|作用|roles|responsibilities)(?:分别|各自)?(?:是什么|有哪些|是怎样的?|有何)?[？?。.!\s]*$"#)
                .firstMatch(in: query),
              let lead = match.output[1].substring else { return [] }
        let second = match.output[2].substring.map(String.init)
        return [String(lead)] + (second.map { [$0] } ?? [])
    }

    private static func organizationEvidence(_ query: String) async -> NativeWebSearchEvidence? {
        let validatedPages = [
            "IANA": "https://www.iana.org/about",
            "ICANN": "https://www.icann.org/resources/pages/what-2012-02-25-en"
        ]
        let subjects = organizationSubjects(query)
        guard !subjects.isEmpty, subjects.allSatisfy({ validatedPages[$0] != nil }) else { return nil }
        return await withTaskGroup(of: (Int, NativeWebSearchEvidence.Source?).self) { group in
            for (index, name) in subjects.enumerated() {
                group.addTask {
                    guard let address = validatedPages[name], let url = URL(string: address), let host = url.host,
                          let content = await publicPageExcerpt(url, expectedHost: host),
                          let excerpt = organizationExcerpt(content, subject: name) else { return (index, nil) }
                    return (index, .init(title: "\(name) · About", url: address, excerpt: excerpt))
                }
            }
            var sources: [(Int, NativeWebSearchEvidence.Source)] = []
            for await (index, source) in group {
                if let source { sources.append((index, source)) }
            }
            guard sources.count == subjects.count, !Task.isCancelled else { return nil }
            return .init(provider: "Organization websites", sources: sources.sorted { $0.0 < $1.0 }.map { $0.1 })
        }
    }

    static func organizationExcerpt(_ text: String, subject: String) -> String? {
        let escaped = NSRegularExpression.escapedPattern(for: subject)
        guard text.range(of: #"(?i)\b"# + escaped + #"\b"#, options: .regularExpression) != nil else { return nil }
        let rows = text.split(whereSeparator: \.isNewline).compactMap { line -> (Bool, String)? in
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.count >= 68,
                  text.range(of: #"(?i)\b(?:responsibilit\w+|coordinat\w+|maintain\w*|allocat\w+|manag\w+|mission|oversee\w*|administ\w+|operate\w*|steward\w*)\b"#,
                             options: .regularExpression) != nil else { return nil }
            return (text.range(of: #"(?i)\b"# + escaped + #"\b"#, options: .regularExpression) != nil, text)
        }
        guard rows.contains(where: { $0.0 }) else { return nil }
        let ordered = rows.filter { $0.0 } + rows.filter { !$0.0 }
        return String(ordered.prefix(4).map { $0.1 }.joined(separator: " ").prefix(1_100))
    }

    private static func publicPageExcerpt(_ url: URL, expectedHost: String? = nil) async -> String? {
        let capture = await WebsiteTrafficCapture.current
        if expectedHost == nil {
            guard let page = try? await WebScraperTool.readSystemBrowserPage(url, maxTextCharacters: 12_000),
                  !page.title.isEmpty || !page.text.isEmpty,
                  page.title.range(of: #"(?i)^(?:百度安全验证|just a moment|access denied|verify you are human)"#,
                                   options: .regularExpression) == nil else { return nil }
            await capture?.request(url)
            await capture?.response(from: page.url)
            return page.text
        }
        // The shared reader checks DNS and redirect destinations and bounds the response size.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 8
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let scraper = WebScraperTool(session: session, maxBytes: 512 * 1_024,
                                     maxOutputChars: expectedHost == nil ? 5_000 : 30_000)
        guard let page = try? await scraper.fetchPage(url: url) else { return nil }
        await capture?.request(url)
        await capture?.response(from: page.finalURL ?? url, status: page.statusCode)
        guard page.statusCode == 200 else { return nil }
        if let expectedHost {
            guard let actual = page.finalURL?.host?.lowercased(),
                  actual == expectedHost.lowercased() || "www." + actual == expectedHost.lowercased() else { return nil }
        }
        let text = scraper.renderReadable(page: page)
        guard !text.hasPrefix("Error:"), !text.hasPrefix("The page loaded"),
              text.range(of: #"(?i)^(?:百度安全验证|just a moment|access denied|verify you are human)"#,
                         options: .regularExpression) == nil else { return nil }
        return text
    }
}
