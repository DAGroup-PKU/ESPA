// SPDX-License-Identifier: MIT

import AgentContracts
import Foundation

/// One chat turn's bounded previews. Credentials and unrecognized URL parameters stay out of history.
@MainActor
final class WebsiteTrafficCapture {
    @TaskLocal static var current: WebsiteTrafficCapture?

    private static let visibleParameters: Set<String> = [
        "q", "query", "search", "wd", "w", "srsearch", "date", "dates", "limit", "period", "range", "sort"
    ]
    private(set) var traffic = ChatTransferRecord.WebsiteTraffic()
    private let onChange: (ChatTransferRecord.WebsiteTraffic) -> Void

    init(onChange: @escaping (ChatTransferRecord.WebsiteTraffic) -> Void = { _ in }) {
        self.onChange = onChange
    }

    func request(_ url: URL, method: String = "GET", query: String? = nil, bodyBytes: Int? = nil) {
        guard let origin = Self.origin(of: url) else { return }
        let parameters = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let fields = parameters.compactMap { item -> String? in
            guard Self.visibleParameters.contains(item.name.lowercased()), let value = item.value else { return nil }
            return "\(item.name) = \(value)"
        }
        let details = ([query].compactMap { $0 } + fields).joined(separator: "\n")
        append(.init(kind: .request, site: origin, title: method, text: Self.preview(details, limit: 400),
                     bytes: bodyBytes))
    }

    func response(from url: URL, status: Int? = nil, bodyBytes: Int? = nil) {
        guard let origin = Self.origin(of: url) else { return }
        let title = status.map { "HTTP \($0)" } ?? "已读取网页"
        append(.init(kind: .response, site: origin, title: title, bytes: bodyBytes))
    }

    func sources(_ sources: [NativeWebSearchEvidence.Source]) {
        for source in sources {
            guard let url = URL(string: source.url), let origin = Self.origin(of: url) else { continue }
            let title = Self.preview(source.title, limit: 140) ?? origin
            let body = source.basis == .searchIndex
                ? "搜索摘要 · 未核实正文\n" + source.excerpt : source.excerpt
            let excerpt = Self.preview(body, limit: 420)
            guard !traffic.entries.contains(where: {
                $0.kind == .excerpt && $0.site == origin && $0.title == title && $0.text == excerpt
            }) else { continue }
            append(.init(kind: .excerpt, site: origin, title: title, text: excerpt))
        }
    }

    private func append(_ entry: ChatTransferRecord.WebsiteTraffic.Entry) {
        let cap = entry.kind == .excerpt ? 8 : 16
        if traffic.entries.lazy.filter({ $0.kind == entry.kind }).count >= cap {
            guard !traffic.omittedEntries else { return }
            traffic.omittedEntries = true
        } else {
            traffic.entries.append(entry)
        }
        onChange(traffic)
    }

    private static func origin(of url: URL) -> String? {
        guard ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.user == nil, url.password == nil, let host = url.host else { return nil }
        return host + (url.port.map { ":\($0)" } ?? "")
    }

    private static func preview(_ value: String, limit: Int) -> String? {
        let scalars = value.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
        }
        let clean = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        var masker = PrivacyMasker(destination: .monitor)
        return String(masker.mask(clean, source: .toolResult).prefix(limit))
    }
}
