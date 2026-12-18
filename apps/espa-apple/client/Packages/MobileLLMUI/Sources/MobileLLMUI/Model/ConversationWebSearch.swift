// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import Foundation

/// Resolves search follow-ups locally using the public subject of the current conversation.
enum ConversationWebSearch {
    private enum Field { case period, ranking }

    private enum FollowUp {
        case standalone
        case change(String, Field)
        case retry
        case conversationOnly
    }

    private static let period = PublicSearchDate.explicitPattern + "|" + PublicSearchDate.relativePattern
        + #"|(?i:现在|目前|当前|最新|本周|上周|下周|本月|上个月|下个月|最近|近日|近期|\b(?:(?:last|this|next)\s+(?:week|month)|latest|current|recent|now)\b)"#
    private static let ranking = #"(?i)(?:前\s*(?:\d{1,3}|[一二两三四五六七八九十])\s*(?:名|篇|条|个|项)?|\btop\s+\d{1,3}\b)"#
    private static let ignoredAtEdges = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)

    static func permits(_ message: Message) -> Bool {
        message.nativeDraftProposalKind == nil && message.replyQuote == nil
            && message.requestsNativeCalendarProposal != true
            && (message.attachments?.isEmpty ?? true) && (message.documents?.isEmpty ?? true)
            && NativeBrowserIntent.permitsPublicLookup(message.answer)
    }

    static func request(for input: String, after history: ArraySlice<Message>) -> String? {
        let text = input.trimmingCharacters(in: ignoredAtEdges)
        // "你是谁" asks about ESPA itself; web pages only answer it with strangers' self-introductions.
        if asksAboutAssistant(text) { return nil }
        let followUp = classify(text)
        if case .conversationOnly = followUp { return nil }
        let (scope, scopeReply) = thread(history)
        // "第三条详细说说" points at an item of the previous search answer. Open the pages that item
        // cites; never send the sentence itself to a search engine, where it matches unrelated pages.
        if case .standalone = followUp, scope != nil, let item = referencedItem(text) {
            return scopeReply.flatMap { citedPages(item: item, in: $0.answer) }
        }
        return resolved(text, intent: followUp, scope: scope)
    }

    /// The subject of the public search thread that `history` ends with, and the answer that carries it.
    private static func thread(_ history: ArraySlice<Message>) -> (scope: String?, reply: Message?) {
        var scope: String?
        var scopeReply: Message?
        var preceding: Message?
        // Replay the recent public search thread so consecutive refinements also work in saved chats.
        // An intervening independent or private turn breaks the chain.
        for message in history.suffix(20) {
            if message.role == .user {
                if preceding != nil { scope = nil; scopeReply = nil }
                preceding = message
                continue
            }
            guard message.role == .assistant, let user = preceding,
                  message.parentID == nil || message.parentID == user.id else { continue }
            preceding = nil
            // Pasted input can carry a leading or trailing control character. Use the same text
            // as the original send, while still rejecting embedded controls and scanning the original.
            let replayText = user.answer.trimmingCharacters(in: ignoredAtEdges)
            guard NativeWebSearchEvidence.confirmedQuery(replayText) != nil, permits(user) else {
                scope = nil
                scopeReply = nil
                continue
            }
            let previousIntent = classify(replayText)
            if case .conversationOnly = previousIntent { continue }
            // A look at one item of a listed answer keeps that list as the thread's subject, so the next
            // "第一条呢" still refers to the list rather than to the single page just opened.
            if case .standalone = previousIntent, scope != nil, referencedItem(replayText) != nil { continue }
            guard message.transfer?.hasNetworkToolActivity == true
                    || NativeBrowserIntent.isPublicSearchRequest(replayText)
                    || HuggingFacePapers.Request(replayText) != nil else {
                scope = nil
                scopeReply = nil
                continue
            }
            scope = resolved(replayText, intent: previousIntent, scope: scope).flatMap(publicScope)
            scopeReply = scope == nil ? nil : message
        }
        if preceding != nil { scope = nil; scopeReply = nil }
        return (scope, scopeReply)
    }

    /// The question a search answer should address. A request that only opens pages (an item follow-up
    /// resolved to the pages it cites) carries no question of its own, so the user's words are kept.
    /// The search prompt replaces the conversation, so an item follow-up also says which item it means.
    static func researchQuestion(request: String, typed: String, after history: ArraySlice<Message> = []) -> String {
        let words = request.split(whereSeparator: \.isWhitespace)
        let pagesOnly = !words.isEmpty && words.allSatisfy { NativeWebSearchEvidence.publicWebURL(String($0)) != nil }
        let question = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pagesOnly, !question.isEmpty else { return request }
        guard let item = referencedItem(question), let reply = thread(history).reply,
              let entry = listItem(item, in: reply.answer) else { return question }
        let text = entry
            .replacingOccurrences(of: #"\[([^\]]*)\]\(<?https?://[^\s)>]+>?\)"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"\s*\[\d{1,2}\]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return PhoneWebSearch.containsHan(question)
            ? question + "\n（问题中的第 \(item) 条指上一次回答列出的这一条：" + text + "）"
            : question + "\n(Item \(item) refers to this entry of the previous answer: " + text + ")"
    }

    /// The text of list item `item` (bulleted or numbered lines) of an earlier answer.
    private static func listItem(_ item: Int, in answer: String) -> String? {
        let marker = #"^\s*(?:[*•+\-]|(\d{1,2})[.、)）])\s+"#
        let items = answer.components(separatedBy: .newlines).compactMap { line -> (number: Int?, text: String)? in
            guard let range = line.range(of: marker, options: .regularExpression) else { return nil }
            return (Int(line[range].filter(\.isNumber)), String(line[range.upperBound...]))
        }
        if !items.isEmpty {
            return items.first(where: { $0.number == item })?.text
                ?? (items.indices.contains(item - 1) ? items[item - 1].text : nil)
        }
        // A short reply often lists its findings inline: "包括：A [1]；B [2]；C [3]。" Each cited clause is an
        // item; a lead-in before a colon is not part of the first one.
        let prose = answer.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("来源") && !$0.lowercased().hasPrefix("sources") }
            .joined(separator: "\n")
        let clauses = prose.components(separatedBy: CharacterSet(charactersIn: "；;。\n"))
            .filter { $0.range(of: #"\[\d{1,2}\](?!\()"#, options: .regularExpression) != nil }
            .map { clause -> String in
                guard let colon = clause.lastIndex(where: { $0 == "：" || $0 == ":" }),
                      clause[..<colon].range(of: #"\[\d{1,2}\]"#, options: .regularExpression) == nil else { return clause }
                return String(clause[clause.index(after: colon)...])
            }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard clauses.count >= 2, clauses.indices.contains(item - 1) else { return nil }
        return clauses[item - 1]
    }

    /// The 1-based item number a follow-up opens with ("第三条…", "第 2 篇…", "the third one…").
    static func referencedItem(_ text: String) -> Int? {
        let lead = #"^(?:(?:那|那么|再|请|帮我|关于|说说|讲讲|聊聊|展开|详细说说|详细讲讲)\s*)*"#
        let chinese = lead + #"第\s*([一二两三四五六七八九十\d]{1,3})\s*(?:条|篇|项|个|点|则)"#
        if let match = text.range(of: chinese, options: .regularExpression) {
            let ordinal = text[match].replacingOccurrences(of: #"^.*第\s*|\s*(?:条|篇|项|个|点|则)$"#, with: "",
                                                          options: .regularExpression)
            return chineseNumber(ordinal)
        }
        let english = #"(?i)^(?:(?:tell me |say )?(?:more )?(?:about )?)?the\s+(first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|\d{1,2}(?:st|nd|rd|th))\s+(?:one|item|story|article|result|point|paper)\b"#
        guard let match = text.range(of: english, options: .regularExpression) else { return nil }
        let words = ["first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth"]
        let ordinal = text[match].lowercased().split(separator: " ").dropFirst()
            .first { word in words.contains(String(word)) || word.first?.isNumber == true }
        guard let ordinal else { return nil }
        if let index = words.firstIndex(of: String(ordinal)) { return index + 1 }
        return Int(ordinal.prefix { $0.isNumber })
    }

    private static func chineseNumber(_ text: String) -> Int? {
        if let value = Int(text) { return value > 0 ? value : nil }
        let digits: [Character: Int] = ["一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
        guard let ten = text.firstIndex(of: "十") else { return text.count == 1 ? text.first.flatMap { digits[$0] } : nil }
        let tens = text[..<ten].isEmpty ? 1 : text[..<ten].first.flatMap { digits[$0] }
        let ones = text[text.index(after: ten)...].isEmpty ? 0 : text[text.index(after: ten)...].first.flatMap { digits[$0] }
        guard let tens, let ones else { return nil }
        return tens * 10 + ones
    }

    /// The public pages cited by list item `item` of an earlier answer, as a request that opens them.
    /// Items are bulleted or numbered lines; citations are `[k]` markers resolved through the answer's
    /// `[k](<url>)` source links. Nil when the item or its sources cannot be found.
    static func citedPages(item: Int, in answer: String) -> String? {
        guard let chosen = listItem(item, in: answer) else { return nil }
        func matches(_ pattern: String, in text: String) -> [[String]] {
            guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
            return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
                (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: text).map { String(text[$0]) } }
            }
        }
        let link = #"\]\(<?(https?://[^\s)>]+)>?\)"#
        var sources: [String: String] = [:]
        for pair in matches(#"\[(\d{1,2})"# + link, in: answer) where pair.count == 2 { sources[pair[0]] = pair[1] }
        var addresses = matches(#"\[(\d{1,2})\](?!\()"#, in: chosen).compactMap { $0.first.flatMap { sources[$0] } }
        addresses += matches(link, in: chosen).compactMap(\.first)
        if addresses.isEmpty, Set(sources.values).count == 1 { addresses = Array(sources.values) }
        var request = ""
        for address in addresses {
            guard let page = NativeWebSearchEvidence.publicWebURL(address), !request.contains(page) else { continue }
            let next = request.isEmpty ? page : request + " " + page
            guard next.utf8.count <= NativeWebSearchEvidence.queryByteLimit else { break }
            request = next
        }
        return request.isEmpty ? nil : publicScope(request)
    }

    private static func resolved(_ text: String, intent: FollowUp, scope: String?) -> String? {
        switch intent {
        case .conversationOnly: return nil
        case .retry: return scope
        case let .change(qualifier, field):
            guard let scope else { return nil }
            let value: String
            if field == .period, let explicit = PublicSearchDate.explicitDays(in: qualifier).first {
                let scopeYear = PublicSearchDate.explicitDays(in: scope).first?.year
                    ?? NativeBrowserIntent.requestedWebURLs(in: scope).first
                        .flatMap { PublicSearchDate.explicitDays(in: $0.lastPathComponent).first?.year }
                guard let day = explicit.isoDay(defaultYear: scopeYear ?? Calendar.autoupdatingCurrent.component(.year, from: .now)) else { return nil }
                value = day
            } else {
                value = qualifier
            }
            if !NativeBrowserIntent.requestedWebURLs(in: scope).isEmpty {
                // A date inside a direct URL is part of its address, not an instruction to rewrite it.
                let collection = PhoneWebSearch.containsHan(value) ? " 每日论文" : " daily papers"
                return HuggingFacePapers.contextualQuery(value + collection, previous: scope).flatMap(publicScope)
            }
            if field == .period, let weather = PhoneWebSearch.localWeatherFollowUp(value, previous: scope) {
                return publicScope(weather)
            }
            let pattern = field == .period ? period : ranking
            let topic = PublicSearchText.lookupText(scope)
                .replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard topic.rangeOfCharacter(from: .letters) != nil else { return nil }
            let fields = PublicSearchText.resultFields(in: scope).map { " " + String(scope[$0]) } ?? ""
            return publicScope(topic + " " + value + fields)
        case .standalone:
            guard let scope else { return text }
            return HuggingFacePapers.contextualQuery(text, previous: scope)
                ?? PhoneWebSearch.provinceWeatherFollowUp(text, previous: scope)
                ?? PhoneWebSearch.localWeatherFollowUp(text, previous: scope)
                ?? text
        }
    }

    private static func publicScope(_ text: String) -> String? {
        guard NativeBrowserIntent.permitsPublicLookup(text) else { return nil }
        return NativeWebSearchEvidence.confirmedQuery(text)
    }

    static func asksAboutAssistant(_ text: String) -> Bool {
        let pattern = #"(?i)(?:^|[^他她它])(?:你|您)(?:到底|究竟)?(?:是谁|叫什么|是什么(?:模型|AI|助手|人|东西)?\s*[？?。！!]*$|是哪个(?:模型|公司|AI))|(?:介绍|讲讲|说说)(?:一下)?(?:你|您)自己|自我介绍|\bwho\s+are\s+you\b|\bwhat\s+are\s+you\b|\bwhat(?:'s| is)\s+your\s+name\b|\bintroduce\s+yourself\b"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func classify(_ text: String) -> FollowUp {
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。：:！？!?．."))
        let request = text.trimmingCharacters(in: trim)
        let filler = #"(?i)^(?:(?:那么|那就|那|再|就|请|帮我|改成|换成|改查|改到|换到|查一下|看一下|看看|看下|查看|查|搜索|搜一下|搜|继续|用|在)\s*|\b(?:what about|how about|instead of that|try again|look up|look at|check|search for|show me|and|please|on|for)\b\s*)+"#
        let clean = request.replacingOccurrences(of: filler, with: "", options: .regularExpression)
            // A date follow-up often ends with a bare possessive or names the issue ("2026-11-30的",
            // "11-27那期的论文呢"). Strip those tails so it is still read as a change of date, not a new topic.
            .replacingOccurrences(of: #"(?i)(?:的(?:结果|榜单|论文|文章|内容)?|那一?期|这一?期|怎么样|如何|呢|吧|\s+instead)+$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: trim)
        if clean.isEmpty, clean != request { return .retry }
        if clean.range(of: "^(?:" + period + ")$", options: .regularExpression) != nil {
            return .change(clean, .period)
        }
        if clean.range(of: "^(?:" + ranking + ")$", options: .regularExpression) != nil {
            return .change(clean, .ranking)
        }
        let local = #"(?i)^(?:(?:总结|概括|改写|解释|展开|详细讲|对比|比较|翻译|整理)(?:一下|下)?\s*(?:刚才|上面|以上|前面|上一条(?:回答)?|这些|这几(?:篇|条|项)|(?:第[一二两三四五六七八九十\d]+[篇条项个]))?(?:成(?:中文|英文|表格|列表|要点)|的(?:内容|区别))?|第[一二两三四五六七八九十\d]+[篇条项个](?:讲了什么|是什么|呢)?|(?:summari[sz]e|explain|translate|compare|reformat)\s+(?:that|it|these|those|the (?:above|previous answer|first one|second one))(?:\s+into\s+[\w ]+)?|(?:the\s+)?(?:first|second|third)\s+one)$"#
        let reference = #"(?i)^(?:(?:它们?|上述|上面|前面|刚才|(?:这|那)(?:几|[一二两三四五六七八九十\d]+)?(?:个|篇|项|条|份))(?:的|是|怎么|为何|为什么|有何|有什么|有哪些|有没有|能不能|总结|对比|比较|分别|都|中)|(?:what|who|why|when|how|where)\s+(?:is|are|was|were|does|did|wrote|made|can|should)\s+(?:it|they|those|these)\b)"#
        return clean.range(of: local, options: .regularExpression) != nil
            || clean.range(of: reference, options: .regularExpression) != nil ? .conversationOnly : .standalone
    }
}
