// SPDX-License-Identifier: MIT

import Foundation

/// Fetch a single web page and hand the model its readable text (FlowDown's web-reader tool). It follows
/// redirects, guards the content type, caps the download, and strips boilerplate (script/style/nav/header/
/// footer/aside/svg/comments) before extracting the article body — so the model gets prose, not markup.
///
/// SSRF HYGIENE: only `http`/`https` are allowed. Literal and DNS-resolved loopback, link-local, private,
/// shared, documentation, multicast, and reserved addresses are refused. Redirects are followed manually
/// and every target is resolved and checked before it is contacted. The response is streamed through a
/// hard byte ceiling instead of being downloaded in full and truncated afterwards.
public struct WebScraperTool: Tool {
    private let httpClient: WebHTTPClient
    private let maxBytes: Int
    private let maxOutputChars: Int

    public init(session: URLSession = .shared, maxBytes: Int = 2 * 1024 * 1024, maxOutputChars: Int = 6000) {
        self.httpClient = WebHTTPClient(session: session)
        self.maxBytes = max(1, maxBytes)
        self.maxOutputChars = max(1, maxOutputChars)
    }

    init(session: URLSession, maxBytes: Int = 2 * 1024 * 1024, maxOutputChars: Int = 6000,
         dnsResolver: @escaping WebDNSResolver) {
        self.httpClient = WebHTTPClient(session: session, resolver: dnsResolver)
        self.maxBytes = max(1, maxBytes)
        self.maxOutputChars = max(1, maxOutputChars)
    }

    init(httpClient: WebHTTPClient, maxBytes: Int = 2 * 1024 * 1024, maxOutputChars: Int = 6000) {
        self.httpClient = httpClient
        self.maxBytes = max(1, maxBytes)
        self.maxOutputChars = max(1, maxOutputChars)
    }

    /// Schema without an HTTP client, so descriptor catalogs can advertise the tool before any
    /// execution seam exists (see `RememberTool.schema`).
    public static let schema: ToolSchema = ToolSchema(name: "fetch_webpage",
                   description: "Fetch a web page by URL and return its readable text. Use to read an "
                              + "article or page the user linked, or a result returned by web_search.",
                   parameters: [ToolParam(name: "url", kind: .string,
                                          description: "The full http(s) URL of the page to read")])

    public var schema: ToolSchema { Self.schema }

    /// One bounded network fetch with the same SSRF and redirect guards the legacy `execute` uses,
    /// exposed for Tool V2 adapters that must run inside an authorized boundary.
    public struct FetchedPage: Sendable {
        public let statusCode: Int
        public let mimeType: String?
        public let body: Data
        public let finalURL: URL?
        public init(statusCode: Int, mimeType: String?, body: Data, finalURL: URL? = nil) {
            self.statusCode = statusCode
            self.mimeType = mimeType
            self.body = body
            self.finalURL = finalURL
        }
    }

    public func fetchPage(url: URL) async throws -> FetchedPage {
        try await fetchPage(url: url, allowSyntheticDNS: false)
    }

    private func fetchPage(url: URL, allowSyntheticDNS: Bool,
                           accept: String = "text/html,application/xhtml+xml,text/plain") async throws -> FetchedPage {
        var req = URLRequest(url: url, timeoutInterval: allowSyntheticDNS ? 7 : 10)
        req.setValue(WebSearchTool.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(accept, forHTTPHeaderField: "Accept")
        let result = try await httpClient.get(req, maxBytes: maxBytes, allowSyntheticDNS: allowSyntheticDNS)
        return FetchedPage(
            statusCode: result.response.statusCode,
            mimeType: result.response.mimeType,
            body: result.body,
            finalURL: result.response.url
        )
    }

    /// Lightweight reading for the native browser. The system session applies the device's network
    /// settings. HTTP redirects stay within their HTTPS origin. A same-site HTML refresh
    /// may lead to another public HTTPS host after normal destination validation.
    public static func readSystemBrowserPage(_ url: URL, maxTextCharacters: Int = 2_400) async throws -> (url: URL, title: String, text: String)? {
        guard url.scheme == "https" else { throw WebNetworkError.unsupportedScheme }
        try await validateSystemBrowserDestination(url)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 8
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        // Public landing pages often embed the initial application state alongside the article.
        // Keep the fetch bounded, but allow a normal page whose HTML exceeds a small RSS response.
        let reader = Self(session: session, maxBytes: 2 * 1024 * 1024)
        var target = url
        for step in 0...1 {
            let page = try await reader.fetchPage(url: target, allowSyntheticDNS: true)
            guard let finalURL = page.finalURL, (200..<300).contains(page.statusCode),
                  let mime = page.mimeType?.lowercased(),
                  let body = String(data: page.body, encoding: .utf8) ?? String(data: page.body, encoding: .isoLatin1)
            else { return nil }
            if mime != "text/plain", let refresh = htmlRefresh(in: body) {
                guard step == 0, let next = sameSiteRefreshURL(refresh, from: finalURL), next != finalURL else { return nil }
                try await validateSystemBrowserDestination(next)
                target = next
                continue
            }
            return await reader.systemBrowserText(url: finalURL, mime: mime, body: body,
                                                  limit: min(12_000, max(1, maxTextCharacters)))
        }
        return nil
    }

    private func systemBrowserText(url finalURL: URL, mime: String, body: String, limit: Int) async -> (URL, String, String)? {
        let plainText = mime == "text/plain"
        guard plainText || mime == "text/html" || mime == "application/xhtml+xml" else { return nil }
        if !plainText, let dataURL = Self.docCDataURL(for: finalURL, html: body),
           let data = try? await fetchPage(url: dataURL, allowSyntheticDNS: true, accept: "application/json"),
           data.statusCode == 200, data.mimeType == "application/json", data.finalURL == dataURL,
           let article = Self.docCContent(data.body, at: finalURL) {
            return (finalURL, article.title, Self.truncate(article.text, to: limit))
        }
        let title = plainText ? "" : String((Self.title(ofHTML: body) ?? "").prefix(180))
        let readable = Self.collapse(plainText ? body : Self.extractReadableText(fromHTML: body))
        let description = plainText ? nil : Self.pageDescription(in: body)
        let summary = description.map { title.isEmpty ? $0 : title + " · " + $0 }
        let text = [summary, readable].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        guard !text.isEmpty else { return nil }
        return (finalURL, title, Self.truncate(text, to: limit))
    }

    static func htmlRefresh(in html: String) -> String? {
        metaAttributes(in: html).first { $0["http-equiv"]?.lowercased() == "refresh" }?["content"]
    }

    static func pageDescription(in html: String) -> String? {
        let attributes = metaAttributes(in: html)
        let description = attributes.first { $0["name"]?.lowercased() == "description" }?["content"]
            ?? attributes.first { $0["property"]?.lowercased() == "og:description" }?["content"]
        guard let description else { return nil }
        let readable = HTMLUtil.searchSnippetText(description).trimmingCharacters(in: .whitespacesAndNewlines)
        return readable.isEmpty ? nil : String(readable.prefix(600))
    }

    private static func metaAttributes(in html: String) -> [[String: String]] {
        HTMLUtil.allGroups(#"<meta\s+((?:[^<>"']++|"[^"]*"|'[^']*')*+)>"#,
                           in: String(html.prefix(32_768)), groups: 1).map { attributes in
            let named = HTMLUtil.allGroups(#"(?:^|\s)([a-z-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#,
                                        in: attributes[0], groups: 4)
            return named.reduce(into: [String: String]()) { result, parts in
                result[parts[0].lowercased()] = parts.dropFirst().first { !$0.isEmpty } ?? ""
            }
        }
    }

    static func sameSiteRefreshURL(_ content: String, from page: URL) -> URL? {
        guard let raw = HTMLUtil.firstGroup(#"^\s*\d+\s*;\s*url\s*=\s*(.*?)\s*$"#, in: content),
              let next = URL(string: HTMLUtil.unescape(raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))),
                             relativeTo: page)?.absoluteURL,
              next.scheme == "https", next.user == nil, next.password == nil, next.port == nil || next.port == 443,
              let origin = page.host?.lowercased(), let destination = next.host?.lowercased() else { return nil }
        let base = origin.hasPrefix("www.") ? String(origin.dropFirst(4)) : origin
        guard destination == origin || destination == base || destination.hasSuffix("." + base) else { return nil }
        return next
    }

    static func docCDataURL(for page: URL, html: String) -> URL? {
        guard let base = HTMLUtil.firstGroup(#"<script>\s*var baseUrl\s*=\s*["'](/(?:[A-Za-z0-9_-]+/)*)["']\s*;?\s*</script>"#,
                                             in: html),
              html.contains(#"id="app""#),
              var address = URLComponents(url: page, resolvingAgainstBaseURL: false),
              address.scheme == "https",
              address.path == base + "documentation" || address.path.hasPrefix(base + "documentation/") else { return nil }
        let document = String(address.path.dropFirst(base.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard document.range(of: #"^documentation(?:/[A-Za-z0-9_.-]+)*$"#, options: .regularExpression) != nil,
              !document.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        address.path = base + "data/" + document + ".json"
        address.query = nil
        address.fragment = nil
        return address.url
    }

    static func docCContent(_ json: Data, at page: URL) -> (title: String, text: String)? {
        struct Documentation: Decodable {
            struct Identifier: Decodable { let url: String }
            struct Metadata: Decodable { let title: String }
            struct TextFragment: Decodable { let text: String? }
            struct Block: Decodable {
                let text: String?
                let inlineContent: [TextFragment]?
            }
            struct Section: Decodable { let content: [Block]? }
            struct Topic: Decodable { let title: String?; let identifiers: [String]? }
            struct Reference: Decodable { let title: String? }
            let identifier: Identifier
            let metadata: Metadata
            let abstract: [TextFragment]?
            let primaryContentSections: [Section]?
            let topicSections: [Topic]?
            let references: [String: Reference]?
        }
        guard let document = try? JSONDecoder().decode(Documentation.self, from: json),
              let identity = URL(string: document.identifier.url), identity.scheme == "doc",
              identity.path == "/documentation" || identity.path.hasPrefix("/documentation/"),
              page.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                  .hasSuffix(identity.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        else { return nil }
        let blocks = (document.primaryContentSections ?? []).flatMap { $0.content ?? [] }
        let abstract = document.abstract?.compactMap(\.text).joined() ?? ""
        let paragraphs = blocks.prefix(16).compactMap { block -> String? in
            block.text ?? block.inlineContent?.compactMap(\.text).joined()
        }
        let topics = (document.topicSections ?? []).prefix(8).compactMap { section -> String? in
            let titles = (section.identifiers ?? []).prefix(8).compactMap { document.references?[$0]?.title }
            let text = ([section.title].compactMap { $0 } + titles).joined(separator: " · ")
            return text.isEmpty ? nil : text
        }
        let text = collapse(([abstract] + paragraphs + topics).joined(separator: "\n\n"))
        guard !text.isEmpty else { return nil }
        return (String(document.metadata.title.prefix(180)), text)
    }

    /// The full post-fetch rendering pipeline (status/mime/decode/extract/truncate) shared by the
    /// legacy `execute` and the Tool V2 adapter, which runs `fetchPage` inside an authorized boundary.
    public func renderReadable(page: FetchedPage) -> String {
        guard page.statusCode == 200 else {
            return "Error: couldn't fetch the page (HTTP \(page.statusCode))."
        }
        let mime = (page.mimeType ?? "").lowercased()
        guard mime.isEmpty || mime.hasPrefix("text/html") || mime.hasPrefix("text/plain")
                || mime.hasPrefix("application/xhtml") else {
            return "Error: that URL isn't a readable web page (content type: \(mime))."
        }
        guard let body = String(data: page.body, encoding: .utf8)
                      ?? String(data: page.body, encoding: .isoLatin1) else {
            return "Error: couldn't decode the page text."
        }
        let text = mime.hasPrefix("text/plain")
            ? HTMLUtil.unescape(body)   // already plain text — just normalize entities
            : Self.extractReadableText(fromHTML: body)
        let cleaned = Self.collapse(text)
        guard !cleaned.isEmpty else { return "The page loaded but had no readable text." }
        let title = Self.title(ofHTML: body)
        let rendered = Self.truncate(cleaned, to: maxOutputChars)
        return title.map { "\($0)\n\n\(rendered)" } ?? rendered
    }

    /// Check public HTTPS destinations before handing them to the native browser.
    public static func validateBrowserDestination(_ url: URL) async throws {
        guard url.scheme == "https", url.port == nil || url.port == 443 else { throw WebNetworkError.invalidURL }
        try await WebURLPolicy().validate(url)
    }

    /// Public browser navigation can use the synthetic DNS answers of the device's tunnel.
    /// Literal benchmark addresses, local addresses and embedded credentials are still blocked.
    public static func validateSystemBrowserDestination(_ url: URL) async throws {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.port == nil || url.port == (scheme == "https" ? 443 : 80),
              let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
              (host.contains(".") || host.contains(":")),
              ![".lan", ".internal", ".test", ".invalid", ".home", ".ts.net"].contains(where: host.hasSuffix)
        else { throw WebNetworkError.invalidURL }
        try await WebURLPolicy().validate(url, allowSyntheticDNS: scheme == "https")
    }

    public func execute(argumentsJSON: String) async -> String {
        guard let raw = ToolCall(name: "fetch_webpage", argumentsJSON: argumentsJSON).arg("url"),
              !raw.trimmingCharacters(in: .whitespaces).isEmpty else { return "Error: missing 'url'." }
        let urlString = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: urlString), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return "Error: only http(s) URLs can be fetched."
        }
        guard let host = url.host, !Self.isBlockedHost(host) else {
            return "Error: that host isn't allowed (local/private addresses are blocked)."
        }
        do {
            let page = try await fetchPage(url: url)
            return renderReadable(page: page)
        } catch WebNetworkError.blockedHost {
            return "Error: that host isn't allowed (local/private addresses are blocked)."
        } catch WebNetworkError.unsafeRedirect {
            return "Error: the page redirected outside the approved origin or to an unsafe address. Request the destination URL separately."
        } catch WebNetworkError.tooManyRedirects {
            return "Error: the page redirected too many times."
        } catch WebNetworkError.invalidRedirect {
            return "Error: the page returned an invalid redirect."
        } catch WebNetworkError.dnsResolutionFailed {
            return "Error: couldn't resolve \(host)."
        } catch WebNetworkError.invalidURL {
            return "Error: URLs with embedded credentials aren't allowed."
        } catch {
            return "Error: couldn't reach \(host)."
        }
    }

    // MARK: - Host guard (pure)

    /// Pure fast path for literal/local-name checks. Domain names are additionally resolved and checked
    /// by `WebHTTPClient` immediately before each request.
    public static func isBlockedHost(_ rawHost: String) -> Bool {
        WebURLPolicy.isBlockedHost(rawHost)
    }

    // MARK: - Readable-text extraction (pure)

    /// Strip boilerplate, prefer the main content region, and turn block structure into line breaks — a
    /// heuristic reader (no DOM), good enough to hand the model prose instead of markup.
    static func extractReadableText(fromHTML html: String) -> String {
        var s = removeComments(html)
        // Discard complete quoted attributes before matching content regions or tags. They may
        // contain embedded JSON and literal angle brackets that are not document text.
        s = s.replacingOccurrences(of: #"(?i)(<[a-z][a-z0-9:_-]*)(?:\s+(?:[^<>"']++|"[^"]*"|'[^']*')*+)\s*(/?>)"#,
                                   with: "$1$2", options: .regularExpression)
        s = removeBlocks(s, tags: ["script", "style", "noscript", "svg", "nav", "header",
                                   "footer", "aside", "form", "iframe", "template", "figure"])
        let region = mainRegion(of: s)
        let withBreaks = insertLineBreaks(unwrapHTMLWhitespace(region))
        let stripped = withBreaks.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        return HTMLUtil.unescape(stripped)
    }

    private static func removeComments(_ s: String) -> String {
        s.replacingOccurrences(of: "(?s)<!--.*?-->", with: " ", options: .regularExpression)
    }

    private static func removeBlocks(_ s: String, tags: [String]) -> String {
        var out = s
        for tag in tags {
            out = out.replacingOccurrences(of: "(?s)<\(tag)(\\s[^>]*)?>.*?</\(tag)>", with: " ",
                                           options: [.regularExpression, .caseInsensitive])
        }
        return out
    }

    /// Prefer `<article>`, then `<main>`, then `<body>` — else the whole document. (We stop short of a
    /// full "largest text block" DOM analysis, which would need a real parser.)
    private static func mainRegion(of s: String) -> String {
        for tag in ["main", "article", "body"] {
            if let inner = HTMLUtil.firstGroup("<\(tag)(?:\\s[^>]*)?>(.*)</\(tag)>", in: s) { return inner }
        }
        return s
    }

    /// HTML source often wraps prose arbitrarily. Preserve explicit block separators and
    /// literal whitespace in preformatted examples.
    private static func unwrapHTMLWhitespace(_ html: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: #"(?is)<pre(?:\s[^>]*)?>.*?</pre\s*>"#) else { return html }
        let ranges = expression.matches(in: html, range: NSRange(html.startIndex..., in: html))
        var result = ""
        var cursor = html.startIndex
        for match in ranges {
            guard let range = Range(match.range, in: html) else { continue }
            result += String(html[cursor..<range.lowerBound]).replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            result += html[range]
            cursor = range.upperBound
        }
        result += String(html[cursor...]).replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return result
    }

    /// Put newlines around block-level / heading tags so paragraph and heading breaks survive tag stripping.
    private static func insertLineBreaks(_ s: String) -> String {
        s.replacingOccurrences(
            of: "</?(?:p|div|section|article|h[1-6]|br|li|ul|ol|tr|table|blockquote|pre|hr)(?:\\s[^>]*)?/?>",
            with: "\n", options: [.regularExpression, .caseInsensitive])
    }

    /// The document `<title>`, if any (trimmed) — a useful header for the extracted text.
    static func title(ofHTML html: String) -> String? {
        guard let t = HTMLUtil.firstGroup("<title[^>]*>(.*?)</title>", in: html) else { return nil }
        let clean = HTMLUtil.inlineText(t)
        return clean.isEmpty ? nil : clean
    }

    // MARK: - Whitespace + truncation (pure)

    /// Collapse runs of spaces within a line and runs of blank lines to a single break; trims the result.
    static func collapse(_ s: String) -> String {
        let lines = s.replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ") }
        var out: [String] = []
        var lastBlank = false
        for line in lines {
            let blank = line.isEmpty
            if blank && lastBlank { continue }
            out.append(line)
            lastBlank = blank
        }
        return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Cap the output length, appending an honest `[truncated]` marker when we cut.
    static func truncate(_ s: String, to max: Int) -> String {
        guard s.count > max else { return s }
        let idx = s.index(s.startIndex, offsetBy: max)
        return String(s[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n[truncated]"
    }
}
