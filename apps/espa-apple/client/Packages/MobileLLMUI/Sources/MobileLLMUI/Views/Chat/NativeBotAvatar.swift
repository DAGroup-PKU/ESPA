// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import AppUI
import SwiftUI

struct NativeBotAppearance {
    private static let palette: [(name: String, label: String, hex: String, previous: String)] = [
        ("white", "staff white", "FFFFFF", ""), ("violet", "executive violet", "A97EFE", "8B5CF6"),
        ("green", "emerald", "00C972", "10B981"), ("orange", "forge orange", "FF781C", "F97316"),
        ("cyan", "cyber cyan", "1CC3B0", "06B6D4"), ("blue", "cobalt blue", "2A92FE", "3B82F6"),
        ("yellow", "amber gold", "FFAF38", "EAB308"), ("brown", "caramel bronze", "A27952", "8D6E63"),
        ("red", "crimson red", "FF3E51", "EF4444"), ("magenta", "neon pink", "FF5EB1", "EC4899"),
        ("gray", "slate silver", "94A3B8", "64748B"),
    ]

    let shape: Int
    let plated: Bool
    let rgb: UInt32
    let seed: Int

    init(id: String, color: String?, avatarSet: String?) {
        seed = abs(Int(id.utf16.reduce(Int32(0)) { ($0 &* 31) &+ Int32($1) }))
        let value = color.flatMap { $0.isEmpty || NativeBotPhoto.isPicture($0) ? nil : $0 } ?? "#F97316"
        let parts = value.components(separatedBy: "::shape_")
        plated = parts.count == 1 && avatarSet == "rakazo"
        if parts.count > 1 {
            let index = parts[1].utf8.allSatisfy { (48...57).contains($0) } ? Int(parts[1]) ?? 0 : 0
            shape = index <= 9_007_199_254_740_991 ? index % 8 : 0
        } else {
            shape = plated ? seed % 8 : [0, 1, 2, 3, 4, 5, 6, 6, 2, 7][seed % 10]
        }

        let raw = parts[0].isEmpty ? "#F97316" : parts[0]
        let normalized = raw.lowercased()
        if let entry = Self.palette.first(where: {
            $0.name == normalized || $0.label == normalized || "#" + $0.hex.lowercased() == normalized
                || (!$0.previous.isEmpty && "#" + $0.previous.lowercased() == normalized)
        }) {
            rgb = UInt32(entry.hex, radix: 16) ?? 0xFF781C
        } else if raw.hasPrefix("#"), raw.dropFirst().allSatisfy(\.isHexDigit), [4, 7].contains(raw.count) {
            let digits = raw.dropFirst()
            let hex = digits.count == 3 ? digits.map { String(repeating: $0, count: 2) }.joined() : String(digits)
            rgb = UInt32(hex, radix: 16) ?? 0xFF781C
        } else {
            let hash = id.utf16.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
            let value = hash &+ 1_831_565_813
            var mixed = (value ^ (value >> 15)) &* (1 | value)
            mixed = (mixed &+ ((mixed ^ (mixed >> 7)) &* (61 | mixed))) ^ mixed
            let index = Int((UInt64(mixed ^ (mixed >> 14)) * UInt64(Self.palette.count)) >> 32)
            rgb = UInt32(Self.palette[index].hex, radix: 16) ?? 0xFF781C
        }
    }

    var blink: NativeBotBlinkSchedule {
        let period = 4.6 + Double(seed % 29) / 10
        return NativeBotBlinkSchedule(period: period, offset: Double(seed % 997) / 997 * period)
    }

    func paint(shade: Double = 1, rim: Bool = false) -> Color {
        func channel(_ offset: Int) -> Double {
            let value = Double((rgb >> offset) & 255) / 255
            return rim ? value + (1 - value) * 0.9 : min(1, value * shade)
        }
        return Color(red: channel(16), green: channel(8), blue: channel(0))
    }
}

struct NativeBotBlinkSchedule: TimelineSchedule {
    let period: TimeInterval
    let offset: TimeInterval
    private static let duration = 0.24

    func scale(at time: TimeInterval) -> CGFloat {
        let elapsed = time + offset - floor((time + offset) / period) * period
        guard elapsed < Self.duration else { return 1 }
        return 1 - 0.88 * sin(.pi * elapsed / Self.duration)
    }

    func entries(from startDate: Date, mode: Mode) -> some Sequence<Date> {
        let start = startDate.timeIntervalSinceReferenceDate
        let startOfBlink = floor((start + offset) / period) * period - offset
        let frameCount = mode == .lowFrequency ? 2 : 7
        return sequence(state: (cycle: startOfBlink, frame: 0), next: { state in
            let time = state.cycle + Self.duration * Double(state.frame) / Double(frameCount - 1)
            state.frame += 1
            if state.frame == frameCount { state = (state.cycle + period, 0) }
            return Date(timeIntervalSinceReferenceDate: time)
        }).lazy.filter { $0 >= startDate }
    }
}

/// Only the avatar observes generation deltas. The sidebar and chat header keep their stable
/// conversation and streaming identifiers while the local pose follows the model phase.
struct NativeConversationBotAvatar: View {
    let id: String
    let bot: NativeChatBot?
    let chat: ChatStore
    var size: CGFloat = 28
    var working: Bool
    var idleMotion = true

    var body: some View {
        NativeBotAvatar(id: id, bot: bot, size: size, working: working, idleMotion: idleMotion,
                        phase: working && bot?.avatarSet == "rakazo" ? chat.streaming?.phase : nil)
    }
}

struct NativeBotAvatar: View {
    let id: String
    var bot: NativeChatBot?
    var size: CGFloat = 28
    var working = false
    var idleMotion = true
    var phase: StreamingState.Phase?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var pointer: CGPoint?
    @State private var decodedPhoto: (value: String, image: CGImage)?

    var body: some View {
        let appearance = NativeBotAppearance(id: id, color: bot?.color, avatarSet: bot?.avatarSet)
        let showsPhoto = decodedPhoto?.value == bot?.color && decodedPhoto != nil
        let motionEnabled = !reduceMotion && scenePhase == .active
        Group {
            if motionEnabled && working {
                TimelineView(.animation(minimumInterval: 1.0 / 24)) { timeline in
                    avatar(appearance, time: timeline.date.timeIntervalSinceReferenceDate)
                }
            } else if motionEnabled && idleMotion && !showsPhoto {
                TimelineView(appearance.blink) { timeline in
                    avatar(appearance, time: timeline.date.timeIntervalSinceReferenceDate)
                }
            } else {
                avatar(appearance, time: nil)
            }
        }
        .frame(width: size, height: size)
        .onContinuousHover { hover in
            switch hover {
            case let .active(location): pointer = location
            case .ended: pointer = nil
            }
        }
        .accessibilityHidden(true)
        .task(id: bot?.color) {
            if let value = bot?.color, NativeBotPhoto.isPicture(value) {
                let work = Task.detached(priority: .utility) { NativeBotPhoto.preview(value) }
                let image = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                guard !Task.isCancelled else { return }
                if let image {
                    decodedPhoto = (value, image)
                } else {
                    decodedPhoto = nil
                }
            } else {
                decodedPhoto = nil
            }
        }
    }

    private func avatar(_ appearance: NativeBotAppearance, time: TimeInterval?) -> some View {
        ZStack {
            if let decodedPhoto, decodedPhoto.value == bot?.color {
                Image(decorative: decodedPhoto.image, scale: 1).resizable().scaledToFill()
                    .frame(width: size, height: size).clipShape(Circle())
                    .overlay { Circle().strokeBorder(Theme.hairline) }
            } else {
                Canvas { context, dimensions in
                    drawFace(in: context, dimensions: dimensions, appearance: appearance, time: time)
                }
            }
            if working { workingRing(time: time) }
        }
        .frame(width: size, height: size)
    }

    private func workingRing(time: TimeInterval?) -> some View {
        let rotation: Double = time.map { $0.truncatingRemainder(dividingBy: 1.5) * 240 } ?? -90
        let gradient = AngularGradient(colors: [Theme.accent.opacity(0.18), Theme.accent], center: .center,
                                       startAngle: .zero, endAngle: .degrees(130))
        let style = StrokeStyle(lineWidth: max(1.5, size * 0.05), lineCap: .round)
        return Circle().trim(from: 0, to: 0.36)
            .stroke(gradient, style: style)
            .rotationEffect(.degrees(rotation))
            .frame(width: size + 4, height: size + 4)
            .allowsHitTesting(false)
    }

    private func drawFace(in context: GraphicsContext, dimensions: CGSize, appearance: NativeBotAppearance,
                          time: TimeInterval?) {
        var context = context
        context.scaleBy(x: dimensions.width / 100, y: dimensions.height / 100)
        let head = Self.heads[appearance.shape]
        if appearance.plated {
            let plate = Path(roundedRect: CGRect(x: 0.5, y: 0.5, width: 99, height: 99), cornerRadius: 23)
            context.fill(plate, with: .color(Theme.surface2))
            context.stroke(plate, with: .color(Theme.hairline), lineWidth: 1)
            context.fill(head, with: .linearGradient(
                Gradient(colors: [appearance.paint(shade: 1.12), appearance.paint(shade: 0.96)]),
                startPoint: .zero, endPoint: CGPoint(x: 80, y: 100)))
            context.fill(Path(roundedRect: CGRect(x: 26, y: 35, width: 48, height: 28), cornerRadius: 8),
                         with: .color(appearance.paint(shade: 0.55).opacity(0.24)))
            context.fill(Path(roundedRect: CGRect(x: 38, y: 69.5, width: 24, height: 3), cornerRadius: 1.5),
                         with: .color(appearance.paint(shade: 0.55)))
            context.fill(Path(roundedRect: CGRect(x: 28, y: 28, width: 44, height: 2), cornerRadius: 1),
                         with: .color(appearance.paint(rim: true).opacity(0.6)))
        } else {
            context.fill(head, with: .color(appearance.paint()))
        }
        let red: Double = Double((appearance.rgb >> 16) & 255)
        let green: Double = Double((appearance.rgb >> 8) & 255)
        let blue: Double = Double(appearance.rgb & 255)
        let brightness: Double = (0.2126 * red + 0.7152 * green + 0.0722 * blue) / 255
        let thinking = appearance.plated && phase == .thinking
        let writing = appearance.plated && phase == .answering
        let expression: CGFloat = writing ? 0.62 : thinking ? 0.8 : 1
        let eyeHeight: CGFloat = 9 * expression * (time.map(appearance.blink.scale(at:)) ?? 1)
        let hoverX: CGFloat = pointer.map { (min(max($0.x / size, 0), 1) - 0.5) * 7 } ?? 0
        let hoverY: CGFloat = pointer.map { (min(max($0.y / size, 0), 1) - 0.5) * 5 } ?? 0
        let thinkingSide: CGFloat = appearance.seed.isMultiple(of: 2) ? -3 : 3
        let lookX: CGFloat = thinking ? thinkingSide : reduceMotion || working ? 0 : hoverX
        let lookY: CGFloat = writing ? 9 : thinking ? -4 : reduceMotion || working ? 0 : hoverY
        if !appearance.plated, bot?.color?.contains("::shape_") != true {
            let tilt = Angle.degrees(appearance.seed.isMultiple(of: 2) ? -2 : 2)
            context.translateBy(x: 50, y: 50)
            context.rotate(by: tilt)
            context.translateBy(x: -50, y: -50)
        }
        for center: CGFloat in [37, 63] {
            let rect = CGRect(x: center - 6 + lookX, y: 49 - eyeHeight / 2 + lookY, width: 12, height: eyeHeight)
            let eye = appearance.plated ? Path(ellipseIn: rect) : Path(roundedRect: rect, cornerRadius: eyeHeight / 2)
            context.fill(eye, with: .color(brightness < 0.43 ? .white : Color(red: 16/255, green: 16/255, blue: 20/255)))
        }
        if writing, size >= 24 { drawKeyboard(in: context, time: time) }
    }

    private func drawKeyboard(in context: GraphicsContext, time: TimeInterval?) {
        let shell = Path(roundedRect: CGRect(x: 22, y: 75, width: 56, height: 22), cornerRadius: 3)
        context.fill(shell, with: .color(Theme.surface2))
        context.stroke(shell, with: .color(Theme.textSecondary), lineWidth: 2.5)
        let leftActive = time.map { sin($0 * 10) > 0 }
        for (right, start) in [(false, 29.0), (true, 54.0)] {
            let keys = Path { path in
                for offset in [0.0, 11.0] {
                    path.move(to: CGPoint(x: start + offset, y: 82))
                    path.addLine(to: CGPoint(x: start + offset + 6, y: 82))
                }
            }
            let active = leftActive.map { $0 != right } ?? false
            context.stroke(keys, with: .color(active ? Theme.accent : Theme.textSecondary), lineWidth: 2.5)
        }
        let space = Path(roundedRect: CGRect(x: 36, y: 89, width: 28, height: 2), cornerRadius: 1)
        context.fill(space, with: .color(Theme.textSecondary))
    }

    private static let heads: [Path] = [
        "M46 9H54V20H72Q83 20 83 32V38H91V62H83V72Q83 82 72 82H28Q17 82 17 72V62H9V38H17V32Q17 20 28 20H46ZM42 85H58V91H42Z",
        "M28 17H72L86 31V67L72 83H28L14 67V31ZM4 36H11V63H4ZM89 36H96V63H89ZM39 7H61V14H39Z",
        "M22 26L32 17H68L78 26V75L67 84H33L22 75ZM9 32H18V68H9ZM82 32H91V68H82ZM45 5H55V14H45Z",
        "M20 24Q20 15 29 15H71Q80 15 80 24V36H90V65H80V76Q80 85 71 85H29Q20 85 20 76V65H10V36H20ZM34 5H42V12H34ZM58 5H66V12H58Z",
        "M50 13L80 24L88 49L80 75L65 85H35L20 75L12 49L20 24ZM46 2H54V11H46ZM4 40H9V60H4ZM91 40H96V60H91Z",
        "M16 29L31 15H69L84 29V71L69 85H31L16 71ZM4 31H12V69H4ZM88 31H96V69H88ZM28 5H37V12H28ZM63 5H72V12H63Z",
        "M25 18H75V27H84V72L72 84H28L16 72V27H25ZM5 41H12V61H5ZM88 41H95V61H88ZM44 4H56V14H44Z",
        "M30 16H70L83 29V40H91V64H83L73 83H27L17 64H9V40H17V29ZM25 4H34V13H25ZM66 4H75V13H66Z",
    ].map { source in
        let tokens = source.matches(of: #/[A-Z]|[0-9]+/#).map { String($0.output) }
        var index = 0
        func coordinate() -> CGFloat {
            defer { index += 1 }
            return CGFloat(Int(tokens[index]) ?? 0)
        }
        func point() -> CGPoint { CGPoint(x: coordinate(), y: coordinate()) }
        return Path { path in
            while index < tokens.count {
                let command = tokens[index]
                index += 1
                switch command {
                case "M": path.move(to: point())
                case "L": path.addLine(to: point())
                case "H": path.addLine(to: CGPoint(x: coordinate(), y: path.currentPoint?.y ?? 0))
                case "V": path.addLine(to: CGPoint(x: path.currentPoint?.x ?? 0, y: coordinate()))
                case "Q":
                    let control = point()
                    path.addQuadCurve(to: point(), control: control)
                case "Z": path.closeSubpath()
                default: break
                }
            }
        }
    }
}
