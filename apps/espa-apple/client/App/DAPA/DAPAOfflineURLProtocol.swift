// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation

/// A second boundary for native agent HTTP requests, including restored runs.
/// Model acquisition and the explicitly connected WKWebView use separate sessions.
final class DAPAOfflineURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DAPAOfflineURLProtocol.self]
        return URLSession(configuration: configuration)
    }
}
