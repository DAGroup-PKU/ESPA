// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import CryptoKit
import Foundation
import Security

public final class NearbyTLS: NSObject, URLSessionTaskDelegate, Sendable {
    public let fingerprint: String

    public init(fingerprint: String) {
        self.fingerprint = fingerprint
    }

    public func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                           completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let certificate = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
              Self.matches(certificate, fingerprint: fingerprint) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask,
                           willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                           completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    private static func matches(_ certificate: SecCertificate, fingerprint: String) -> Bool {
        let digest = SHA256.hash(data: SecCertificateCopyData(certificate) as Data)
        return digest.map { String(format: "%02x", $0) }.joined() == fingerprint
    }

    public static func probe(_ url: URL, fingerprint: String, timeout: TimeInterval = 3) async -> Bool {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration, delegate: NearbyTLS(fingerprint: fingerprint),
                                 delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url.appendingPathComponent("__dapa_native_probe"), timeoutInterval: timeout)
        request.setValue(NearbyInvitation.origin, forHTTPHeaderField: "Origin")
        do {
            let (body, response) = try await session.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200 &&
                body == Data(#"{"protocol":"nearby-1"}"#.utf8)
        } catch {
            return false
        }
    }
}
