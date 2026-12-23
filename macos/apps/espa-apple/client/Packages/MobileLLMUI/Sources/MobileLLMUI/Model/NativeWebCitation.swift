// SPDX-License-Identifier: MIT
import Foundation

/// An exact destination chosen by the host after reviewing the final answer.
/// The text of a reply, including Markdown, can never supply a source badge.
public struct NativeWebCitation: Codable, Sendable, Equatable, Identifiable {
    let url: String
    let kind: String

    public struct Detail: Codable, Equatable, Sendable {
        let paragraphs: [Int]
        let title: String?
        let excerpt: String?
        let icon: String?

        func safe(for count: Int) -> Bool {
            !paragraphs.isEmpty && paragraphs.count <= 16 &&
            Set(paragraphs).count == paragraphs.count && paragraphs.allSatisfy { (0..<count).contains($0) } &&
            (title?.utf8.count ?? 0) <= 400 && (excerpt?.utf8.count ?? 0) <= 640 &&
            (icon?.utf8.count ?? 0) <= 32768 &&
            [title, excerpt].compactMap { $0 }.allSatisfy {
                $0.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
            }
        }
    }

    var detail: Detail? = nil

    public static func attaching(_ details: [Detail]?, to links: [Self]?) -> [Self]? {
        guard let links, let details, links.count == details.count, links.count <= 12 else { return links }
        return zip(links, details).map { link, detail in
            var item = link
            item.detail = detail
            return item
        }
    }

    static func grouped(_ sources: [Self], answer: String) -> [(text: String, sources: [Self])]? {
        guard !sources.isEmpty, sources.allSatisfy({ $0.detail != nil }) else { return nil }
        let paragraphs = answer.components(separatedBy: "\n\n")
        guard paragraphs.count <= 20, !paragraphs.contains(""),
              sources.allSatisfy({ $0.detail?.safe(for: paragraphs.count) == true }) else { return nil }
        return paragraphs.enumerated().map { n, text in
            (text, sources.filter { $0.detail?.paragraphs.contains(n) == true })
        }
    }
    public var id: String { url }
    var destination: URL? {
        guard !url.contains("\\"), let safe = NativeWebSearchEvidence.publicWebURL(url),
              safe == url, let link = URL(string: safe), let host = link.host,
              NativeWebProgress.validSite(host), host.contains(".") else { return nil }
        return link
    }

    static func validated(_ candidates: [Self], for message: Message) -> [Self]? {
        guard (1...12).contains(candidates.count), message.role == .assistant, !message.answer.isEmpty,
              let record = message.transfer, record.id == message.id,
              record.state == .completed, record.executedOn == .mac else { return nil }
        var pages = Set<String>(), snippets = Set<String>()
        for step in record.steps where step.status == "done" && step.callID != nil && step.isApprovalProgress != true {
            guard let progress = step.webProgress, progress.valid(for: step.name) else { continue }
            switch step.name {
            case "web_fetch", "find_in_page": pages.formUnion(progress.sourceSites)
            case "web_search": snippets.formUnion(progress.sourceSites)
            default: break
            }
        }
        var seen = Set<String>()
        let sources = candidates.filter { item in
            guard let host = item.destination?.host,
                  (item.kind == "page" && pages.contains(host)) ||
                  (item.kind == "snippet" && snippets.contains(host)) else { return false }
            return seen.insert(item.url).inserted
        }
        guard !sources.isEmpty else { return nil }
        let count = message.answer.components(separatedBy: "\n\n").count
        return sources.map { item in
            var result = item
            if item.detail?.safe(for: count) != true || sources.count != candidates.count { result.detail = nil }
            return result
        }
    }
}

extension Message {
    var visibleWebCitations: [NativeWebCitation] {
        guard let webCitations else { return [] }
        return NativeWebCitation.validated(webCitations, for: self) ?? []
    }
}
