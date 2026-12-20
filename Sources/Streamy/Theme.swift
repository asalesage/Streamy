import SwiftUI
import AppKit
import StreamyCore

/// Semantic tokens. Dark-room first; light values keep the same roles.
enum Theme {
    static func dynamic(dark: NSColor, light: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }
    static func hex(_ v: UInt32, _ a: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                blue: CGFloat(v & 0xFF) / 255, alpha: a)
    }

    static let canvas = dynamic(dark: hex(0x111111), light: hex(0xF5F5F7))
    static let card = dynamic(dark: hex(0x1E1E1E), light: hex(0xFFFFFF))
    static let control = dynamic(dark: hex(0x2C2C2C), light: hex(0xE9E9EB))
    static let controlHover = dynamic(dark: hex(0x3A3A3A), light: hex(0xDCDCE0))
    /// The chosen half of a switch, raised above `control`.
    static let selected = dynamic(dark: hex(0x505050), light: hex(0xFFFFFF))
    static let textPrimary = dynamic(dark: hex(0xF2F2F2), light: hex(0x1D1D1F))
    static let textSecondary = dynamic(dark: hex(0x9E9E9E), light: hex(0x5F5F64))

    static let shadow = dynamic(dark: NSColor(white: 0, alpha: 0.45), light: NSColor(white: 0, alpha: 0.08))

    // Semantic only — never decorative.
    static let healthy = Color(nsColor: hex(0x34C759))
    static let warning = dynamic(dark: hex(0xFF9F0A), light: hex(0xA84B00))
    static let onAir = Color(nsColor: hex(0xFF3B30))
    /// Behind white text, where the brighter red is too light to read.
    static let onAirFill = Color(nsColor: hex(0xDC2B20))

    // The preview is black in both appearances, so text on it doesn't follow them.
    static let onVideo = Color.white.opacity(0.65)
    static let warningOnVideo = Color(nsColor: hex(0xFF9F0A))

    // 8pt grid
    static let windowPadding: CGFloat = 16
    static let cardGap: CGFloat = 12
    static let cardRadius: CGFloat = 12
    static let controlRadius: CGFloat = 8

    /// Strong ease-out: most of the change lands in the first few frames.
    static func easeOut(_ duration: Double) -> Animation { .timingCurve(0.23, 1, 0.32, 1, duration: duration) }
}

/// Five text sizes. Emphasis comes from weight and color, not from a sixth size.
enum TypeSize: CGFloat { case caption = 12, body = 13, heading = 15, title = 20, metric = 24 }

extension Font {
    static func ui(_ size: TypeSize, _ weight: Font.Weight = .regular, mono: Bool = false) -> Font {
        .system(size: size.rawValue, weight: weight, design: mono ? .monospaced : .default)
    }
}

// MARK: - Press and hover feedback

/// Down is instant, up is a little softer. With Reduce Motion the color change alone does the job.
struct PressScale: ViewModifier {
    var pressed: Bool
    var scale: CGFloat = 0.97
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content.scaleEffect(pressed && !reduceMotion ? scale : 1)
            .animation(Theme.easeOut(pressed ? 0.1 : 0.16), value: pressed)
    }
}

/// Every filled button: quiet ones sit on `control`, the main action passes its own colors.
struct StreamyButtonStyle: ButtonStyle {
    var fill: Color? = nil
    var text: Color = Theme.textPrimary
    var height: CGFloat = 28
    var size: TypeSize = .body
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration, style: self) }

    struct Look: View {
        let configuration: ButtonStyle.Configuration
        let style: StreamyButtonStyle
        @Environment(\.isEnabled) private var isEnabled
        @StateObject private var hover = Flag()

        private var background: Color {
            guard isEnabled else { return Theme.control }
            let active = hover.on || configuration.isPressed
            guard let fill = style.fill else { return active ? Theme.controlHover : Theme.control }
            return fill.opacity(configuration.isPressed ? 0.82 : (hover.on ? 0.91 : 1))
        }

        var body: some View {
            configuration.label
                .font(.ui(style.size, style.fill == nil ? .medium : .semibold))
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, style.height > 28 ? 14 : 12).padding(.vertical, 5)
                .frame(minHeight: style.height)
                .foregroundStyle(isEnabled ? style.text : Theme.textSecondary.opacity(0.7))
                .background(background, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                .modifier(PressScale(pressed: configuration.isPressed, scale: style.height > 40 ? 0.985 : 0.97))
                .onHover { hover.on = $0 }
        }
    }
}

/// Clear until touched: icon buttons, list rows and the client name.
struct SoftButtonStyle: ButtonStyle {
    var selected = false
    var padding: CGFloat = 0
    var square: CGFloat? = nil
    var capsule = false
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration, style: self) }

    struct Look: View {
        let configuration: ButtonStyle.Configuration
        let style: SoftButtonStyle
        @Environment(\.isEnabled) private var isEnabled
        @StateObject private var hover = Flag()
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: style.capsule ? 14 : Theme.controlRadius, style: .continuous)
            let active = isEnabled && (hover.on || configuration.isPressed)
            configuration.label
                .padding(style.padding)
                .frame(width: style.square, height: style.square)
                .background(style.selected || style.capsule ? (active ? Theme.controlHover : Theme.control) : Theme.control.opacity(active ? 1 : 0), in: shape)
                .contentShape(shape)
                .opacity(isEnabled ? 1 : 0.4)
                .modifier(PressScale(pressed: configuration.isPressed, scale: style.square == nil ? 0.985 : 0.94))
                .onHover { hover.on = $0 }
        }
    }
}

/// A text field that shows where typing will go.
struct StreamyField: View {
    var prompt: String
    @Binding var text: String
    var invalid = false
    var mono = false
    var secure = false
    var label: String
    /// Put the cursor here when the field appears, so a new form is ready to type into.
    var autofocus = false
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if secure { SecureField("", text: $text, prompt: Text(prompt)) }
            else { TextField("", text: $text, prompt: Text(prompt)) }
        }
        .textFieldStyle(.plain).font(.ui(mono ? .caption : .body, mono: mono))
        .focused($focused)
        .padding(.horizontal, 10).frame(height: 32)
        .modifier(FieldSurface(focused: focused, invalid: invalid))
        .accessibilityLabel(label)
        .onAppear { if autofocus { DispatchQueue.main.async { focused = true } } }
    }
}

struct FieldSurface: ViewModifier {
    var focused: Bool
    var invalid = false
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        content
            .background(invalid ? Theme.warning.opacity(0.16) : Theme.control, in: shape)
            // The system's own focus ring color, only while typing here.
            .background(shape.inset(by: -3).fill(Color(nsColor: .keyboardFocusIndicatorColor)).opacity(focused ? 1 : 0))
    }
}

/// Two choices side by side, without the outline the system one draws.
struct AspectSwitch: View {
    @Binding var aspect: Aspect
    var body: some View {
        HStack(spacing: 2) {
            ForEach(Aspect.allCases, id: \.self) { a in
                Button { aspect = a } label: {
                    Text(a.rawValue).font(.ui(.caption, .medium).monospacedDigit())
                        .foregroundStyle(a == aspect ? Theme.textPrimary : Theme.textSecondary)
                        .frame(width: 52, height: 28)
                        .background(Theme.selected.opacity(a == aspect ? 1 : 0), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(a == .landscape ? "Landscape 16 by 9" : "Vertical 9 by 16")
                .accessibilityAddTraits(a == aspect ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Theme.control, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
    }
}

/// The one raised surface. No outline: it separates from the canvas by tone.
struct Panel: ViewModifier {
    var radius: CGFloat = Theme.cardRadius
    func body(content: Content) -> some View {
        content.background {
            RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Theme.card)
                .shadow(color: Theme.shadow, radius: 10, y: 4)
        }
    }
}

extension View {
    func panel(radius: CGFloat = Theme.cardRadius) -> some View { modifier(Panel(radius: radius)) }
}

enum DotStyle { case healthy, warning, onAir, idle }

struct StatusDot: View {
    var style: DotStyle
    var size: CGFloat = 8
    var body: some View {
        Group {
            switch style {
            case .healthy: Circle().fill(Theme.healthy)
            case .warning: Circle().fill(Theme.warning)
            case .onAir: Circle().fill(Theme.onAir)
            case .idle: Circle().strokeBorder(Theme.textSecondary, lineWidth: 1.5)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

final class Flag: ObservableObject { @Published var on = false }
