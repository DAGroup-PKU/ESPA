// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Foundation

public struct NearbyRouteCache<Preference: Equatable> {
    public struct Entry {
        fileprivate let id = UUID()
        public let invitation: NearbyInvitation
        let preference: Preference
        public let url: URL
        let checkedAt: Date
    }

    public private(set) var current: Entry?

    public init() {}

    public func reusableURL(for invitation: NearbyInvitation, preference: Preference, now: Date = Date()) -> URL? {
        guard let current, current.invitation == invitation, current.preference == preference,
              now.timeIntervalSince(current.checkedAt) < 15 else { return nil }
        return current.url
    }

    public mutating func remember(_ url: URL, invitation: NearbyInvitation, preference: Preference, now: Date = Date()) {
        current = Entry(invitation: invitation, preference: preference, url: url, checkedAt: now)
    }

    public mutating func clear() { current = nil }

    public func routeID(for request: URLRequest) -> UUID? {
        guard let current, let url = request.url,
              request.value(forHTTPHeaderField: "Origin") == NearbyInvitation.origin,
              url.scheme == current.url.scheme, url.host == current.url.host, url.port == current.url.port else { return nil }
        return current.id
    }

    public mutating func recordTransportFailure(_ error: Error, routeID: UUID?) {
        guard let routeID, current?.id == routeID, let code = (error as? URLError)?.code else { return }
        switch code {
        case .timedOut, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
             .networkConnectionLost, .notConnectedToInternet:
            clear()
        default:
            break
        }
    }

    @MainActor
    public func perform<Value>(_ request: URLRequest, using attempt: @MainActor (URLRequest) async throws -> Value,
                               onFailure: (Error, UUID?) -> Void) async rethrows -> Value {
        let id = routeID(for: request)
        do { return try await attempt(request) }
        catch {
            onFailure(error, id)
            throw error
        }
    }
}
