// SPDX-License-Identifier: MIT
#if os(macOS)
import AppUI
import SwiftUI

struct MacExecutionCenter: View {
    let state: NativeAgentControl
    let stop: (NativeExecutionCenter.Job) -> Void
    @State private var reviewing = false
    @State private var conversation = ""

    var body: some View {
        if let board = state.execution {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(interfaceText("工具与任务")).font(.headline)
                    Spacer()
                    Text(interfaceText("每 3 秒刷新")).font(.caption).foregroundStyle(.secondary)
                }
                LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 8) {
                    tile("globe", interfaceText("浏览器"), "browser", board.browser,
                         "Chromium · " + interfaceText("接管中") + " \(board.takeovers)")
                    tile("envelope", interfaceText("邮件"), "mail_send", board.webmail || board.smtp,
                         [board.webmail ? "Webmail" : nil, board.smtp ? "SMTP " + count(board.mailAccounts) : nil]
                            .compactMap { $0 }.joined(separator: " · "))
                    tile("cpu", interfaceText("机器人"), "robot", board.robots != nil,
                         interfaceText("已启用 / 已配置") + "  \(count(board.enabledRobots)) / \(count(board.robots))")
                    tile("folder", interfaceText("项目"), "project", board.project, "ESPA2-Dev/home/Projects")
                    tile("rectangle.stack", interfaceText("工作台"), "workbench", board.workbench,
                         interfaceText("本机任务") + "  \(board.running.filter { !$0.routine }.count)")
                    tile("clock.arrow.circlepath", interfaceText("例程"), "routines", board.workbench,
                         interfaceText("运行中") + "  \(board.running.filter(\.routine).count)")
                }
                hint(interfaceText("这里只显示通道和策略。登录、账号验证、Bot 工作区权限与每次审批仍在对应入口完成。"))
                if !board.running.isEmpty {
                    Text(interfaceText("进行中的任务")).font(.headline)
                    ForEach(board.running) { job in jobRow(job, active: true) }
                }
                if !board.finished.isEmpty {
                    DisclosureGroup(interfaceText("最近结束的任务") + " · \(board.finished.count)") {
                        ForEach(board.finished) { job in jobRow(job, active: false) }
                    }
                }
                Divider()
                receipts(board)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("agent.execution")
        } else {
            hint(interfaceText("请刷新或检查本机执行服务。"))
        }
    }

    private func count(_ value: Int?) -> String { value.map(String.init) ?? "—" }

    private func hint(_ value: String) -> some View {
        Text(value).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func tile(_ icon: String, _ title: String, _ key: String, _ available: Bool, _ detail: String) -> some View {
        let blocked = state.rules.contains { ($0.id == key || (key == "routines" && $0.id == "workbench")) && $0.effect == "deny" }
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(title, systemImage: icon).fontWeight(.medium)
                Spacer()
                Text(blocked ? interfaceText("已禁用") : available ? interfaceText("已接入") : interfaceText("不可用"))
                    .font(.caption).foregroundStyle(blocked || !available ? Color.secondary : Theme.accent)
            }
            Text(detail.isEmpty ? "—" : detail).font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.85)
        }
        .padding(11)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityIdentifier("execution.channel." + key)
    }

    private func jobRow(_ job: NativeExecutionCenter.Job, active: Bool) -> some View {
        HStack {
            Image(systemName: job.routine ? "clock.arrow.circlepath" : "rectangle.stack")
            Text(String(job.id.prefix(12))).monospaced()
            if let value = job.conversation { Text(value).foregroundStyle(.secondary) }
            Spacer()
            Text(status(job.status))
            if active {
                Button(interfaceText("停止"), role: .destructive) { stop(job) }
                    .accessibilityIdentifier("execution.stop." + job.id)
            }
        }.padding(.vertical, 4)
    }

    private func status(_ value: String) -> String {
        switch value {
        case "pending": interfaceText("等待结果")
        case "queued": interfaceText("排队中")
        case "accepted": interfaceText("已受理")
        case "running": interfaceText("执行中")
        case "waiting_input": interfaceText("等待操作")
        case "completed", "succeeded": interfaceText("已完成")
        case "interrupted": interfaceText("已中断")
        case "uncertain": interfaceText("待核对")
        case "cancelled": interfaceText("已取消")
        case "failed": interfaceText("失败")
        default: value
        }
    }

    private func receipts(_ board: NativeExecutionCenter) -> some View {
        let rows = board.receipts.filter {
            (!reviewing || $0.needsReview) && (conversation.isEmpty || ($0.conversation ?? "").localizedCaseInsensitiveContains(conversation))
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(interfaceText("操作回执")).font(.headline)
                Spacer()
                TextField(interfaceText("按会话短码筛选"), text: $conversation)
                    .textFieldStyle(.roundedBorder).frame(width: 158)
                Toggle(interfaceText("仅待核对"), isOn: $reviewing).toggleStyle(.checkbox)
            }
            hint(interfaceText("显示最近 50 条本机回执。已受理不代表已送达。结果不确定时请先核对目标端，避免重复执行。"))
            if rows.isEmpty { hint(interfaceText("暂无匹配的回执")) }
            ForEach(rows) { row in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.operation).fontWeight(.medium)
                        Text([row.conversation, row.run].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption.monospaced()).foregroundStyle(.secondary)
                    }.textSelection(.enabled)
                    Spacer()
                    Text(Date(timeIntervalSince1970: Double(row.startedAt) / 1000), format: .dateTime.month().day().hour().minute())
                        .font(.caption).foregroundStyle(.secondary)
                    Text(status(row.status)).foregroundStyle(row.needsReview ? Color.orange : Color.primary)
                }
            }
        }
    }
}
#endif
