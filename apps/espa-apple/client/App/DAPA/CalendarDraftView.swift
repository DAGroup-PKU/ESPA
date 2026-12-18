// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import LLMCore
import MobileLLMUI
import SwiftUI
import AppUI
#if os(iOS)
import EventKitUI
#endif

struct CalendarDraftRequest: Identifiable {
    let id = UUID()
    let source: String
}

/// The selected text stays on this device. Only the final edited fields are passed to Calendar.
struct CalendarDraftView: View {
    let store: any EventStoring
    let onSaved: () -> Void
    private let timeHint: String
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var start: Date
    @State private var end: Date
    @State private var timeConfirmed = false
    @State private var notes: String
    @State private var notesFocused = false
    @State private var saving = false
    @State private var error: String?

    init(request: CalendarDraftRequest, store: any EventStoring, onSaved: @escaping () -> Void) {
        self.store = store
        self.onSaved = onSaved
        let source = request.source.trimmingCharacters(in: .whitespacesAndNewlines)
        let proposal = NativeCalendarProposal(reply: source)
        let command = NativeCalendarCommand(text: source)
        if proposal != nil {
            timeHint = interfaceText("建议时间已按本机时区显示，保存到本机默认日历。")
        } else if command?.start != nil {
            timeHint = interfaceText("开始时间按本机时区理解；结束时间暂按 1 小时填写，请核对后保存。")
        } else if command != nil {
            timeHint = interfaceText("未能可靠识别约定时间，请手动填写开始和结束时间后再保存。")
        } else {
            timeHint = interfaceText("保存到这台设备的默认日历。")
        }
        let firstLine = source.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let initialTitle = String(firstLine.prefix(120))
        let now = Date()
        let initialStart = proposal?.start ?? command?.start ?? Calendar.current.dateInterval(of: .minute, for: now)?.end ?? now
        _title = State(initialValue: proposal?.title ?? command?.title ?? initialTitle)
        _start = State(initialValue: initialStart)
        _end = State(initialValue: proposal?.end ?? initialStart.addingTimeInterval(3600))
        _notes = State(initialValue: proposal?.notes ?? (command != nil || source == initialTitle ? "" : source))
    }

    var body: some View {
        #if os(iOS)
        if store is EventKitStore {
            SystemCalendarEditor(title: title, start: start, end: end, notes: notes) { saved in
                dismiss()
                if saved { onSaved() }
            }
        } else { form }
        #else
        form
        #endif
    }

    private var form: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(interfaceText("标题"), text: $title)
                        .accessibilityIdentifier("dapa.calendar.title")
                    DatePicker(interfaceText("开始"), selection: $start, displayedComponents: [.date, .hourAndMinute])
                        .accessibilityIdentifier("dapa.calendar.start")
                    DatePicker(interfaceText("结束"), selection: $end, in: start..., displayedComponents: [.date, .hourAndMinute])
                        .accessibilityIdentifier("dapa.calendar.end")
                    Toggle(interfaceText("确认以上日期和时间"), isOn: $timeConfirmed)
                        .accessibilityIdentifier("dapa.calendar.confirm-time")
                    VStack(alignment: .leading, spacing: 5) {
                        PrivacyMarkedTextEditor(text: $notes, focused: $notesFocused, placeholder: interfaceText("备注（选填）"),
                                                identifier: "dapa.calendar.notes")
                        ChatDraftPrivacyAdvisory(text: [title, notes])
                    }
                } footer: {
                    Text(timeHint)
                }
                .disabled(saving)

                if let error {
                    Text(error).scaledFont(.callout).foregroundStyle(.red)
                        .accessibilityIdentifier("dapa.calendar.error")
                }
                if saving { ProgressView(interfaceText("正在保存")) }
            }
            .formStyle(.grouped)
            .navigationTitle(interfaceText("日历草稿"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(interfaceText("取消")) { dismiss() }.disabled(saving)
                        .accessibilityIdentifier("dapa.calendar.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(interfaceText("保存到日历")) { save() }.disabled(!canSave)
                        .accessibilityIdentifier("dapa.calendar.save")
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .onChange(of: start) { previous, newStart in
            timeConfirmed = false
            end = newStart.addingTimeInterval(max(60, end.timeIntervalSince(previous)))
        }
        .onChange(of: end) { _, _ in timeConfirmed = false }
        #if os(macOS)
        .frame(minWidth: 470, minHeight: 390)
        #endif
    }

    private var eventTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { !saving && timeConfirmed && !eventTitle.isEmpty && end > start }

    private func save() {
        guard canSave else { return }
        let draft = CalendarEventDraft(title: eventTitle, start: start, end: end, notes: notes.isEmpty ? nil : notes)
        saving = true
        error = nil
        notesFocused = false
        Task { @MainActor in
            defer { saving = false }
            do {
                _ = try await store.createEvent(draft)
                dismiss()
                onSaved()
            } catch EventStoreError.calendarAccessDenied {
                error = interfaceText("日历访问未获授权。请在系统设置中检查日历权限。")
            } catch {
                self.error = interfaceText("无法保存日历事件。请检查这台设备的默认日历。")
            }
        }
    }
}


#if os(iOS)
private struct SystemCalendarEditor: UIViewControllerRepresentable {
    let title: String
    let start: Date
    let end: Date
    let notes: String
    let finish: (Bool) -> Void

    final class Coordinator: NSObject, EKEventEditViewDelegate {
        let store = EKEventStore()
        let finish: (Bool) -> Void
        init(finish: @escaping (Bool) -> Void) { self.finish = finish }
        func eventEditViewController(_ controller: EKEventEditViewController, didCompleteWith action: EKEventEditViewAction) {
            finish(action == .saved)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }
    func makeUIViewController(context: Context) -> EKEventEditViewController {
        let store = context.coordinator.store
        let event = EKEvent(eventStore: store)
        event.title = title
        event.startDate = start
        event.endDate = end
        event.notes = notes.isEmpty ? nil : notes
        let editor = EKEventEditViewController()
        editor.eventStore = store
        editor.event = event
        editor.editViewDelegate = context.coordinator
        return editor
    }
    func updateUIViewController(_ controller: EKEventEditViewController, context: Context) {}
}
#endif
