// SPDX-License-Identifier: MIT
#if os(macOS)
import SwiftUI

@MainActor
public protocol MacModelViews: Sendable {
    func management() -> AnyView
    func switcher(onOpenModels: @escaping () -> Void) -> AnyView
    func budget() -> AnyView
    func accounts() -> AnyView
}

private struct MacModelViewsKey: EnvironmentKey {
    static let defaultValue: (any MacModelViews)? = nil
}

public extension EnvironmentValues {
    var macModelViews: (any MacModelViews)? {
        get { self[MacModelViewsKey.self] }
        set { self[MacModelViewsKey.self] = newValue }
    }
}
#endif
