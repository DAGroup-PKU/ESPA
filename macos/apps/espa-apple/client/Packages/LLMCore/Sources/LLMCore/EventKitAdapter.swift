// SPDX-License-Identifier: MIT

#if canImport(EventKit)
import Foundation
import EventKit

/// The real, on-device `EventStoring` backed by `EKEventStore`. Creating an event needs only write
/// access. Listing events and explicitly enabling the calendar tools use full access.
///
/// `@unchecked Sendable`: `EKEventStore` is a reference type that isn't `Sendable`, but the tools call one
/// method at a time and never share the store across concurrent calls, so the single instance is safe here.
public final class EventKitStore: EventStoring, @unchecked Sendable {
    private let store = EKEventStore()
    public init() {}

    private func ensureEventReadAccess() async throws {
        let granted = (try? await store.requestFullAccessToEvents()) ?? false
        if !granted { throw EventStoreError.calendarAccessDenied }
    }

    static func requireEventWriteAccess(
        status: EKAuthorizationStatus,
        requestWriteAccess: () async throws -> Bool
    ) async throws {
        switch status {
        case .writeOnly, .fullAccess, .authorized:
            return
        case .notDetermined:
            guard (try? await requestWriteAccess()) == true else {
                throw EventStoreError.calendarAccessDenied
            }
        case .denied, .restricted:
            throw EventStoreError.calendarAccessDenied
        @unknown default:
            throw EventStoreError.calendarAccessDenied
        }
    }

    private func ensureReminderAccess() async throws {
        let granted = (try? await store.requestFullAccessToReminders()) ?? false
        if !granted { throw EventStoreError.reminderAccessDenied }
    }

    public func permissionState(for domain: EventDomain) async -> ToolPermission {
        let status = EKEventStore.authorizationStatus(for: domain == .events ? .event : .reminder)
        switch status {
        case .notDetermined: return .notDetermined
        case .denied, .restricted, .writeOnly: return .denied   // the tools need read+write full access
        case .fullAccess, .authorized: return .granted
        @unknown default: return .denied
        }
    }

    /// Prompt (or resolve) full access for the domain — the Tools screen calls this the moment the
    /// toggle flips, so the system dialog appears at the user's own decision point, not mid-chat.
    public func requestPermission(for domain: EventDomain) async -> ToolPermission {
        let granted: Bool
        switch domain {
        case .events: granted = (try? await store.requestFullAccessToEvents()) ?? false
        case .reminders: granted = (try? await store.requestFullAccessToReminders()) ?? false
        }
        return granted ? .granted : .denied
    }

    public func createEvent(_ draft: CalendarEventDraft) async throws -> String {
        try await Self.requireEventWriteAccess(status: EKEventStore.authorizationStatus(for: .event)) {
            try await store.requestWriteOnlyAccessToEvents()
        }
        let preferred = store.defaultCalendarForNewEvents
        let writable = preferred?.allowsContentModifications == true ? preferred
            : store.calendars(for: .event).first(where: \.allowsContentModifications)
        guard let calendar = writable else {
            throw EventStoreError.failed("no writable calendar")
        }
        let event = EKEvent(eventStore: store)
        event.title = draft.title
        event.startDate = draft.start
        event.endDate = draft.end ?? draft.start.addingTimeInterval(3600)
        event.notes = draft.notes
        event.calendar = calendar
        do { try store.save(event, span: .thisEvent) }
        catch { throw EventStoreError.failed(error.localizedDescription) }
        return draft.title
    }

    public func events(daysAhead: Int) async throws -> [CalendarEventInfo] {
        try await ensureEventReadAccess()
        let now = Date()
        let end = Calendar.current.date(byAdding: .day, value: max(1, daysAhead), to: now) ?? now
        let predicate = store.predicateForEvents(withStart: now, end: end, calendars: nil)
        return store.events(matching: predicate).map { ev in
            CalendarEventInfo(title: ev.title ?? "(untitled)", start: ev.startDate,
                              end: ev.endDate, calendar: ev.calendar?.title)
        }
    }

    public func createReminder(_ draft: ReminderDraft) async throws -> String {
        try await ensureReminderAccess()
        guard let calendar = store.defaultCalendarForNewReminders() else {
            throw EventStoreError.failed("no writable reminders list")
        }
        let reminder = EKReminder(eventStore: store)
        reminder.title = draft.title
        reminder.notes = draft.notes
        reminder.calendar = calendar
        if let due = draft.due {
            reminder.dueDateComponents = Calendar.current.dateComponents(
                [.year, .month, .day, .hour, .minute], from: due)
        }
        do { try store.save(reminder, commit: true) }
        catch { throw EventStoreError.failed(error.localizedDescription) }
        return draft.title
    }
}
#endif
