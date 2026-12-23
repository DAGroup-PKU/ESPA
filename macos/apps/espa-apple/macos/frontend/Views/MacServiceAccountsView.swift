// SPDX-License-Identifier: MIT
#if os(macOS)
import AppUI
import MobileLLMUI
import SwiftUI

protocol MacServiceCredentialStore: Sendable {
    func contains(_ scope: LocalCredentialScope) async throws -> Bool
    func replace(_ value: Data, for scope: LocalCredentialScope) async throws
    func remove(_ scope: LocalCredentialScope) async throws
}

extension LocalServiceCredentials: MacServiceCredentialStore {}

@MainActor
struct MacServiceAccountActions {
    let workspace: NativeChatWorkspace
    let workspaceID: String
    let development: Bool
    private let vault: (any MacServiceCredentialStore)?

    init(workspace: NativeChatWorkspace, workspaceID: String) {
        let development = LocalServiceCredentials.isDevelopmentBuild
        let allowed = LocalServiceCredentials.storageEnabled(bundleIdentifier: Bundle.main.bundleIdentifier,
                                                            development: development)
        self.init(workspace: workspace, workspaceID: workspaceID,
                  vault: (allowed || LocalServiceCredentials.sessionOnly) ? LocalServiceCredentials.shared : nil,
                  development: development && !LocalServiceCredentials.sessionOnly)
    }

    init(workspace: NativeChatWorkspace, workspaceID: String, vault: (any MacServiceCredentialStore)?, development: Bool = false) {
        self.workspace = workspace
        self.workspaceID = workspaceID
        self.development = development
        self.vault = development ? nil : vault
    }

    enum Failure: Error { case stale, host(String), verification }
    enum CredentialStatus { case checking, saved, missing, missingEntitlement, interactionRequired, unavailable, development }

    static var signingMessage: String {
        interfaceText("此版本缺少钥匙串签名权限，无法保存授权码。请保留账号，安装支持邮件的签名版本。重试无效，请勿还原钥匙串。")
    }

    static var unlockMessage: String {
        interfaceText("钥匙串已锁定或需要系统确认。请解锁 Mac 后刷新重试，请勿还原钥匙串。")
    }

    var canStoreCredentials: Bool { vault != nil }

    static func identifier(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let identifier = value.lowercased()
        return NativeServiceAccounts.smtpProvider(identifier) != nil ? identifier : nil
    }

    static func validCode(_ bytes: some Collection<UInt8>) -> Bool {
        bytes.count == 16 && bytes.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) }
    }

    static func supportsEditor(_ account: NativeServiceAccount) -> Bool {
        NativeServiceAccounts.smtpProvider(account.identifier) == account.provider && account.operations == ["mail_send"]
    }

    func current(_ snapshot: NativeServiceAccounts) -> Bool {
        workspace.online && workspace.workspaceID == workspaceID && workspace.manageServiceAccounts != nil
            && snapshot.workspaceId == workspaceID && workspace.serviceAccounts == snapshot
    }

    @discardableResult
    func command(_ command: NativeServiceCommand, from snapshot: NativeServiceAccounts? = nil) async throws -> NativeServiceAccounts {
        guard !Task.isCancelled, workspace.online, workspace.workspaceID == workspaceID,
              command == .list || snapshot.map(current) == true,
              let manage = workspace.manageServiceAccounts else { throw Failure.stale }
        let result: NativeServiceAccounts
        do { result = try await manage(command) }
        catch { throw Failure.host(error.localizedDescription) }
        guard !Task.isCancelled, current(result) else { throw Failure.stale }
        return result
    }

    private func target(_ accountID: String, from snapshot: NativeServiceAccounts) throws -> (NativeServiceAccount, LocalCredentialScope) {
        guard !Task.isCancelled, current(snapshot),
              let account = snapshot.accounts.first(where: { $0.id == accountID }),
              let scope = LocalCredentialScope(workspaceID: workspaceID, provider: account.provider, accountID: accountID)
        else { throw Failure.stale }
        return (account, scope)
    }

    func status(_ accountID: String, from snapshot: NativeServiceAccounts) async -> CredentialStatus {
        guard let vault else { return development ? .development : .unavailable }
        do {
            let (_, scope) = try target(accountID, from: snapshot)
            let status: CredentialStatus
            do { status = try await vault.contains(scope) ? .saved : .missing }
            catch LocalServiceCredentials.Failure.missingEntitlement { status = .missingEntitlement }
            catch LocalServiceCredentials.Failure.interactionRequired { status = .interactionRequired }
            catch { status = .unavailable }
            guard !Task.isCancelled, current(snapshot) else { return .unavailable }
            if status != .saved, snapshot.defaults["mail_send"] == accountID { workspace.invalidateSMTP() }
            return status
        } catch { return .unavailable }
    }

    func verify(accountID: String, from snapshot: NativeServiceAccounts) async throws {
        let (account, _) = try target(accountID, from: snapshot)
        guard canStoreCredentials, account.enabled, Self.supportsEditor(account),
              snapshot.defaults["mail_send"] == accountID else { throw Failure.stale }
        workspace.selectSMTP(true)
        guard workspace.canVerifySMTP, await status(accountID, from: snapshot) == .saved,
              workspace.smtpSelected, current(snapshot) else { throw Failure.verification }
        do { try await workspace.verifyDefaultSMTP(in: snapshot) }
        catch { throw Failure.verification }
    }

    func save(_ code: Data, accountID: String, from snapshot: NativeServiceAccounts) async throws {
        guard let vault, Self.validCode(code) else { throw Failure.stale }
        let (account, scope) = try target(accountID, from: snapshot)
        guard Self.supportsEditor(account) else { throw Failure.stale }
        if account.enabled {
            guard try await !vault.contains(scope), !Task.isCancelled, current(snapshot) else { throw Failure.stale }
        }
        if snapshot.defaults["mail_send"] == accountID { workspace.invalidateSMTP() }
        try await vault.replace(code, for: scope)
        guard !Task.isCancelled, current(snapshot) else { throw Failure.stale }
    }

    func delete(accountID: String, wholeAccount: Bool, from snapshot: NativeServiceAccounts) async throws {
        guard vault != nil || (development && wholeAccount) else { throw Failure.stale }
        let (original, scope) = try target(accountID, from: snapshot)
        let disabled = original.enabled ? try await command(.disable(accountID), from: snapshot) : snapshot
        let (account, disabledScope) = try target(accountID, from: disabled)
        guard !account.enabled, scope == disabledScope, account.identifier == original.identifier else { throw Failure.stale }
        // A failed local deletion leaves disabled metadata available for an explicit retry.
        try await vault?.remove(scope)
        guard !Task.isCancelled, current(disabled) else { throw Failure.stale }
        if wholeAccount { try await command(.remove(accountID), from: disabled) }
    }
}

struct MacServiceAccountsView: View {
    let actions: MacServiceAccountActions
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var loaded = false
    @State private var errorMessage: String?
    @State private var running: Task<Void, Never>?
    @State private var refresh = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(interfaceText("账号与服务"), systemImage: "person.crop.circle.badge.checkmark")
                    .scaledFont(.title2)
                Spacer()
                if running != nil { ProgressView().controlSize(.small) }
                Button(interfaceText("刷新")) { load() }.disabled(running != nil)
            }
            if LocalServiceCredentials.sessionOnly {
                Text(interfaceText("临时授权码只存于本次应用内存，退出即清除。启用账号并设为默认后核验 SMTP。核验只登录，发送前逐封确认。"))
                    .foregroundStyle(.secondary)
            } else if actions.development {
                Text(interfaceText("开发版仅供测试账号管理，已禁用授权码录入和 SMTP 核验。请使用模拟地址。"))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("service-accounts.development")
            } else if !actions.canStoreCredentials {
                Text(MacServiceAccountActions.signingMessage).foregroundStyle(.red)
                    .accessibilityIdentifier("service-accounts.signing")
            } else {
                Text(interfaceText("请提供网易、QQ 邮箱的客户端授权码或 Gmail 应用专用密码，启用账号并设为默认。SMTP 核验只验证登录，不发送邮件。若 Mac 使用本机 HTTPS 代理，核验和发信都通过该代理加密连接邮箱服务。代理不可用时会停止，不会自动切换渠道。"))
                if !actions.workspace.canVerifySMTP {
                    Text(interfaceText("SMTP 核验需要支持此功能的本机服务，并开启普通聊天联网。"))
                        .foregroundStyle(.secondary)
                }
            }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red)
                    .accessibilityIdentifier("service-accounts.error")
            }
            if loaded, let snapshot = actions.workspace.serviceAccounts, actions.current(snapshot) {
                addAccount(snapshot)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if snapshot.accounts.isEmpty {
                            Text(interfaceText("尚未添加账号")).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, minHeight: 100)
                        }
                        ForEach(snapshot.accounts.filter(MacServiceAccountActions.supportsEditor)) { account in
                            ServiceAccountRow(actions: actions, snapshot: snapshot, account: account, run: perform)
                        }
                    }
                    .id(refresh)
                    .id(snapshot.revision)
                }
                .disabled(running != nil)
            } else {
                Spacer()
            }
            HStack {
                Spacer()
                Button(interfaceText("关闭")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(running != nil)
            }
        }
        .padding(20)
        .frame(width: 620, height: 560)
        .interactiveDismissDisabled(running != nil)
        .onAppear { load() }
        .onDisappear { running?.cancel() }
    }

    @ViewBuilder
    private func addAccount(_ snapshot: NativeServiceAccounts) -> some View {
        let identifier = MacServiceAccountActions.identifier(address)
        HStack {
            TextField(interfaceText("邮箱地址"), text: $address, prompt: Text(verbatim: "name@163.com"))
                .textFieldStyle(.roundedBorder)
                .privacySensitive()
                .accessibilityIdentifier("service-accounts.address")
            Button(interfaceText("添加账号")) {
                guard let identifier, let provider = NativeServiceAccounts.smtpProvider(identifier) else { return }
                perform {
                    try await actions.command(.add(provider: provider, identifier: identifier), from: snapshot)
                    address = ""
                }
            }
            .disabled(identifier == nil || snapshot.accounts.count >= 32)
            .accessibilityIdentifier("service-accounts.add")
        }
        .disabled(running != nil)
        if snapshot.accounts.count >= 32 {
            Text(interfaceText("最多可添加 32 个服务账号。")).foregroundStyle(.secondary)
        } else if !address.isEmpty && identifier == nil {
            Text(interfaceText("请输入完整的 163.com、126.com、yeah.net、qq.com、vip.qq.com、foxmail.com、gmail.com 或 googlemail.com 个人邮箱地址。")).foregroundStyle(.secondary)
        }
    }

    private func load() {
        perform {
            try await actions.command(.list)
            loaded = true
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard running == nil else { return }
        errorMessage = nil
        running = Task { @MainActor in
            defer { refresh = UUID(); running = nil }
            do { try await operation() }
            catch MacServiceAccountActions.Failure.host(let message) { errorMessage = message }
            catch MacServiceAccountActions.Failure.stale {
                errorMessage = interfaceText("服务账号已变更，请刷新后重试。")
            } catch MacServiceAccountActions.Failure.verification {
                errorMessage = interfaceText("SMTP 核验未完成，未发送邮件。请核对联网许可、客户端授权码及本机代理能否连接邮箱服务的 465 端口。")
            } catch LocalServiceCredentials.Failure.missingEntitlement {
                errorMessage = MacServiceAccountActions.signingMessage
            } catch LocalServiceCredentials.Failure.interactionRequired {
                errorMessage = MacServiceAccountActions.unlockMessage
            } catch {
                errorMessage = interfaceText("无法完成本机凭据操作。请保留账号，待钥匙串可用后重试。请勿还原钥匙串。")
            }
        }
    }
}

private struct ServiceAccountRow: View {
    let actions: MacServiceAccountActions
    let snapshot: NativeServiceAccounts
    let account: NativeServiceAccount
    let run: (@escaping @MainActor () async throws -> Void) -> Void
    @State private var status = MacServiceAccountActions.CredentialStatus.checking
    @State private var editing = false
    @State private var deletion: Deletion?

    private enum Deletion: String, Identifiable {
        case disable, credential, account
        var id: String { rawValue }
        var title: String {
            switch self {
            case .disable: interfaceText("停用账号")
            case .credential: interfaceText("删除授权码")
            case .account: interfaceText("移除账号和本机授权码")
            }
        }
    }

    private var isDefault: Bool { snapshot.defaults["mail_send"] == account.id }
    private var verified: Bool {
        let workspace = actions.workspace
        return isDefault && workspace.smtpSelected && workspace.activeMailAccounts?.defaultId == account.id
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(verbatim: account.identifier).privacySensitive().bold()
                        .textSelection(.enabled)
                    Spacer()
                    if isDefault { Text(interfaceText("默认")).foregroundStyle(.secondary) }
                    Text(account.enabled ? interfaceText("已启用") : interfaceText("已停用"))
                }
                HStack {
                    Text(verified ? interfaceText("SMTP 已核验") : interfaceText("未验证"))
                    Text(credentialStatus)
                }
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
                if editing && actions.canStoreCredentials && (status == .missing || (status == .saved && !account.enabled)) {
                    ServiceCredentialEditor(replacing: status == .saved, editing: $editing) { code in
                        run { try await actions.save(code, accountID: account.id, from: snapshot) }
                    }
                } else {
                    controls
                    if status == .saved && account.enabled {
                        if isDefault {
                            if verified {
                                Button(interfaceText("撤销 SMTP 核验")) { actions.workspace.invalidateSMTP() }
                                    .accessibilityIdentifier("service-accounts.revoke-smtp")
                            } else {
                                Button(interfaceText("核验并使用 SMTP")) {
                                    run { try await actions.verify(accountID: account.id, from: snapshot) }
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(!actions.workspace.canVerifySMTP)
                                .accessibilityIdentifier("service-accounts.verify-smtp")
                            }
                        }
                        Text(interfaceText("更换授权码前，请先停用账号。")).scaledFont(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        }
        .task { status = await actions.status(account.id, from: snapshot) }
        .alert(item: $deletion) { action in
            Alert(title: Text(action.title), message: Text(verbatim: account.identifier + "\n" + interfaceText("账号会停用并取消默认设置。此操作不注销网易账号。")),
                  primaryButton: .destructive(Text(action.title)) {
                      run {
                          switch action {
                          case .disable: try await actions.command(.disable(account.id), from: snapshot)
                          case .account, .credential:
                              try await actions.delete(accountID: account.id, wholeAccount: action == .account, from: snapshot)
                          }
                      }
                  }, secondaryButton: .cancel(Text(interfaceText("取消"))))
        }
    }

    private var credentialStatus: String {
        switch status {
        case .checking: interfaceText("正在检查本机凭据…")
        case .saved: LocalServiceCredentials.sessionOnly ? interfaceText("授权码仅本次运行有效") : interfaceText("授权码已保存在本机")
        case .missing: interfaceText("未设置授权码")
        case .missingEntitlement: MacServiceAccountActions.signingMessage
        case .interactionRequired: MacServiceAccountActions.unlockMessage
        case .unavailable: interfaceText("本机凭据不可用，请勿还原钥匙串。")
        case .development: interfaceText("开发版不使用凭据")
        }
    }

    private var controls: some View {
        HStack {
            if account.enabled {
                Button(interfaceText("停用账号")) { deletion = .disable }
                Button(isDefault ? interfaceText("取消默认") : interfaceText("设为默认")) {
                    run {
                        try await actions.command(isDefault ? .clearDefault(account.id) : .setDefault(account.id), from: snapshot)
                    }
                }
            } else {
                Button(interfaceText("启用账号")) { run { try await actions.command(.enable(account.id), from: snapshot) } }
            }
            if status == .missing {
                Button(interfaceText("设置授权码")) { editing = true }
            } else if status == .saved {
                if !account.enabled {
                    Button(interfaceText("更换授权码")) { editing = true }
                }
                Button(interfaceText("删除授权码"), role: .destructive) { deletion = .credential }
            }
            Spacer()
            Button(interfaceText("移除账号"), role: .destructive) { deletion = .account }
                .disabled(!actions.development && !actions.canStoreCredentials)
        }
    }
}

private struct ServiceCredentialEditor: View {
    let replacing: Bool
    @Binding var editing: Bool
    let save: (Data) -> Void
    @State private var code = ""
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(alignment: .leading) {
            Text(interfaceText("仅输入对应邮箱生成的 16 位字母数字授权码或应用专用密码（去掉空格），区分大小写。请勿输入邮箱密码或验证码。"))
                .scaledFont(.caption)
            HStack {
                SecureField(interfaceText("客户端授权码"), text: $code)
                    .privacySensitive()
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("service-accounts.authorization-code")
                Button(interfaceText("取消")) { close() }
                Button(LocalServiceCredentials.sessionOnly ? interfaceText("仅本次使用") : (replacing ? interfaceText("确认替换") : interfaceText("保存到本机"))) {
                    let bytes = Data(code.utf8)
                    close()
                    save(bytes)
                }
                .disabled(!MacServiceAccountActions.validCode(code.utf8))
            }
        }
        .onChange(of: scenePhase) { if scenePhase != .active { close() } }
        .onDisappear { code = "" }
    }

    private func close() {
        code = ""
        editing = false
    }
}
#endif
