// SPDX-License-Identifier: MIT
#if os(macOS)
import AppUI
import MobileLLMUI
import SwiftUI

struct MacRunWebControl: View {
    let options: MacRunWebOptions

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                options.toggle
                if let chat = options.chat, let workspaceID = chat.nativeWorkspace.workspaceID, options.supportsWebPolicy {
                    MailAccountControl(chat: chat, workspaceID: workspaceID, options: options)
                        .id(workspaceID)
                }
            }
            Text(interfaceText("此开关适用于 EPSA、本机 Bot 和工作台。ESPA-Chat 单独设置联网。"))
            if options.supportsWebPolicy {
                if options.supportsMultiSource && (!options.isEnabled || options.multiSourceAllowed) {
                    if options.supportsParallel && (!options.isEnabled || options.parallelAllowed) {
                        Text(interfaceText("开启后，普通对话和工作台的通用搜索会将搜索词同时发给必应中国和 360 搜索。结果不足时依次补查搜狗、Exa、Parallel、Mwmbl、Tavily、Firecrawl。"))
                            .accessibilityIdentifier("chat.web-providers")
                    } else {
                        Text(interfaceText("普通对话和工作台的通用搜索按需依次查询必应中国、360 搜索、搜狗、Exa、Parallel、Mwmbl、Tavily、Firecrawl。"))
                            .accessibilityIdentifier("chat.web-providers")
                    }
                    Text(interfaceText("读取原文会访问来源网站。本机 Bot 继续使用原搜索服务。"))
                } else if options.supportsParallel && (!options.isEnabled || options.parallelAllowed) {
                    Text(interfaceText("EPSA 可将同一搜索词同时发送给 Tavily、Exa、Parallel、Firecrawl。读取原文会访问对应网站。"))
                        .accessibilityIdentifier("chat.web-providers")
                } else {
                    options.sequentialDisclosure
                    if options.supportsParallel && !options.supportsMultiSource { Text(interfaceText("当前按需依次搜索。重新打开联网开关后，EPSA 可将同一搜索词同时发送给这四家。")) }
                }
                if options.isEnabled {
                    if options.supportsMultiSource && !options.multiSourceAllowed {
                        Text(interfaceText("当前保留原授权。关闭后可查看并开启新版多源搜索。"))
                    }
                    Text(interfaceText("在消息开头输入“中文搜索：”可仅本轮改用必应中国和 360 搜索。开启并行时两家同时收到关键词。"))
                        .accessibilityIdentifier("chat.web-chinese-search")
                    if options.multiSourceAllowed {
                        Text(interfaceText("输入“联网搜索：关键词”或“多源搜索：关键词”列出链接。“搜索并拟稿：”只写草稿。"))
                    } else {
                        Text(interfaceText("输入“联网搜索：关键词”列出链接。使用“多源搜索：”时，结果不足会把关键词发给必应中国、360、搜狗和 Mwmbl。“搜索并拟稿：”只写草稿。"))
                    }
                    Text(interfaceText("输入“浏览器操作：”调用独立浏览器，按提示核对网址与操作，登录时请亲自接管。使用“微信发送：”“腾讯会议：”或“预约会议并转微信：”发起对应操作，逐项确认。"))
                    Text(interfaceText("联网跟随 Mac 网络。若已设置本机 HTTPS 代理，代理可解析并访问目标网站。"))
                        .accessibilityIdentifier("chat.web-proxy-disclosure")
                }
            } else if options.isEnabled {
                Text(interfaceText("当前 Mac 服务不支持跟随 Mac 网络。请更新服务或关闭联网后发送。"))
            }
        }
        .scaledFont(.caption)
        .foregroundStyle(Theme.textSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct MailAccountControl: View {
    let chat: ChatStore
    let workspaceID: String
    let options: MacRunWebOptions
    @Environment(\.macServiceAccounts) private var serviceAccounts
    @State private var managing = false
    private var workspace: NativeChatWorkspace { chat.nativeWorkspace }
    private var webmail: Bool {
        workspace.chatOperations.contains("mail_send") && workspace.chatMailAccountsVersion == 1 &&
            workspace.manageMailAccounts != nil
    }

    @ViewBuilder
    var body: some View {
        if workspace.smtpSelected || (serviceAccounts != nil && workspace.manageServiceAccounts != nil) {
            Menu {
                Button(interfaceText("SMTP（网易、QQ、Gmail）")) { workspace.selectSMTP(true) }
                Button(interfaceText("网页邮箱")) { workspace.selectSMTP(false) }
                    .disabled(!webmail)
                if workspace.smtpSelected, let verified = workspace.activeMailAccounts,
                   verified.smtpVerificationID != nil, verified.matches(workspace: workspaceID),
                   let sender = verified.accounts.first?.email {
                    Divider()
                    Button(interfaceText("填写给自己的自测草稿")) {
                        guard chat.draft.isEmpty, workspace.smtpSelected,
                              workspace.activeMailAccounts == verified, verified.matches(workspace: workspaceID) else { return }
                        chat.draft = "给 \(sender) 发邮件，主题是 ESPA P8 投递测试，正文是 这是一封本机邮箱投递测试邮件。"
                    }
                    .disabled(!chat.draft.isEmpty || !options.isEnabled)
                    .accessibilityIdentifier("mail.smtp.self-test-draft")
                }
            } label: {
                Text(workspace.smtpSelected ? "SMTP" : (webmail ? interfaceText("网页邮箱") : interfaceText("发件渠道")))
            }
            .fixedSize()
            .controlSize(.small)
            .accessibilityIdentifier("mail.channel")
        }
        if workspace.smtpSelected {
            Button { managing = true } label: {
                Label {
                    Text(verbatim: workspace.activeMailAccounts?.accounts.first?.email ?? interfaceText("待核验"))
                        .lineLimit(1).truncationMode(.middle).privacySensitive()
                } icon: { Image(systemName: "envelope") }
            }
            .controlSize(.small)
            .disabled(serviceAccounts == nil || workspace.manageServiceAccounts == nil)
            .accessibilityIdentifier("mail.smtp.open")
            .onChange(of: chat.activeID) { _, _ in managing = false }
            .sheet(isPresented: $managing) { serviceAccounts?(workspace, workspaceID) }
        } else if webmail {
            webmailButton
        }
    }

    private var webmailButton: some View {
        Button {
            managing = true
        } label: {
            HStack {
                Label(interfaceText("发件账号"), systemImage: "envelope")
                if let id = chat.mailAccountID {
                    let email = workspace.mailAccounts?.accounts.first { $0.id == id && $0.isValid }?.email
                    Text(verbatim: email ?? interfaceText("请重新选择"))
                        .lineLimit(1).truncationMode(.middle).privacySensitive()
                }
            }
        }
        .controlSize(.small)
        .accessibilityIdentifier("mail.account.open")
        .onChange(of: chat.activeID) { _, _ in managing = false }
        .sheet(isPresented: $managing) {
            MailAccountSheet(chat: chat, workspaceID: workspaceID, options: options)
        }
    }
}

private struct MailAccountSheet: View {
    let chat: ChatStore
    let workspaceID: String
    let options: MacRunWebOptions
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var waiting = false
    @State private var loaded = false
    @State private var closed = false
    @State private var message: String?
    @State private var removing: NativeMailAccount?

    private var snapshot: NativeMailAccounts? {
        guard loaded, let current = chat.nativeWorkspace.mailAccounts, current.workspaceId == workspaceID else { return nil }
        return current
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(interfaceText("发件账号"), systemImage: "envelope")
                    .scaledFont(.title2)
                Spacer()
                if waiting { ProgressView().controlSize(.small) }
            }
            ViewThatFits(in: .vertical) {
                accountDetails.fixedSize(horizontal: false, vertical: true)
                ScrollView { accountDetails.padding(.trailing, 8) }
            }
            .frame(maxHeight: 420)
            Divider()
            HStack {
                Text(interfaceText("未指定发件人时使用默认邮箱。本轮选择只用于下一次发信。"))
                    .fixedSize(horizontal: false, vertical: true)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(interfaceText("关闭"), action: { dismiss() })
                    .accessibilityIdentifier("mail.account.close")
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 568)
        .task { await request(.list) }
        .onDisappear {
            closed = true
            if chat.nativeWorkspace.workspaceID == workspaceID { chat.cancelMailLogin() }
        }
        .confirmationDialog(interfaceText("要从这台 Mac 移除发件邮箱吗？"), isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { account in
            Button(interfaceText("移除账号"), role: .destructive) { perform(.remove(account.id)) }
        } message: { account in
            Text(verbatim: account.email)
        }
    }

    private var accountDetails: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text(interfaceText("请在独立邮箱窗口中亲自登录。停留在登录页表示尚未登录。进入收件箱后再核验账号。"))
                Text(interfaceText("核验和发送时会短暂打开新窗口，操作结束后自动关闭。每封邮件仍需你单独确认。"))
                    .scaledFont(.callout)
                    .foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(interfaceText("如遇“还原钥匙串”提示，请立即取消并停止登录。请勿在聊天中输入密码、验证码或授权码。"))
            }
            .padding(10)
            .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            if !options.isEnabled {
                Text(interfaceText("登录和核验需要先开启普通聊天联网。草稿会保留。"))
                    .accessibilityIdentifier("mail.account.offline")
            }
            if let message {
                Text(verbatim: message).foregroundStyle(.red)
                    .accessibilityIdentifier("mail.account.error")
            }
            if let snapshot {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    VStack(alignment: .leading, spacing: 12) {
                        if let login = snapshot.login {
                            pending(login)
                        } else {
                            addAccount
                            if !snapshot.accounts.isEmpty { accountList(snapshot) }
                            if let id = chat.mailAccountID, !snapshot.accounts.contains(where: { $0.id == id }) {
                                HStack {
                                    Text(interfaceText("原发件账号已移除。请重新选择，或取消本轮选择后使用默认邮箱。"))
                                        .fixedSize(horizontal: false, vertical: true)
                                    Button(interfaceText("取消本轮选择")) { chat.mailAccountID = nil }
                                        .accessibilityIdentifier("mail.account.clear-missing")
                                }
                            }
                        }
                    }
                    .disabled(waiting)
                }
            } else if !waiting {
                Button(interfaceText("刷新"), action: { perform(.list) })
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var addAccount: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(interfaceText("仅支持 126.com、163.com 和 yeah.net 个人邮箱。"))
                .scaledFont(.callout)
            HStack {
                TextField(interfaceText("邮箱地址"), text: $address)
                    .accessibilityIdentifier("mail.account.email")
                Button(interfaceText("本人登录")) { perform(.login(address)) }
                    .disabled(!options.isEnabled || !NativeMailAccounts.validEmail(address.lowercased()))
                    .accessibilityIdentifier("mail.account.login")
            }
        }
    }

    private func pending(_ login: NativeMailLogin) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: login.email).bold()
            if login.isValid {
                expiry(login.expiresAt)
            }
            Text(interfaceText(login.isValid
                ? "看到收件箱后，请保持邮箱窗口打开，回到 ESPA 点“核验账号”。"
                : "登录已过期。请取消后重新登录。"))
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(interfaceText("核验账号")) { perform(.verify(login.id)) }
                    .disabled(!options.isEnabled || !login.isValid)
                    .accessibilityIdentifier("mail.account.verify")
                Button(interfaceText("取消登录")) { perform(.cancel(login.id)) }
                    .accessibilityIdentifier("mail.account.cancel")
            }
        }
    }

    private func accountList(_ snapshot: NativeMailAccounts) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(snapshot.accounts.enumerated()), id: \.element.id) { index, account in
                let key = "mail.account.\(index)"
                let selected = chat.mailAccountID == account.id
                Divider()
                HStack {
                    Text(verbatim: account.email).bold()
                    Spacer()
                    if account.isValid { expiry(account.expiresAt) }
                    if snapshot.defaultId == account.id {
                        Text(interfaceText("默认")).accessibilityIdentifier(key + ".is-default")
                    }
                    if !account.isValid {
                        Text(interfaceText("请重新登录")).accessibilityIdentifier(key + ".expired")
                    }
                }
                HStack {
                    Button(interfaceText(selected ? "取消本轮选择" : "本轮使用")) {
                        chat.mailAccountID = selected ? nil : account.id
                    }
                    .disabled(!selected && !account.isValid)
                    .accessibilityIdentifier(key + ".use")
                    Button(interfaceText("设为默认")) { perform(.setDefault(account.id)) }
                        .disabled(!account.isValid || snapshot.defaultId == account.id)
                        .accessibilityIdentifier(key + ".default")
                    Button(interfaceText("重新登录")) { perform(.login(account.email)) }
                        .disabled(!options.isEnabled)
                        .accessibilityIdentifier(key + ".reauth")
                    Spacer()
                    Button(interfaceText("退出")) { perform(.logout(account.id)) }
                        .disabled(account.expiresAt == 0)
                        .accessibilityIdentifier(key + ".logout")
                    Button(interfaceText("移除"), role: .destructive) { removing = account }
                        .accessibilityIdentifier(key + ".remove")
                }
                .controlSize(.small)
            }
        }
    }

    private func expiry(_ milliseconds: Int64) -> some View {
        let date = Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
        return Text(interfaceText("有效期至 \(date.formatted(date: .abbreviated, time: .shortened))"))
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
    }

    private func perform(_ command: NativeMailCommand) {
        Task { await request(command) }
    }

    private func request(_ command: NativeMailCommand) async {
        guard !closed, !waiting, workspaceID == chat.nativeWorkspace.workspaceID,
              let manage = chat.nativeWorkspace.manageMailAccounts else { return }
        waiting = true
        message = nil
        defer { waiting = false }
        do {
            _ = try await manage(command)
            loaded = true
            if case .login = command { address = "" }
        } catch {
            message = (error as? LocalizedError)?.errorDescription ??
                interfaceText("无法核验当前邮箱状态。请刷新后重试，草稿会保留。")
            loaded = false
        }
    }
}
#endif
