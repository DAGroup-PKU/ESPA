// SPDX-License-Identifier: MIT
#if os(macOS)
import SwiftUI
import MobileLLMUI

@MainActor
struct MacModelViewProvider: MacModelViews {
    let container: AppContainer

    func management() -> AnyView {
        AnyView(MacModelManagementView(container: container))
    }

    func switcher(onOpenModels: @escaping () -> Void) -> AnyView {
        AnyView(MacModelSwitcherView(container: container, onOpenModels: onOpenModels))
    }

    func budget() -> AnyView {
        AnyView(MacEngineBudgetView())
    }

    func accounts() -> AnyView {
        AnyView(MacOnlineServicesView(settings: container.settings, store: container.openAICredentials))
    }
}
#endif
