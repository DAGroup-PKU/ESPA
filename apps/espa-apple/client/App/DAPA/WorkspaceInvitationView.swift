// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import SwiftUI
import CoreImage.CIFilterBuiltins
import DAPACore
import AppUI

struct WorkspaceInvitationConfirmation: View {
    @Environment(\.dismiss) private var dismiss
    let invitation: WorkspaceInvitation
    let busy: Bool
    let connect: () -> Void

    private var pointsToThisPhone: Bool {
        #if os(iOS)
        invitation.endpoint.isLoopback
        #else
        false
        #endif
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Image(systemName: "network").scaledFont(.largeTitle).foregroundStyle(Theme.accent)
                    Text(interfaceText("连接这个工作台？")).scaledFont(.title2, weight: .bold)
                    Text(invitation.endpoint.displayName).scaledFont(.headline).textSelection(.enabled)
                        .accessibilityIdentifier("dapa.invitation-origin")
                    Text(interfaceText("请核对这是你信任的 ESPA 主机。邀请只含服务器地址，不包含账户、密码或登录凭据。连接后仍需使用工作台自己的登录方式。"))
                        .foregroundStyle(Theme.textSecondary)
                    Text(interfaceText("应用操作由工作台主机执行，使用主机上已授予的权限。"))
                        .scaledFont(.callout).foregroundStyle(Theme.textSecondary)
                    if WorkspaceSessionPolicy.persistentStoreID(for: invitation.endpoint,
                        explicitlyPaired: invitation.protectsPairing) != nil {
                        Text(interfaceText("手机配对登录最长保留 30 天。你可以在本机断开并清除登录，或从主机撤销设备权限。"))
                            .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                    }
                    if pointsToThisPhone {
                        Text(interfaceText("此邀请使用 localhost，指向 iPhone 自己。请在 Mac 上换成手机可访问的局域网、Tailscale 或 HTTPS 工作台地址后重新分享。"))
                            .scaledFont(.callout).foregroundStyle(.orange)
                    }
                    Button(interfaceText("确认连接"), action: connect).buttonStyle(.borderedProminent)
                        .disabled(busy || pointsToThisPhone)
                        .accessibilityIdentifier("dapa.invitation-confirm")
                    if busy { Text(interfaceText("请先等待当前任务结束。")).scaledFont(.caption).foregroundStyle(Theme.textSecondary) }
                }.padding(24).frame(maxWidth: 560).frame(maxWidth: .infinity)
            }
            .navigationTitle(interfaceText("工作台邀请"))
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(interfaceText("取消")) { dismiss() } } }
        }.tint(Theme.accent)
        #if os(macOS)
        .frame(minWidth: 540, minHeight: 480)
        #endif
    }
}

struct WorkspaceInvitationShare: View {
    @Environment(\.dismiss) private var dismiss
    let invitation: WorkspaceInvitation

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    Text(interfaceText("在 iPhone 上继续")).scaledFont(.title2, weight: .bold)
                    Text(interfaceText("先在 iPhone 安装 ESPA，再用系统相机扫描并核对地址。")).foregroundStyle(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                    WorkspaceInvitationQRCode(invitation: invitation)
                    Text(invitation.endpoint.displayName).scaledFont(.callout).textSelection(.enabled)
                    ShareLink(item: invitation.url) { Label(interfaceText("分享连接邀请"), systemImage: "square.and.arrow.up") }
                        .buttonStyle(.borderedProminent)
                    Text(interfaceText("二维码只包含工作台地址，不包含登录凭据。iPhone 需能通过同一网络、Tailscale 或 HTTPS 访问这台主机；连接后使用同一账户，任务与结果才会同步。"))
                        .scaledFont(.caption).foregroundStyle(Theme.textSecondary)
                }.padding(24).frame(maxWidth: 520).frame(maxWidth: .infinity)
            }
            .navigationTitle(interfaceText("连接 iPhone"))
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(interfaceText("完成")) { dismiss() } } }
        }.tint(Theme.accent)
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 560)
        #endif
    }
}

struct WorkspaceInvitationQRCode: View {
    let url: URL

    init(invitation: WorkspaceInvitation) { self.url = invitation.url }
    init(url: URL) { self.url = url }
    private var qrCode: CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        return CIContext().createCGImage(image, from: image.extent)
    }
    var body: some View {
        if let qrCode {
            Image(decorative: qrCode, scale: 1).interpolation(.none).resizable().scaledToFit()
                .frame(width: 220, height: 220).padding(18).background(.white)
                .accessibilityLabel(interfaceText("工作台连接邀请二维码"))
        }
    }
}
