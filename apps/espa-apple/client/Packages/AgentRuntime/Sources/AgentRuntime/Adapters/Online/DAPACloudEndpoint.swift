// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation

public enum DAPACloudEndpoint {
    /// Only the selected official endpoint receives its provider-specific headers.
    public static func addProviderHeaders(to request: inout URLRequest) {
        switch request.url?.host?.lowercased() {
        case "api.anthropic.com":
            request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        case "generativelanguage.googleapis.com":
            request.setValue("dapa-oai/0.2.0", forHTTPHeaderField: "x-goog-api-client")
        default: break
        }
    }

    public static func normalized(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.contains("\\"), !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              var url = URLComponents(string: value), url.scheme?.lowercased() == "https",
              let rawHost = url.host?.lowercased(), !rawHost.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.port == nil || (1...65535).contains(url.port!) else { return nil }
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !["rakazo.com", "rakazo.app"].contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return nil }
        url.scheme = "https"; url.host = host
        while url.path.hasSuffix("/") { url.path.removeLast() }
        return url.string
    }
}
