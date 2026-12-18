// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#if os(macOS)
import SwiftUI
import DAPACore
import AppUI

/// Reads permission metadata only. Each system prompt requires a separate user action.
struct HostAppPermissionsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var apps: [HostAppPermission] = []
    @State private var busy = false
    @State private var message: String?
    @State private var failureCode: String?
    @State private var task: Task<Void, Never>?
    private var runtime: BundledHostRuntime? { BundledHostRuntime.find(resources: Bundle.main.resourceURL) }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 18) {
                Label(interfaceText("让 PA 使用这台 Mac 的应用"), systemImage: "hand.raised.circle")
                    .scaledFont(.title2, weight: .bold)
                Text(interfaceText("先为需要的应用点击授权，再到工作台的 Apps 中连接。这里只检查权限，不读取邮件、日历或提醒内容，也不会自动发送或创建内容。"))
                    .foregroundStyle(Theme.textSecondary)
                ForEach(HostAppPermission.App.allCases, id: \.self) { id in
                    let item = apps.first { $0.id == id }
                    HStack(spacing: 14) {
                        Image(systemName: icon(id)).foregroundStyle(Theme.accent).frame(width: 28)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(name(id)).scaledFont(.headline)
                            Text(label(item?.status)).scaledFont(.callout).foregroundStyle(Theme.textSecondary)
                            if let detail = item?.message { Text(detail).scaledFont(.caption).foregroundStyle(Theme.textSecondary) }
                        }
                        Spacer()
                        if item?.status == .pending { ProgressView().controlSize(.small) }
                        else if item?.status == .allowed { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent) }
                        else if item?.status == .denied {
                            Link(interfaceText("系统设置"), destination: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
                        } else {
                            Button(interfaceText("授权 \(name(id))")) { run(request: id) }
                                .buttonStyle(.borderedProminent).disabled(busy || item == nil)
                                .accessibilityIdentifier("dapa.authorize-\(id.rawValue)")
                        }
                    }.padding(14).background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
                }
                Text(interfaceText("macOS 会弹出正常的系统授权框，请在这台 Mac 上选择。若之前拒绝，请到 系统设置 → 隐私与安全性 → 自动化 中允许 DAPA Mac Control 访问相应应用。辅助功能和屏幕录制仍需在使用桌面操作时单独授权。"))
                    .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                if let message { Text(message).scaledFont(.callout).foregroundStyle(Theme.textSecondary) }
                if failureCode == "permissions_setup_required" {
                    Text(interfaceText("当前工作台使用较早的连接组件。更新只替换 ESPA 管理的本机组件，不更改工作台数据库或 Docker 服务。"))
                        .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                    Button(interfaceText("更新本机连接组件")) { run(updateComponents: true) }
                        .buttonStyle(.borderedProminent).disabled(busy)
                        .accessibilityIdentifier("dapa.update-host-components")
                }
                HStack {
                    Button(interfaceText("刷新权限状态")) { run() }.disabled(busy)
                    if busy { ProgressView().controlSize(.small) }
                }
                Spacer(minLength: 0)
            }.padding(24)
                .navigationTitle(interfaceText("Mac 应用权限"))
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button(interfaceText("完成")) { dismiss() } } }
        }.frame(minWidth: 680, minHeight: 580).tint(Theme.accent)
            .onAppear { run() }
            .onDisappear { task?.cancel() }
    }

    private func name(_ id: HostAppPermission.App) -> String {
        switch id { case .mail: "邮件"; case .calendar: "日历"; case .reminders: "提醒事项" }
    }
    private func icon(_ id: HostAppPermission.App) -> String {
        switch id { case .mail: "envelope"; case .calendar: "calendar"; case .reminders: "checklist" }
    }
    private func label(_ status: HostAppPermission.Status?) -> String {
        switch status {
        case .allowed: interfaceText("已允许")
        case .denied: interfaceText("已拒绝，请到系统设置调整")
        case .notDetermined: interfaceText("尚未授权")
        case .pending: interfaceText("请在这台 Mac 上完成系统授权")
        case .error: interfaceText("暂时无法确认权限，可重新检查")
        case nil: interfaceText("正在检查…")
        }
    }
    private func run(request: HostAppPermission.App? = nil, updateComponents: Bool = false) {
        guard !busy, let runtime else { return }
        busy = true; message = nil; failureCode = nil
        task = Task { @MainActor in
            defer { busy = false }
            do {
                var command: BundledHostRuntime.Command = updateComponents ? .helpersUpdate : (request == nil ? .permissionsStatus : .permissionsRequest)
                for attempt in 0..<75 {
                    var succeeded = false
                    for try await event in runtime.events(for: command, permissionApp: command == .permissionsRequest ? request : nil) {
                        try Task.checkCancellation()
                        if let text = event.message { message = text }
                        if event.ok == false { failureCode = event.code; message = event.message ?? "无法读取主机权限，请先启动本机工作台。" }
                        if event.ok == true && command == .helpersUpdate { succeeded = true }
                        if event.ok == true, let updated = event.apps {
                            for item in updated {
                                apps.removeAll { $0.id == item.id }; apps.append(item)
                            }
                            succeeded = true
                        }
                    }
                    guard succeeded else { return }
                    if command == .helpersUpdate {
                        message = "连接组件已更新，正在检查权限…"
                        command = .permissionsStatus
                        continue
                    }
                    guard apps.contains(where: { $0.status == .pending }) else { return }
                    if attempt == 74 { message = "授权尚未完成。请查看这台 Mac 上的系统提示，完成后刷新状态。"; return }
                    try await Task.sleep(for: .seconds(2))
                    command = .permissionsStatus
                }
            } catch is CancellationError { }
            catch { message = error.localizedDescription }
        }
    }
}
#endif
