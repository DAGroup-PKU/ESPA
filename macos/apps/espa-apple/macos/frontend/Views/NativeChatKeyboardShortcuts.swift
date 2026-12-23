// SPDX-License-Identifier: MIT
#if os(macOS)
import AppKit
import MobileLLMUI
import SwiftUI

/// Handles chat shortcuts before the focused editor or the AppKit menu consumes them.
struct NativeChatKeyboardShortcuts: NSViewRepresentable {
    let perform: (NativeChatKeyboardShortcut) -> Bool

    final class Coordinator {
        var perform: (NativeChatKeyboardShortcut) -> Bool = { _ in false }
        var monitor: Any?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak view, weak coordinator] event in
            guard let coordinator, let window = view?.window else { return event }
            return Self.handle(event, in: window, perform: coordinator.perform)
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.perform = perform
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }

    static func handle(_ event: NSEvent, in window: NSWindow,
                       perform: (NativeChatKeyboardShortcut) -> Bool) -> NSEvent? {
        guard event.window === window, window.attachedSheet == nil, !event.isARepeat,
              let shortcut = shortcut(for: event) else { return event }
        return perform(shortcut) ? nil : event
    }

    private static func shortcut(for event: NSEvent) -> NativeChatKeyboardShortcut? {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        let tabKey: UInt16 = 48
        if event.keyCode == tabKey {
            if modifiers == .control { return .bot(.cycle(.forward)) }
            if modifiers == [.control, .shift] { return .bot(.cycle(.back)) }
        }
        guard modifiers == .command, let key else { return nil }
        switch key {
        case "f": return .find
        case "b": return .toggleSidebar
        case "[": return .history(.back)
        case "]": return .history(.forward)
        default:
            guard let number = Int(key), (1...9).contains(number) else { return nil }
            return .bot(.index(number - 1))
        }
    }
}

/// Zoom remains available while a text field or sheet has focus.
struct MacInterfaceZoomShortcuts: NSViewRepresentable {
    let perform: (MacInterfaceZoomAction) -> Void

    final class Coordinator {
        var perform: (MacInterfaceZoomAction) -> Void = { _ in }
        var monitor: Any?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak view, weak coordinator] event in
            guard let coordinator, let hostWindow = view?.window,
                  event.window === hostWindow || event.window?.sheetParent === hostWindow,
                  let action = Self.zoomAction(for: event) else { return event }
            coordinator.perform(action)
            return nil
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.perform = perform
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }

    static func zoomAction(for event: NSEvent) -> MacInterfaceZoomAction? {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard modifiers.contains(.command), !modifiers.contains(.control), !modifiers.contains(.option) else {
            return nil
        }
        // Handle both standard keyboard (= / + / - / 0) and numeric keypad (+ / - / 0).
        let keyCode = event.keyCode
        let chars = event.charactersIgnoringModifiers
        if keyCode == 69 || chars == "+" || chars == "=" {
            return .zoomIn
        }
        if keyCode == 78 || chars == "-" || chars == "_" {
            return .zoomOut
        }
        if modifiers == .command, (keyCode == 82 || chars == "0") {
            return .reset
        }
        return nil
    }
}
#endif
