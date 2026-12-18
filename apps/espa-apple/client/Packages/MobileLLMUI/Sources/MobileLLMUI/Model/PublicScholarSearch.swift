// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import Foundation

/// Researchers and code projects. General engines rarely connect a romanized name to its papers or a
/// project name to its repository, so these questions also read OpenAlex (scholarly records) and GitHub,
/// both reachable without a proxy from mainland China, and their records lead the evidence.
extension PhoneWebSearch {
    struct ScholarQuery: Equatable {
        let names: [String]
        let affiliation: String?
    }

    /// Chinese institution names as OpenAlex spells them, longest first when matched.
    static let institutionNames: [String: String] = [
        "北京大学": "Peking University", "北大": "Peking University",
        "清华大学": "Tsinghua University", "清华": "Tsinghua University",
        "浙江大学": "Zhejiang University", "复旦大学": "Fudan University",
        "上海交通大学": "Shanghai Jiao Tong University", "上交": "Shanghai Jiao Tong University",
        "中国科学技术大学": "University of Science and Technology of China", "中科大": "University of Science and Technology of China",
        "南京大学": "Nanjing University", "中国科学院": "Chinese Academy of Sciences", "中科院": "Chinese Academy of Sciences",
        "哈尔滨工业大学": "Harbin Institute of Technology", "哈工大": "Harbin Institute of Technology",
        "武汉大学": "Wuhan University", "中山大学": "Sun Yat-sen University",
        "华中科技大学": "Huazhong University of Science and Technology", "西安交通大学": "Xi'an Jiaotong University",
        "同济大学": "Tongji University", "南开大学": "Nankai University", "北京航空航天大学": "Beihang University",
        "北航": "Beihang University", "人民大学": "Renmin University of China", "中国人民大学": "Renmin University of China",
        "香港大学": "University of Hong Kong", "香港中文大学": "Chinese University of Hong Kong",
        "香港科技大学": "Hong Kong University of Science and Technology", "上海人工智能实验室": "Shanghai Artificial Intelligence Laboratory",
        "微软亚洲研究院": "Microsoft Research Asia", "北京智源": "Beijing Academy of Artificial Intelligence",
    ]

    /// A question about a researcher's work: a person's name with a scholarly cue. Chinese names are
    /// romanized the way papers usually print them ("吕国栋" -> "Guodong Lv", "Guodong Lu").
    static func scholarQuery(_ query: String) -> ScholarQuery? {
        let cue = #"(?i)成果|论文|研究|发表|学术|代表作|贡献|做了什么|做过什么|工作|主页|引用|教授|老师|博士|研究员|学者|院士|\b(?:publications?|papers?|research(?:er)?|works?|scholar|professor|phd|h-index|citations?)\b"#
        guard query.range(of: cue, options: .regularExpression) != nil else { return nil }
        var affiliation: String?
        var remainder = query
        for (chinese, english) in institutionNames.sorted(by: { $0.key.count > $1.key.count }) where remainder.contains(chinese) {
            affiliation = affiliation ?? english
            remainder = remainder.replacingOccurrences(of: chinese, with: " ")
        }
        let englishInstitution = #"(?:University of [A-Z][A-Za-z]+(?: [A-Z][A-Za-z]+)?|(?:[A-Z][A-Za-z]+ ){1,3}(?:University|Institute of Technology|Institute|College))"#
        if let range = remainder.range(of: englishInstitution, options: .regularExpression) {
            affiliation = affiliation ?? String(remainder[range])
            remainder.replaceSubrange(range, with: " ")
        }
        if let latin = latinName(in: remainder) { return .init(names: [latin], affiliation: affiliation) }
        if let chinese = chineseName(in: remainder) { return .init(names: romanized(chinese), affiliation: affiliation) }
        return nil
    }

    /// Two or three adjacent Latin words that are not question or subject words.
    private static func latinName(in text: String) -> String? {
        let stop: Set<String> = ["the", "of", "and", "for", "what", "whats", "who", "is", "are", "was", "were", "has", "have",
            "did", "does", "do", "his", "her", "their", "about", "at", "in", "on", "by", "from", "with", "papers", "paper",
            "research", "researcher", "publications", "publication", "works", "work", "professor", "prof", "dr", "phd",
            "google", "scholar", "lab", "institute", "university", "tell", "me", "show", "list", "find", "recent", "latest",
            "main", "key", "contributions", "citations", "index", "ai", "llm", "s", "please", "can", "you", "give"]
        guard let regex = try? NSRegularExpression(pattern: #"[A-Za-z][A-Za-z'’.-]*|[^A-Za-z\s]+"#) else { return nil }
        let tokens = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        }
        var run: [String] = []
        func accept() -> String? { (2...3).contains(run.count) ? run.joined(separator: " ") : nil }
        for token in tokens {
            let word = token.replacingOccurrences(of: #"['’]s$"#, with: "", options: .regularExpression)
            if word.first?.isLetter == true, word.range(of: #"^[A-Za-z][A-Za-z.-]{1,14}$"#, options: .regularExpression) != nil,
               !stop.contains(word.lowercased()) {
                run.append(word)
                if token != word, let name = accept() { return name }   // "Lv's" ends the name
            } else {
                if let name = accept() { return name }
                run = []
            }
        }
        return accept()
    }

    private static func chineseName(in text: String) -> String? {
        let patterns = [
            #"([\p{Han}]{2,4}?)(?:副教授|教授|老师|博士|研究员|院士|同学)"#,
            #"(?:大学|学院|研究所|研究院|实验室|课题组)的?([\p{Han}]{2,3}?)(?=的|老师|教授|在|做|有|发表|主要|研究|最近)"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text) else { continue }
            let name = String(text[range])
            if name.range(of: #"^(?:这位|那位|一位|哪位|他的|她的|这个|请问)"#, options: .regularExpression) == nil { return name }
        }
        return nil
    }

    /// "吕国栋" -> ["Guodong Lv", "Guodong Lu"]: given names joined, family name last, ü written both ways.
    static func romanized(_ chinese: String) -> [String] {
        guard let latin = chinese.applyingTransform(.toLatin, reverse: false) else { return [] }
        let syllables = latin.split(separator: " ").map(String.init)
        guard syllables.count >= 2 else { return [] }
        func plain(_ text: String) -> String { text.applyingTransform(.stripDiacritics, reverse: false) ?? text }
        let given = syllables.dropFirst().map { plain($0).lowercased() }.joined()
        let familyRaw = syllables[0]
        let family = plain(familyRaw).lowercased()
        let capitalized = given.prefix(1).uppercased() + given.dropFirst()
        var families = [family]
        if familyRaw.contains("ü") || familyRaw.contains("ǚ") || familyRaw.contains("ǘ") || familyRaw.contains("ǖ") || familyRaw.contains("ǜ") {
            families = [family.replacingOccurrences(of: "u", with: "v"), family]
        }
        return families.map { capitalized + " " + $0.prefix(1).uppercased() + $0.dropFirst() }
    }

    private struct OpenAlexAuthors: Decodable {
        struct Author: Decodable {
            struct Institution: Decodable { let display_name: String? }
            struct Affiliation: Decodable { let institution: Institution? }
            struct Topic: Decodable { let display_name: String? }
            let id: String
            let display_name: String
            let display_name_alternatives: [String]?
            let works_count: Int?
            let cited_by_count: Int?
            let last_known_institutions: [Institution]?
            let affiliations: [Affiliation]?
            let topics: [Topic]?
            var institutions: [String] {
                var names = (last_known_institutions ?? []).compactMap(\.display_name)
                for name in (affiliations ?? []).compactMap({ $0.institution?.display_name }) where !names.contains(name) {
                    names.append(name)
                }
                return names
            }
        }
        let results: [Author]
    }

    private struct OpenAlexWorks: Decodable {
        struct Work: Decodable {
            struct Location: Decodable {
                struct Source: Decodable { let display_name: String? }
                let source: Source?
                let landing_page_url: String?
            }
            struct Authorship: Decodable {
                struct Person: Decodable { let id: String?; let display_name: String? }
                struct Institution: Decodable { let display_name: String? }
                let author: Person?
                let institutions: [Institution]?
            }
            let id: String
            let display_name: String?
            let publication_year: Int?
            let publication_date: String?
            let cited_by_count: Int?
            let doi: String?
            let primary_location: Location?
            let abstract_inverted_index: [String: [Int]]?
            let authorships: [Authorship]?

            var abstract: String {
                guard let index = abstract_inverted_index else { return "" }
                return index.flatMap { word, positions in positions.map { ($0, word) } }
                    .sorted { $0.0 < $1.0 }.map(\.1).joined(separator: " ")
            }
            var address: String {
                let candidates = [doi, primary_location?.landing_page_url, id]
                return candidates.compactMap { $0 }.first { $0.hasPrefix("https://") } ?? id
            }
        }
        let results: [Work]
    }

    private static func openAlex(_ path: String, _ parameters: [URLQueryItem]) async -> Data? {
        guard var url = URLComponents(string: "https://api.openalex.org/" + path) else { return nil }
        url.queryItems = parameters
        // OpenAlex limits keyless use per address; a shared proxy exit is often already over it.
        if let data = try? await download(url, timeout: 8, maximumBytes: 1_024 * 1_024, direct: true) { return data }
        return try? await download(url, timeout: 8, maximumBytes: 1_024 * 1_024)
    }

    private static func nameTokens(_ name: String) -> Set<String> {
        Set(name.lowercased().replacingOccurrences(of: "-", with: "")
            .components(separatedBy: CharacterSet.letters.inverted).filter { $0.count > 1 })
    }

    /// OpenAlex records for the researcher a question names. Namesakes are kept apart: with an affiliation
    /// only matching people are used, and without one up to three candidates are listed as such.
    static func scholarEvidence(_ query: String) async -> NativeWebSearchEvidence? {
        guard let request = scholarQuery(query) else { return nil }
        var candidates: [OpenAlexAuthors.Author] = []
        var spelling: [String: Int] = [:]
        for (order, name) in request.names.prefix(2).enumerated() {
            guard let data = await openAlex("authors", [.init(name: "search", value: name), .init(name: "per_page", value: "15")]),
                  let found = try? JSONDecoder().decode(OpenAlexAuthors.self, from: data) else { continue }
            let wanted = nameTokens(name)
            let matches = found.results.filter { author in
                !candidates.contains { $0.id == author.id }
                    && ([author.display_name] + (author.display_name_alternatives ?? [])).contains { wanted.isSubset(of: nameTokens($0)) }
            }
            for author in matches { spelling[author.id] = order }
            candidates += matches
        }
        guard !candidates.isEmpty else { return nil }
        let chinese = containsHan(query)
        let matched = request.affiliation.map { place in
            candidates.filter { $0.institutions.contains { $0.localizedCaseInsensitiveContains(place) } }
        } ?? []
        if request.affiliation != nil && matched.isEmpty { return nil }
        // A current affiliation outranks a past one, and the usual spelling ("Lv" before "Lu") the other.
        func current(_ author: OpenAlexAuthors.Author) -> Int {
            guard let place = request.affiliation else { return 0 }
            return (author.last_known_institutions ?? []).contains { ($0.display_name ?? "").localizedCaseInsensitiveContains(place) } ? 1 : 0
        }
        let people = (matched.isEmpty ? candidates : matched).sorted {
            (current($0), -(spelling[$0.id] ?? 0), $0.works_count ?? 0) > (current($1), -(spelling[$1.id] ?? 0), $1.works_count ?? 0)
        }
        // Without an affiliation to tell namesakes apart, list them rather than pick one.
        if matched.isEmpty && people.count > 1 {
            return .init(provider: "OpenAlex", sources: people.prefix(3).map { profile($0, works: [], chinese: chinese, namesake: true) })
        }
        guard let person = people.first else { return nil }
        let works = await recentAndCitedWorks(of: person, at: request.affiliation)
        var sources = [profile(person, works: works, chinese: chinese, namesake: false)]
        sources += works.prefix(5).map { work in
            let venue = work.primary_location?.source?.display_name ?? ""
            let authors = (work.authorships ?? []).compactMap { $0.author?.display_name }.prefix(6).joined(separator: ", ")
            let facts = [work.publication_date ?? work.publication_year.map(String.init) ?? "", venue,
                         chinese ? "被引 \(work.cited_by_count ?? 0)" : "\(work.cited_by_count ?? 0) citations",
                         (chinese ? "作者 " : "Authors ") + authors]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            return .init(title: work.display_name ?? "Untitled", url: work.address,
                         excerpt: facts + "\n" + String(work.abstract.prefix(600)),
                         publishedDay: work.publication_date, basis: .record)
        }
        return .init(provider: "OpenAlex", sources: sources)
    }

    /// A prolific profile leads with its most cited papers, a new researcher's with the latest. With an
    /// affiliation, papers where this author signed elsewhere are dropped: a common name's profile can mix people.
    private static func recentAndCitedWorks(of author: OpenAlexAuthors.Author, at place: String?) async -> [OpenAlexWorks.Work] {
        let id = author.id.components(separatedBy: "/").last ?? author.id
        let fields = "id,display_name,publication_year,publication_date,cited_by_count,doi,primary_location,abstract_inverted_index,authorships"
        async let recent = openAlex("works", [.init(name: "filter", value: "author.id:\(id)"),
            .init(name: "sort", value: "publication_date:desc"), .init(name: "per_page", value: "8"), .init(name: "select", value: fields)])
        async let cited = openAlex("works", [.init(name: "filter", value: "author.id:\(id)"),
            .init(name: "sort", value: "cited_by_count:desc"), .init(name: "per_page", value: "6"), .init(name: "select", value: fields)])
        let pages = await (author.works_count ?? 0) > 100 ? [cited, recent] : [recent, cited]
        var works: [OpenAlexWorks.Work] = []
        for data in pages {
            guard let data, let page = try? JSONDecoder().decode(OpenAlexWorks.self, from: data) else { continue }
            works += page.results.filter { work in !works.contains { $0.id == work.id } }
        }
        // Only a large profile is likely to merge several people with one name.
        guard let place, (author.works_count ?? 0) > 50 else { return works }
        let signed = works.filter { work in
            (work.authorships ?? []).contains { authorship in
                authorship.author?.id == author.id
                    && (authorship.institutions ?? []).contains { ($0.display_name ?? "").localizedCaseInsensitiveContains(place) }
            }
        }
        return signed.count >= 2 ? signed : works
    }

    private static func profile(_ author: OpenAlexAuthors.Author, works: [OpenAlexWorks.Work], chinese: Bool,
                                namesake: Bool) -> NativeWebSearchEvidence.Source {
        let institutions = author.institutions.prefix(3).joined(separator: "; ")
        let topics = (author.topics ?? []).compactMap(\.display_name).prefix(4).joined(separator: "; ")
        let titles = works.prefix(5).map { work in
            "\(work.display_name ?? "")（\(work.publication_year.map(String.init) ?? "")）"
        }.joined(separator: "；")
        let text = chinese
            ? ["机构 · \(institutions)", "研究主题 · \(topics)",
               "收录论文 \(author.works_count ?? 0) 篇，被引 \(author.cited_by_count ?? 0) 次",
               titles.isEmpty ? "" : "近期与高被引论文 · \(titles)",
               namesake ? "OpenAlex 中有多位同名学者，此为其中之一。" : ""]
            : ["Institutions · \(institutions)", "Topics · \(topics)",
               "\(author.works_count ?? 0) works, \(author.cited_by_count ?? 0) citations",
               titles.isEmpty ? "" : "Recent and most cited · \(titles)",
               namesake ? "OpenAlex lists several researchers with this name; this is one of them." : ""]
        return .init(title: author.display_name + (chinese ? " · OpenAlex 学者档案" : " · OpenAlex profile"),
                     url: author.id, excerpt: text.filter { !$0.isEmpty }.joined(separator: "\n"), basis: .record)
    }

    /// A code project the question names: a GitHub link, owner/repo, a hyphenated or underscored name
    /// ("PyRUA-DataFarm"), or a name next to a word such as 项目, 仓库 or library.
    static func projectName(_ query: String) -> String? {
        if let range = query.range(of: #"(?i)github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)"#, options: .regularExpression) {
            return String(query[range].dropFirst("github.com/".count)).replacingOccurrences(of: #"\.git$"#, with: "", options: .regularExpression)
        }
        if let range = query.range(of: #"(?<![A-Za-z0-9_./:-])[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?![A-Za-z0-9_./-])"#, options: .regularExpression),
           !query[range].contains("..") { return String(query[range]) }
        if let range = query.range(of: #"(?<![A-Za-z0-9_./-])[A-Za-z][A-Za-z0-9]*(?:[-_][A-Za-z0-9]+)+(?![A-Za-z0-9_-])"#, options: .regularExpression),
           query[range].contains(where: \.isLetter), query[range].filter(\.isLetter).count >= 3 {
            return String(query[range])
        }
        let named = #"(?i)项目|仓库|开源|代码库|库|框架|工具包|\b(?:repo|repository|github|package|library|framework|project|crate|npm|pypi)\b"#
        guard query.range(of: named, options: .regularExpression) != nil,
              let words = try? NSRegularExpression(pattern: #"(?<![A-Za-z0-9])[A-Za-z][A-Za-z0-9.]{2,40}(?![A-Za-z0-9])"#)
        else { return nil }
        let generic: Set<String> = ["github", "repo", "repository", "package", "library", "framework", "project", "the", "what",
                                    "whats", "open", "source", "code", "npm", "pypi", "crate", "how", "does", "about", "tell",
                                    "this", "that", "use", "used", "for", "and", "with", "can", "you", "please", "explain"]
        return words.matches(in: query, range: NSRange(query.startIndex..., in: query))
            .compactMap { Range($0.range, in: query).map { String(query[$0]) } }
            .first { !generic.contains($0.lowercased()) }
    }

    /// GitHub's record of the named repository (exact name), its README and homepage, plus a paper of the
    /// same name on OpenAlex.
    static func projectEvidence(_ query: String) async -> NativeWebSearchEvidence? {
        struct Search: Decodable {
            struct Repository: Decodable {
                let name: String
                let full_name: String
                let description: String?
                let html_url: String
                let homepage: String?
                let stargazers_count: Int?
                let language: String?
                let pushed_at: String?
                let fork: Bool?
            }
            let items: [Repository]
        }
        guard let name = projectName(query) else { return nil }
        let chinese = containsHan(query)
        let simple = name.components(separatedBy: "/").last ?? name
        async let paper = projectPaper(named: simple, chinese: chinese)
        var repositoryData: Data?
        if var url = URLComponents(string: "https://api.github.com/search/repositories") {
            url.queryItems = [.init(name: "q", value: simple + " in:name"), .init(name: "per_page", value: "15")]
            repositoryData = try? await download(url, timeout: 6, maximumBytes: 512 * 1024)
        }
        let candidates = repositoryData.flatMap { try? JSONDecoder().decode(Search.self, from: $0) }?.items ?? []
        let exact = candidates.filter { row in
            (name.contains("/") ? row.full_name : row.name).caseInsensitiveCompare(name) == .orderedSame
        }.sorted { lhs, rhs in
            (lhs.fork == true ? 0 : 1, lhs.stargazers_count ?? 0) > (rhs.fork == true ? 0 : 1, rhs.stargazers_count ?? 0)
        }
        var sources: [NativeWebSearchEvidence.Source] = []
        if let repository = exact.first {
            let readme = await readmeText(repository.full_name)
            let facts = [repository.description ?? "",
                         ["★ \(repository.stargazers_count ?? 0)", repository.language ?? "",
                          repository.pushed_at.map { (chinese ? "最近更新 " : "updated ") + $0.prefix(10) } ?? ""]
                            .filter { !$0.isEmpty }.joined(separator: " · ")]
                .filter { !$0.isEmpty }.joined(separator: "\n")
            sources.append(.init(title: repository.full_name + " · GitHub", url: repository.html_url,
                                 excerpt: facts + "\n" + String(readme.prefix(700)), basis: .record))
            if readme.count > 700 {
                sources.append(.init(title: repository.full_name + " · README", url: repository.html_url + "#readme",
                                     excerpt: String(readme.dropFirst(700).prefix(1_200)), basis: .record))
            }
            if let homepage = repository.homepage.flatMap(URL.init(string:)), homepage.scheme == "https",
               let page = await fetchPageText(homepage), !page.text.isEmpty {
                sources.append(.init(title: page.title.isEmpty ? homepage.absoluteString : page.title,
                                     url: homepage.absoluteString, excerpt: String(page.text.prefix(1_200)), basis: .record))
            }
        }
        if let paper = await paper { sources.insert(paper, at: min(1, sources.count)) }
        guard !sources.isEmpty else { return nil }
        let providers = Set(sources.map { $0.url.contains("github") ? "GitHub" : "OpenAlex" }).sorted()
        return .init(provider: providers.joined(separator: " / "), sources: sources)
    }

    private static func projectPaper(named name: String, chinese: Bool) async -> NativeWebSearchEvidence.Source? {
        let fields = "id,display_name,publication_year,publication_date,cited_by_count,doi,primary_location,abstract_inverted_index,authorships"
        guard let data = await openAlex("works", [.init(name: "search", value: name), .init(name: "per_page", value: "5"),
                                                   .init(name: "select", value: fields)]),
              let page = try? JSONDecoder().decode(OpenAlexWorks.self, from: data) else { return nil }
        let key = name.lowercased().filter { $0.isLetter || $0.isNumber }
        guard key.count >= 4, let work = page.results.first(where: {
            ($0.display_name ?? "").lowercased().filter { $0.isLetter || $0.isNumber }.contains(key)
        }) else { return nil }
        let authors = (work.authorships ?? []).compactMap { $0.author?.display_name }.prefix(8).joined(separator: ", ")
        let venue = work.primary_location?.source?.display_name ?? ""
        let facts = [work.publication_date ?? "", venue, (chinese ? "作者 " : "Authors ") + authors].filter { !$0.isEmpty }
            .joined(separator: " · ")
        return .init(title: work.display_name ?? name, url: work.address, excerpt: facts + "\n" + String(work.abstract.prefix(900)),
                     publishedDay: work.publication_date, basis: .record)
    }

    /// The repository README as plain text: no code blocks, images, HTML or link targets.
    private static func readmeText(_ fullName: String) async -> String {
        guard let url = URLComponents(string: "https://api.github.com/repos/\(fullName)/readme"),
              let target = url.url else { return "" }
        var request = URLRequest(url: target, timeoutInterval: 6)
        request.setValue("application/vnd.github.raw", forHTTPHeaderField: "Accept")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 6
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        await WebsiteTrafficCapture.current?.request(target)
        guard let (data, response) = try? await session.data(for: request), data.count <= 256 * 1024,
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let markdown = String(data: data, encoding: .utf8) else { return "" }
        await WebsiteTrafficCapture.current?.response(from: target, status: http.statusCode, bodyBytes: data.count)
        return markdown
            .replacingOccurrences(of: #"(?s)```.*?```"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"!\[[^\]]*\]\([^)]*\)"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\[([^\]]+)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"[#*_`>|]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\n\s*\n+"#, with: "\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
