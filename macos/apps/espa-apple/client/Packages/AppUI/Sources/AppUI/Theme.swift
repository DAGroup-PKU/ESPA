// SPDX-License-Identifier: MIT

import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// ESPA garden palette: warm ivory surfaces, forest teal actions, quiet green-gray borders.
/// Shared with the PA workspace, with distinct accessible colors for status and destructive actions.
public enum Theme {

    // MARK: Dynamic-color shim

    /// Solid dynamic color. `hex` resolves per scheme (`0xRRGGBB`).
    public static func dynamic(dark: UInt32, light: UInt32) -> Color {
        #if os(iOS)
        Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light) })
        #elseif os(macOS)
        Color(NSColor(name: nil) {
            $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(hex: dark) : NSColor(hex: light)
        })
        #else
        Color(red: Double((dark >> 16) & 0xFF) / 255, green: Double((dark >> 8) & 0xFF) / 255, blue: Double(dark & 0xFF) / 255)
        #endif
    }

    /// Dynamic color with per-scheme opacity (e.g. `accentSoft`).
    public static func dynamic(dark: UInt32, darkA: Double, light: UInt32, lightA: Double) -> Color {
        #if os(iOS)
        Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: dark, alpha: darkA) : UIColor(hex: light, alpha: lightA) })
        #elseif os(macOS)
        Color(NSColor(name: nil) {
            $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(hex: dark, alpha: darkA) : NSColor(hex: light, alpha: lightA)
        })
        #else
        Color(red: Double((dark >> 16) & 0xFF) / 255, green: Double((dark >> 8) & 0xFF) / 255, blue: Double(dark & 0xFF) / 255).opacity(darkA)
        #endif
    }

    /// Overload for white/black-based opacity tokens (hairline dark uses pure white).
    public static func dynamic(dark: Color, darkA: Double, light: UInt32, lightA: Double) -> Color {
        #if os(iOS)
        let darkUI = UIColor(dark)
        return Color(UIColor { $0.userInterfaceStyle == .dark ? darkUI.withAlphaComponent(darkA) : UIColor(hex: light, alpha: lightA) })
        #elseif os(macOS)
        let darkNS = NSColor(dark)
        return Color(NSColor(name: nil) {
            $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? darkNS.withAlphaComponent(darkA) : NSColor(hex: light, alpha: lightA)
        })
        #else
        return dark.opacity(darkA)
        #endif
    }

    // MARK: Color tokens (light + dark)

    public static let bg = dynamic(dark: 0x12231F, light: 0xF5F4EF)
    public static let surface = dynamic(dark: 0x1B302A, light: 0xFFFFFF)
    public static let surface2 = dynamic(dark: 0x223A32, light: 0xEAF0EA)
    public static let segmentSelected = dynamic(dark: 0x315044, light: 0xFFFFFF)
    public static let hairline = dynamic(dark: 0x3D5B4D, light: 0xCCD8CE)
    public static let textPrimary = dynamic(dark: 0xEDF4ED, light: 0x203631)
    public static let textSecondary = dynamic(dark: 0xBACDC0, light: 0x4D635A)
    public static let textTertiary = dynamic(dark: 0xA6BCAF, light: 0x566A61)
    public static let accent = dynamic(dark: 0x97C6AA, light: 0x246A57)
    public static let accentSoft = dynamic(dark: 0x97C6AA, darkA: 0.14, light: 0x246A57, lightA: 0.08)
    public static let onAccent = dynamic(dark: 0x12231F, light: 0xFFFFFF)
    public static let fitGreen = dynamic(dark: 0x97C6AA, light: 0x246A57)
    public static let fitAmber = dynamic(dark: 0xE8BA74, light: 0x82571C)
    public static let fitGray = dynamic(dark: 0xA6BCAF, light: 0x566A61)
    public static let danger = dynamic(dark: 0xF5A095, light: 0xAC372B)

    // MARK: Scale tokens

    public enum Radius {
        public static let card: CGFloat = 16     // studioCard, model cards, tables (== Theme.corner)
        public static let canvas: CGFloat = 20   // hero surfaces
        public static let field: CGFloat = 12    // text fields, thumbnails
        public static let control: CGFloat = 10  // segmented control, StudioButton
    }

    public enum Space {
        public static let xs: CGFloat = 6
        public static let sm: CGFloat = 10
        public static let md: CGFloat = 12
        public static let lg: CGFloat = 16
        public static let xl: CGFloat = 20
        public static let xxl: CGFloat = 28
    }

    /// Max content widths, so long-form and form surfaces settle into a comfortable measure on wide
    /// windows instead of stretching edge-to-edge.
    public enum Layout {
        /// Long-form reading column (chat thread, prose) — ~70–80 characters at body size.
        public static let readingColumn: CGFloat = 700
        /// Settings / form column.
        public static let form: CGFloat = 640
    }

    /// KEPT for source compat (studioCard, card overlay strokes). Equals `Radius.card`.
    public static let corner: CGFloat = 16
}

// MARK: - Hex helpers

#if os(iOS)
private extension UIColor {
    convenience init(hex: UInt32, alpha: Double = 1) {
        self.init(red:   CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue:  CGFloat(hex & 0xFF) / 255,
                  alpha: CGFloat(alpha))
    }
}
#elseif os(macOS)
private extension NSColor {
    convenience init(hex: UInt32, alpha: Double = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                  green:   CGFloat((hex >> 8) & 0xFF) / 255,
                  blue:    CGFloat(hex & 0xFF) / 255,
                  alpha:   CGFloat(alpha))
    }
}
#endif

// MARK: - Card modifier

extension View {
    /// A surface card with hairline border.
    public func studioCard(_ padding: CGFloat = 14) -> some View {
        self.padding(padding)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.corner, style: .continuous).strokeBorder(Theme.hairline))
    }
}

// MARK: - Motion

/// Animation tokens. All `withAnimation` in the app routes through these so Reduce Motion
/// collapses every spring to a short ease.
public enum Motion {
    /// System Reduce-Motion flag (for animation selection).
    @MainActor public static var reduce: Bool {
        #if os(iOS)
        UIAccessibility.isReduceMotionEnabled
        #elseif os(macOS)
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #else
        false
        #endif
    }
    @MainActor public static var spring: Animation { reduce ? .easeInOut(duration: 0.12) : .spring(response: 0.32, dampingFraction: 0.82) }
    @MainActor public static var select: Animation { reduce ? .easeInOut(duration: 0.10) : .spring(response: 0.28, dampingFraction: 0.85) }
    @MainActor public static var canvas: Animation { reduce ? .easeInOut(duration: 0.15) : .spring(response: 0.40, dampingFraction: 0.90) }
    public static var press: Animation { .easeOut(duration: 0.12) }
}

// MARK: - Chip

/// A small pill (tag, quant chip). One component, two size variants — the `.regular` tag and a `.small`
/// used for dense metadata rows — so every chip in the app shares one anatomy.
public struct Chip: View {
    public enum Size { case small, regular }
    let text: String
    var filled = false
    var size: Size = .regular
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(text: String, filled: Bool = false, size: Size = .regular) {
        self.text = text; self.filled = filled; self.size = size
    }
    public var body: some View {
        Text(text)
            .scaledFont(.caption2, weight: .medium)
            // A chip is a tag — one line at its intrinsic width. But at accessibility text sizes a forced
            // single line clips the label, so let it wrap and give up the fixed width there.
            .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
            .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: false)
            .padding(.horizontal, size == .small ? 6 : 8).padding(.vertical, size == .small ? 2 : 3)
            .background(filled ? Theme.accentSoft : Theme.surface2, in: Capsule())
            .foregroundStyle(filled ? Theme.accent : Theme.textSecondary)
    }
}

// MARK: - DotLabelStyle

/// Renders the label icon as a small colored dot before the text. Used by fit badges and any
/// dot-prefixed status label (the model's own `LLMFitBadge` is built on this in the app layer).
public struct DotLabelStyle: LabelStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        DotLabel(configuration: configuration)
    }

    /// Split out so it can read `dynamicTypeSize` — a `LabelStyle.makeBody` can't hold `@Environment`.
    private struct DotLabel: View {
        let configuration: Configuration
        @Environment(\.dynamicTypeSize) private var typeSize
        var body: some View {
            HStack(spacing: 5) {
                configuration.icon.font(.system(size: 7))
                // Keep the badge to one line at its intrinsic width so it never wraps or steals width from
                // a sibling title in a tight row — but at accessibility sizes let it wrap so it isn't clipped.
                configuration.title
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                    .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: false)
            }
        }
    }
}

// MARK: - Segmented control

/// A studio-styled segmented control (replaces system `Picker` menus). The selected option is a
/// raised surface tile that slides between segments via `matchedGeometryEffect`.
public struct Segmented<T: Hashable>: View {
    @Binding var selection: T
    let options: [T]
    let label: (T) -> String
    @Namespace private var ns

    public init(selection: Binding<T>, options: [T], label: @escaping (T) -> String) {
        self._selection = selection
        self.options = options
        self.label = label
    }

    public var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.self) { opt in
                let isSelected = opt == selection
                // Real Buttons, not a bare `onTapGesture`, so each segment is a focusable, VoiceOver- and
                // keyboard-reachable control that reports `.isSelected` — the tap-gesture version was
                // invisible to assistive tech.
                Button { withAnimation(Motion.spring) { selection = opt } } label: {
                    Text(label(opt))
                        .scaledFont(.subheadline, weight: isSelected ? .semibold : .regular)
                        .foregroundStyle(isSelected ? Theme.textPrimary : Theme.textSecondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: Theme.Radius.control - 2, style: .continuous)
                                    .fill(Theme.segmentSelected)
                                    .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
                                    .matchedGeometryEffect(id: "seg", in: ns)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // Keep each segment independently named. A label applied to the containing HStack is
                // inherited by every child on iOS, collapsing otherwise distinct options into several
                // identically named buttons (for example two "Inference engine" controls).
                .accessibilityLabel(label(opt))
                .accessibilityValue(isSelected ? "Selected" : "Not selected")
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
        .padding(3)
        .background(Theme.surface2, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
    }
}

// MARK: - StudioButtonStyle

/// Rectangular studio buttons.
public struct StudioButtonStyle: ButtonStyle {
    public enum Kind { case primary, secondary }
    let kind: Kind
    public init(_ kind: Kind) { self.kind = kind }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaledFont(.subheadline, weight: .semibold)
            .foregroundStyle(kind == .primary ? Theme.onAccent : Theme.textPrimary)
            .padding(.horizontal, Theme.Space.lg)
            .padding(.vertical, Theme.Space.sm)
            .background {
                let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                ZStack {
                    shape.fill(kind == .primary ? Theme.accent : Theme.surface)
                    if kind == .secondary { shape.strokeBorder(Theme.hairline) }
                }
            }
            .opacity(configuration.isPressed ? 0.82 : 1)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(Motion.press, value: configuration.isPressed)
    }
}

// MARK: - Toast banner

extension View {
    /// Bottom confirmation toast (e.g. "Copied", "Deleted"), shared by every screen so the user sees
    /// feedback on whichever surface they're on.
    public func toastBanner(_ toast: String?) -> some View {
        overlay(alignment: .bottom) {
            if let toast {
                Label(toast, systemImage: "checkmark.circle.fill")
                    .scaledFont(.subheadline, weight: .medium)
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.horizontal, Theme.Space.lg).padding(.vertical, Theme.Space.md)
                    .background(Theme.surface, in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.hairline))
                    .shadow(color: .black.opacity(0.15), radius: 12, y: 4)
                    .padding(.bottom, Theme.Space.xl)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(Motion.canvas, value: toast)
    }
}

// MARK: - Interface Zoom Scale (macOS Cmd +/-/0)

private struct InterfaceScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1.0
}

public extension EnvironmentValues {
    /// Interface zoom factor controlled by Cmd +/-/0 on macOS (1.0 = 100%).
    var interfaceScale: CGFloat {
        get { self[InterfaceScaleKey.self] }
        set { self[InterfaceScaleKey.self] = newValue }
    }
}

public extension Font.TextStyle {
    /// Native macOS base point size for semantic SwiftUI text styles.
    var macBasePointSize: CGFloat {
        switch self {
        case .largeTitle: 26
        case .title: 22
        case .title2: 17
        case .title3: 15
        case .headline: 13
        case .body: 13
        case .callout: 12
        case .subheadline: 11
        case .footnote: 10
        case .caption: 10
        case .caption2: 10
        @unknown default: 13
        }
    }

    var macDefaultWeight: Font.Weight {
        switch self {
        case .headline: .semibold
        default: .regular
        }
    }
}

private struct ScaledFontModifier: ViewModifier {
    let style: Font.TextStyle
    let weight: Font.Weight?
    let design: Font.Design
    let monospacedDigit: Bool
    @Environment(\.interfaceScale) private var scale

    func body(content: Content) -> some View {
        #if os(macOS)
        let size = max(8, (style.macBasePointSize * scale).rounded())
        let base = Font.system(size: size, weight: weight ?? style.macDefaultWeight, design: design)
        content.font(monospacedDigit ? base.monospacedDigit() : base)
        #else
        let base = Font.system(style, design: design, weight: weight)
        content.font(monospacedDigit ? base.monospacedDigit() : base)
        #endif
    }
}

public extension View {
    /// Applies a semantic text style that follows Dynamic Type on iOS and scales natively with
    /// `EnvironmentValues.interfaceScale` on macOS.
    func scaledFont(_ style: Font.TextStyle, weight: Font.Weight? = nil,
                    design: Font.Design = .default, monospacedDigit: Bool = false) -> some View {
        modifier(ScaledFontModifier(style: style, weight: weight, design: design, monospacedDigit: monospacedDigit))
    }
}
