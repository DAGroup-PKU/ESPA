// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import Foundation

enum NativeChatNavigationDirection: Int {
    case back = -1
    case forward = 1
}

/// The conversations visited in one window, in visit order.
struct NativeChatNavigationHistory {
    private static let limit = 100
    private var visits: [UUID] = []
    private var cursor = -1

    mutating func record(_ id: UUID) {
        guard !visits.indices.contains(cursor) || visits[cursor] != id else { return }
        visits.removeSubrange((cursor + 1)..<visits.count)
        visits.append(id)
        if visits.count > Self.limit { visits.removeFirst() }
        cursor = visits.count - 1
    }

    func canMove(_ direction: NativeChatNavigationDirection, from active: UUID?,
                 available: (UUID) -> Bool) -> Bool {
        nextIndex(direction, from: active, available: available) != nil
    }

    mutating func move(_ direction: NativeChatNavigationDirection, from active: UUID?,
                       available: (UUID) -> Bool) -> UUID? {
        guard let next = nextIndex(direction, from: active, available: available) else { return nil }
        cursor = next
        return visits[next]
    }

    private func nextIndex(_ direction: NativeChatNavigationDirection, from active: UUID?,
                           available: (UUID) -> Bool) -> Int? {
        let stride = direction.rawValue
        var next = cursor + stride
        while visits.indices.contains(next) {
            let id = visits[next]
            if id != active, available(id) { return next }
            next += stride
        }
        return nil
    }
}
