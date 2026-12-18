// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#if os(iOS)
import UIKit

/// Model inference runs with ESPA visible. Only the short observation and input
/// intervals need a UIKit background task while another app owns the screen.
@MainActor public final class PhoneControlRuntime {
    public static let shared = PhoneControlRuntime()
    public private(set) var running = false
    public var releaseModel: (@MainActor () -> Void)?
    private var transition = UIBackgroundTaskIdentifier.invalid
    private var cancel: (@MainActor () -> Void)?

    func run(cancel: @escaping @MainActor () -> Void,
             operation: @escaping @MainActor () async -> Void) throws {
        guard !running, UIApplication.shared.applicationState != .background else {
            throw PhoneControlMailbox.Failure(message: "请回到 ESPA 后开始手机任务。")
        }
        running = true
        self.cancel = cancel
        let previousIdle = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        Task { @MainActor in
            await operation()
            endTransition()
            self.cancel = nil
            running = false
            UIApplication.shared.isIdleTimerDisabled = previousIdle
            if UIApplication.shared.applicationState == .background { releaseModel?() }
        }
    }

    func beginTransition() throws {
        guard transition == .invalid else { return }
        transition = UIApplication.shared.beginBackgroundTask(withName: "ESPA 读取与操作目标 App") {
            Task { @MainActor in
                self.cancel?()
                self.endTransition()
            }
        }
        guard transition != .invalid else {
            throw PhoneControlMailbox.Failure(message: "iOS 暂时无法为这次切换 App 提供执行时间。")
        }
    }

    func endTransition() {
        guard transition != .invalid else { return }
        UIApplication.shared.endBackgroundTask(transition)
        transition = .invalid
    }
}
#endif
