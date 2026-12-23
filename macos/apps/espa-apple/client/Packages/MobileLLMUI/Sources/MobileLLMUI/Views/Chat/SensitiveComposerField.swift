// SPDX-License-Identifier: MIT

import AppUI
import AgentContracts
import SwiftUI

#if os(macOS)
import AppKit
private typealias ComposerFont = NSFont
private typealias ComposerColor = NSColor
#else
import UIKit
private typealias ComposerFont = UIFont
private typealias ComposerColor = UIColor
#endif

/// The editor keeps attributed runs in TextKit. Its binding always carries plain committed text.
@MainActor
struct SensitiveComposerField {
    @Binding var text: String
    @Binding var focused: Bool
    let placeholder: String
    let actions: SensitiveComposerActions
    var hits: [PrivacyHit] = []
    var accessibilityName = "Message"
    var fieldIdentifier = "composer.field"
    var minimumLines = 1
    let submit: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.interfaceScale) private var interfaceScale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor
    final class Coordinator: NSObject {
        var parent: SensitiveComposerField
        private var applying = false
        private var lastStyledText: String?
        private var lastFont: ComposerFont?
        private var lastColorScheme: ColorScheme?
        private var highlights = [PrivacyHit]()

        init(parent: SensitiveComposerField) { self.parent = parent }

        fileprivate var font: ComposerFont {
            #if os(macOS)
            NSFont.systemFont(ofSize: max(10, (NSFont.systemFontSize * parent.interfaceScale).rounded()))
            #else
            UIFont.preferredFont(forTextStyle: .body,
                                 compatibleWith: UITraitCollection(preferredContentSizeCategory: parent.dynamicTypeSize.contentSizeCategory))
            #endif
        }

        fileprivate func connect(_ view: ComposerTextView) {
            view.onCompositionEnded = { [weak self, weak view] in
                guard let view else { return }
                self?.didEdit(view)
            }
            parent.actions.editor = view
        }

        fileprivate func update(_ view: ComposerTextView) {
            view.placeholderTitle = parent.placeholder
            view.isEditable = parent.isEnabled
            if !view.isComposing {
                if !view.plainText.utf8.elementsEqual(parent.text.utf8) {
                    applying = true
                    view.replaceText(with: parent.text)
                    lastStyledText = nil
                    applying = false
                }
                style(view)
            }
            view.updatePlaceholder()
            if view.hasEditorFocus != parent.focused {
                // A new representable can be measured before it is installed in a window.
                DispatchQueue.main.async { [weak self, weak view] in
                    guard let self, let view, self.parent.actions.editor === view else { return }
                    view.setEditorFocus(self.parent.focused)
                }
            }
        }

        fileprivate func didEdit(_ view: ComposerTextView) {
            guard !applying, parent.actions.editor === view else { return }
            view.updatePlaceholder()
            view.invalidateIntrinsicContentSize()
            guard !view.isComposing else { return }
            let text = view.plainText
            if !text.utf8.elementsEqual(parent.text.utf8) {
                parent.text = text
                parent.hits = []
            }
            style(view)
        }

        fileprivate func didChangeFocus(_ focused: Bool, in view: ComposerTextView) {
            guard parent.actions.editor === view, parent.focused != focused else { return }
            parent.focused = focused
        }

        private func style(_ view: ComposerTextView) {
            guard !applying, let storage = view.composerStorage else { return }
            let text = view.plainText
            let font = font
            let fontChanged = lastFont != font
            let themeChanged = lastStyledText == nil || fontChanged || lastColorScheme != parent.colorScheme
            let found = parent.hits
            guard lastStyledText != text || themeChanged || highlights != found else { return }
            lastStyledText = text
            lastFont = font
            lastColorScheme = parent.colorScheme
            let primary = ComposerColor(Theme.textPrimary)
            let danger = ComposerColor(Theme.danger)
            let plain: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: primary]
            let marked: [NSAttributedString.Key: Any] = [
                .font: ComposerFont.systemFont(ofSize: font.pointSize, weight: .bold),
                .foregroundColor: danger,
                .underlineColor: danger,
                .underlineStyle: NSUnderlineStyle.single.rawValue
            ]
            applying = true
            defer { applying = false }
            if storage.length > 0, themeChanged || !highlights.isEmpty || !found.isEmpty {
                storage.beginEditing()
                storage.setAttributes(plain, range: NSRange(location: 0, length: storage.length))
                for hit in found where hit.end <= storage.length {
                    storage.addAttributes(marked, range: NSRange(location: hit.start, length: hit.end - hit.start))
                }
                storage.endEditing()
            }
            highlights = found
            view.typingAttributes = plain
            view.placeholderFont = font
            if fontChanged { view.invalidateIntrinsicContentSize() }
        }

        fileprivate func size(proposal: ProposedViewSize, view: ComposerTextView) -> CGSize? {
            guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
            let font = font
            #if os(macOS)
            let lineHeight = ceil(view.layoutManager?.defaultLineHeight(for: font) ?? font.pointSize * 1.2)
            #else
            let lineHeight = ceil(font.lineHeight)
            #endif
            let minimum = lineHeight * CGFloat(parent.minimumLines)
            let maximum = lineHeight * 6
            let bounds = view.composerStorage?.boundingRect(
                with: CGSize(width: width, height: maximum),
                options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
            )
            let lastLine = view.plainText.hasSuffix("\n") ? lineHeight : 0
            let height = min(maximum, max(minimum, ceil(bounds?.height ?? 0) + lastLine))
            return CGSize(width: width, height: height)
        }
    }
}

/// A multiline entry that highlights the same fields as the chat composer.
@MainActor
public struct PrivacyMarkedTextEditor: View {
    @Binding private var text: String
    @Binding private var focused: Bool
    private let placeholder: String
    private let identifier: String
    @State private var actions = SensitiveComposerActions()
    @State private var preview: PrivacyPreview?
    @Environment(\.isEnabled) private var isEnabled

    public init(text: Binding<String>, focused: Binding<Bool>, placeholder: String, identifier: String) {
        _text = text
        _focused = focused
        self.placeholder = placeholder
        self.identifier = identifier
    }

    public var body: some View {
        let input = PrivacyPreviewInput([(.draft, text)])
        let scan = preview?.input == input ? preview?.scans.first : nil
        SensitiveComposerField(text: $text, focused: $focused, placeholder: placeholder, actions: actions,
                               hits: scan?.hits ?? [], accessibilityName: placeholder, fieldIdentifier: identifier, minimumLines: 3, submit: nil)
            .task(id: input) {
                preview = nil
                if let current = await input.debounced(), !Task.isCancelled { preview = current }
            }
            #if os(iOS)
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture().onEnded {
                if isEnabled { focused = true }
            })
            #endif
    }
}

@MainActor
final class SensitiveComposerActions {
    fileprivate weak var editor: ComposerTextView?

    func select(_ hit: PrivacyHit, in text: String) {
        guard let editor, !editor.isComposing, editor.plainText.utf8.elementsEqual(text.utf8) else { return }
        let range = NSRange(location: hit.start, length: hit.end - hit.start)
        editor.setEditorFocus(true)
        #if os(macOS)
        editor.setSelectedRange(range)
        #else
        editor.selectedRange = range
        #endif
        editor.scrollRangeToVisible(range)
    }

    func commitMarkedText() {
        guard let editor, editor.isComposing else { return }
        editor.unmarkText()
    }
}

private func restoredSelection(_ selection: NSRange, oldLength: Int, newLength: Int) -> NSRange {
    let location = selection.location == oldLength ? newLength : min(selection.location, newLength)
    return NSRange(location: location, length: min(selection.length, newLength - location))
}

#if os(macOS)
extension SensitiveComposerField: NSViewRepresentable {
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let view = ComposerTextView()
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.font = context.coordinator.font
        view.insertionPointColor = NSColor(Theme.textPrimary)
        view.delegate = context.coordinator
        view.onFocusChanged = { [weak view, weak coordinator = context.coordinator] focused in
            if let view { coordinator?.didChangeFocus(focused, in: view) }
        }
        view.setAccessibilityLabel(accessibilityName)
        view.setAccessibilityIdentifier(fieldIdentifier)
        scroll.documentView = view
        context.coordinator.connect(view)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? ComposerTextView else { return }
        context.coordinator.parent = self
        context.coordinator.update(view)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView scroll: NSScrollView, context: Context) -> CGSize? {
        guard let view = scroll.documentView as? ComposerTextView else { return nil }
        return context.coordinator.size(proposal: proposal, view: view)
    }
}

extension SensitiveComposerField.Coordinator: NSTextViewDelegate {
    func textDidChange(_ note: Notification) {
        if let view = note.object as? ComposerTextView { didEdit(view) }
    }

    func textView(_ textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard let submit = parent.submit, command == #selector(NSResponder.insertNewline(_:)), let view = textView as? ComposerTextView,
              !view.isComposing, !view.startedKeyWithMarkedText,
              view.keyModifiers.intersection([.shift, .control, .option]).isEmpty else { return false }
        submit()
        return true
    }
}

private final class ComposerTextView: NSTextView {
    var placeholderTitle = ""
    var placeholderFont: NSFont = .systemFont(ofSize: NSFont.systemFontSize)
    var onCompositionEnded: (() -> Void)?
    var onFocusChanged: ((Bool) -> Void)?
    private(set) var startedKeyWithMarkedText = false
    private(set) var keyModifiers: NSEvent.ModifierFlags = []
    private var handlingMarkedText = false

    var plainText: String { string }
    var composerStorage: NSTextStorage? { textStorage }
    var isComposing: Bool { handlingMarkedText || hasMarkedText() }
    var hasEditorFocus: Bool { window?.firstResponder === self }

    func replaceText(with text: String) {
        let selection = selectedRange()
        let oldLength = string.utf16.count
        string = text
        setSelectedRange(restoredSelection(selection, oldLength: oldLength, newLength: text.utf16.count))
    }

    func setEditorFocus(_ focused: Bool) {
        guard focused != hasEditorFocus else { return }
        window?.makeFirstResponder(focused ? self : nil)
    }

    override func becomeFirstResponder() -> Bool {
        let gained = super.becomeFirstResponder()
        if gained { onFocusChanged?(true) }
        return gained
    }

    override func resignFirstResponder() -> Bool {
        let lost = super.resignFirstResponder()
        if lost { onFocusChanged?(false) }
        return lost
    }

    override func keyDown(with event: NSEvent) {
        startedKeyWithMarkedText = isComposing
        keyModifiers = event.modifierFlags
        super.keyDown(with: event)
        keyModifiers = []
        startedKeyWithMarkedText = false
    }

    func updatePlaceholder() { needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty else { return }
        let rect = NSRect(origin: textContainerOrigin, size: NSSize(width: bounds.width, height: bounds.height))
        (placeholderTitle as NSString).draw(in: rect, withAttributes: [
            .font: placeholderFont, .foregroundColor: NSColor.placeholderTextColor
        ])
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        handlingMarkedText = true
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        handlingMarkedText = false
        updatePlaceholder()
    }

    override func unmarkText() {
        let wasMarked = isComposing
        super.unmarkText()
        if wasMarked, !isComposing { onCompositionEnded?() }
    }
}
#else
extension SensitiveComposerField: UIViewRepresentable {
    func makeUIView(context: Context) -> UITextView {
        let view = ComposerTextView(usingTextLayoutManager: false)
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.contentInset = .zero
        view.isScrollEnabled = true
        view.allowsEditingTextAttributes = false
        view.font = context.coordinator.font
        view.tintColor = UIColor(Theme.accent)
        view.delegate = context.coordinator
        view.accessibilityLabel = accessibilityName
        view.accessibilityIdentifier = fieldIdentifier
        context.coordinator.connect(view)
        return view
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        guard let view = textView as? ComposerTextView else { return }
        context.coordinator.parent = self
        context.coordinator.update(view)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView textView: UITextView, context: Context) -> CGSize? {
        guard let view = textView as? ComposerTextView else { return nil }
        return context.coordinator.size(proposal: proposal, view: view)
    }
}

extension SensitiveComposerField.Coordinator: UITextViewDelegate {
    func textViewDidChange(_ textView: UITextView) {
        if let view = textView as? ComposerTextView { didEdit(view) }
    }
    func textViewDidBeginEditing(_ textView: UITextView) {
        if let view = textView as? ComposerTextView { didChangeFocus(true, in: view) }
    }
    func textViewDidEndEditing(_ textView: UITextView) {
        if let view = textView as? ComposerTextView { didChangeFocus(false, in: view) }
    }
}

private final class ComposerTextView: UITextView {
    var placeholderTitle = ""
    var placeholderFont: UIFont = .preferredFont(forTextStyle: .body)
    var onCompositionEnded: (() -> Void)?
    private var handlingMarkedText = false
    private lazy var placeholderLabel: UILabel = {
        let label = UILabel()
        label.textColor = .placeholderText
        label.isAccessibilityElement = false
        label.isUserInteractionEnabled = false
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: frameLayoutGuide.leadingAnchor),
            label.trailingAnchor.constraint(equalTo: frameLayoutGuide.trailingAnchor),
            label.topAnchor.constraint(equalTo: frameLayoutGuide.topAnchor)
        ])
        return label
    }()

    var plainText: String { text ?? "" }
    var composerStorage: NSTextStorage? { textStorage }
    var isComposing: Bool { handlingMarkedText || markedTextRange != nil }
    var hasEditorFocus: Bool { isFirstResponder }

    func replaceText(with replacement: String) {
        let selection = selectedRange
        let oldLength = plainText.utf16.count
        text = replacement
        selectedRange = restoredSelection(selection, oldLength: oldLength, newLength: replacement.utf16.count)
    }

    func setEditorFocus(_ focused: Bool) {
        guard focused != hasEditorFocus else { return }
        if focused { becomeFirstResponder() }
        else { resignFirstResponder() }
    }

    func updatePlaceholder() {
        placeholderLabel.text = placeholderTitle
        placeholderLabel.font = placeholderFont
        placeholderLabel.isHidden = !plainText.isEmpty
    }

    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        handlingMarkedText = true
        super.setMarkedText(markedText, selectedRange: selectedRange)
        handlingMarkedText = false
        updatePlaceholder()
    }

    override func unmarkText() {
        let wasMarked = isComposing
        super.unmarkText()
        if wasMarked, !isComposing { onCompositionEnded?() }
    }
}

private extension DynamicTypeSize {
    var contentSizeCategory: UIContentSizeCategory {
        switch self {
        case .xSmall: .extraSmall
        case .small: .small
        case .medium: .medium
        case .large: .large
        case .xLarge: .extraLarge
        case .xxLarge: .extraExtraLarge
        case .xxxLarge: .extraExtraExtraLarge
        case .accessibility1: .accessibilityMedium
        case .accessibility2: .accessibilityLarge
        case .accessibility3: .accessibilityExtraLarge
        case .accessibility4: .accessibilityExtraExtraLarge
        case .accessibility5: .accessibilityExtraExtraExtraLarge
        @unknown default: .large
        }
    }
}
#endif
