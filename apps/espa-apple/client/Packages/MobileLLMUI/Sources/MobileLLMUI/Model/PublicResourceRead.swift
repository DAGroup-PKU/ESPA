// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import Foundation

struct PublicResourceRead {
    typealias Download = @Sendable (URLComponents) async throws -> Data
    let data: Data
    let mirror: String?

    /// The caller supplies an allowlisted mirror of the same public resource. Preserve the path
    /// and parameters, and retry only transport or server failures, not a publisher's 4xx answer.
    static func fetch(_ primary: URLComponents, mirrorHost: String, download: Download) async throws -> Self {
        do {
            return try await .init(data: download(primary), mirror: nil)
        } catch {
            try Task.checkCancellation()
            if let status = error as? PhoneWebSearch.PublicHTTPStatus {
                guard (500...599).contains(status.code) else { throw error }
            } else {
                guard let code = (error as? URLError)?.code,
                      [.timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .networkConnectionLost].contains(code)
                else { throw error }
            }
            var mirror = primary
            mirror.host = mirrorHost
            return try await .init(data: download(mirror), mirror: mirrorHost)
        }
    }
}
