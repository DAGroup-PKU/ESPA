// SPDX-License-Identifier: MIT
import AppUI
import ImageIO
import SwiftUI

/// Only the user-selected link opens the network. Icons come from the saved reply.
struct ChatSourceLinks: View {
    let citations: [NativeWebCitation]
    var inline = false
    var summaryOnly = false
    var allSources: [NativeWebCitation]? = nil
    @State private var expanded = false

    private var limit: Int { summaryOnly ? 0 : inline ? 3 : 4 }

    var body: some View {
        HStack(spacing: 5) {
            ForEach(citations.prefix(limit)) { item in
                sourceLink(item, detailed: false)
            }
            if !inline || citations.count > limit {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 4) {
                        if summaryOnly { Image(systemName: "link") }
                        if !summaryOnly && citations.count > limit {
                            Text(verbatim: "+\(citations.count - limit)")
                        }
                        if !inline { Text(interfaceText("参考来源")) }
                        if summaryOnly { Text(verbatim: "\(citations.count)") }
                        Image(systemName: "chevron.down").imageScale(.small)
                    }
                    .padding(.horizontal, 5)
                    .frame(minHeight: 26)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.textSecondary)
                .accessibilityIdentifier("assistant.sources")
                .popover(isPresented: $expanded) {
                    VStack(alignment: .leading, spacing: Theme.Space.sm) {
                        Text(interfaceText("参考来源")).fontWeight(.semibold)
                        ScrollView {
                            VStack(alignment: .leading, spacing: Theme.Space.md) {
                                ForEach(citations) { sourceLink($0, detailed: true) }
                            }
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .frame(maxHeight: min(350, CGFloat(citations.count) * 56))
                    }
                    .frame(width: 330)
                    .padding()
                }
            }
        }
        .scaledFont(.caption)
    }

    private func icon(_ item: NativeWebCitation) -> CGImage? {
        guard let encoded = item.detail?.icon, encoded.utf8.count <= 32768,
              let bytes = Data(base64Encoded: encoded), bytes.count <= 24576,
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let type = CGImageSourceGetType(source) as String?, ["public.png", "com.microsoft.ico"].contains(type),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, (1...512).contains(width),
              let height = props[kCGImagePropertyPixelHeight] as? Int, (1...512).contains(height)
        else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 40,
        ] as CFDictionary)
    }

    @ViewBuilder private func sourceLink(_ item: NativeWebCitation, detailed: Bool) -> some View {
        if let link = item.destination, let host = link.host {
            let site = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            let basis = item.kind == "page" ? interfaceText("网页原文") : interfaceText("搜索摘要")
            let references = allSources ?? citations
            let index = (references.firstIndex(of: item) ?? 0) + 1
            let repeated = references.filter { $0.destination?.host == host }.count > 1
            let title = item.detail?.title ?? site
            let hint = [title, item.detail?.excerpt, basis, item.url].compactMap { $0 }.joined(separator: "\n")
            Link(destination: link) {
                HStack(spacing: detailed ? 8 : 4) {
                    if let image = icon(item) {
                        Image(decorative: image, scale: 2)
                            .resizable().scaledToFit().frame(width: 16, height: 16)
                    } else {
                        Text(verbatim: String(site.prefix(1)).uppercased())
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .frame(width: 18, height: 18)
                            .background(Theme.textSecondary.opacity(0.12), in: Circle())
                    }
                    if detailed {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            Text(verbatim: basis + " · " + site + link.path)
                                .foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.right").foregroundStyle(Theme.textSecondary)
                    } else if repeated {
                        let distinguish = references.filter {
                            $0.destination?.lastPathComponent.prefix(12) == link.lastPathComponent.prefix(12)
                        }.count == 1
                        Text(verbatim: distinguish && !link.lastPathComponent.isEmpty ? String(link.lastPathComponent.prefix(12)) : "\(index)")
                            .lineLimit(1)
                    } else if citations.count <= 2 {
                        Text(verbatim: site).lineLimit(1).truncationMode(.middle)
                    }
                }
                .padding(.horizontal, detailed ? 0 : 7)
                .padding(.vertical, detailed ? 0 : 3)
                .background(Theme.textSecondary.opacity(detailed ? 0 : 0.09), in: Capsule())
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(hint)
            .accessibilityLabel(Text(verbatim: "\(index) · \(site) · \(basis)"))
            .accessibilityValue(Text(verbatim: item.url))
            .accessibilityIdentifier("assistant.source.\(index)")
            .contextMenu {
                Button(interfaceText("复制链接"), systemImage: "link") { Clipboard.copy(item.url) }
            }
        }
    }
}

