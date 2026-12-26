import SwiftUI
import UIKit

// MARK: - Design system

/// Every colour, type style, radius and spacing the app uses lives here, so the whole
/// controller reads as one instrument. Surface colours adapt to light and dark mode;
/// signal colours (accent, good, caution, danger) stay the same in both, so a warning
/// always looks like a warning.
enum Theme {
    // Surfaces
    static let background = Color(light: UIColor(red: 0.949, green: 0.949, blue: 0.961, alpha: 1),
                                  dark: UIColor(red: 0.043, green: 0.043, blue: 0.059, alpha: 1))
    static let card = Color(light: .white,
                            dark: UIColor(red: 0.094, green: 0.094, blue: 0.122, alpha: 1))
    static let raised = Color(light: UIColor(red: 0.906, green: 0.906, blue: 0.922, alpha: 1),
                              dark: UIColor(red: 0.145, green: 0.145, blue: 0.180, alpha: 1))
    static let hairline = Color(light: UIColor.black.withAlphaComponent(0.08),
                                dark: UIColor.white.withAlphaComponent(0.08))
    static let shadow = Color(light: UIColor.black.withAlphaComponent(0.10),
                              dark: UIColor.black.withAlphaComponent(0.50))

    // Text
    static let primary = Color(light: UIColor(red: 0.067, green: 0.067, blue: 0.086, alpha: 1), dark: .white)
    static let secondary = Color(light: UIColor.black.withAlphaComponent(0.56),
                                 dark: UIColor.white.withAlphaComponent(0.60))
    /// Text and icons drawn on top of the accent gradient.
    static let onAccent = Color.black

    // Signals
    static let accent = Color(red: 0.976, green: 0.451, blue: 0.086)
    static let accentBright = Color(red: 1.0, green: 0.620, blue: 0.220)
    static let good = Color(red: 0.204, green: 0.827, blue: 0.482)
    static let caution = Color(red: 0.984, green: 0.749, blue: 0.141)
    static let danger = Color(red: 0.937, green: 0.267, blue: 0.267)
    static let info = Color(red: 0.376, green: 0.647, blue: 0.980)
    /// The radar's phosphor green: a touch deeper in light mode so it reads on white.
    static let scope = Color(light: UIColor(red: 0.08, green: 0.62, blue: 0.36, alpha: 1),
                             dark: UIColor(red: 0.204, green: 0.827, blue: 0.482, alpha: 1))

    static let accentGradient = LinearGradient(colors: [accentBright, accent], startPoint: .top, endPoint: .bottom)
    static let dangerGradient = LinearGradient(colors: [Color(red: 0.97, green: 0.33, blue: 0.33), danger],
                                               startPoint: .top, endPoint: .bottom)

    static func proximity(_ centimeters: Int?) -> Color {
        guard let centimeters else { return secondary }
        if centimeters < 15 { return danger }
        if centimeters < 40 { return caution }
        return good
    }

    /// Corner radii, from big cards down to small chips.
    enum Radius {
        static let card: CGFloat = 20
        static let control: CGFloat = 14
        static let chip: CGFloat = 10
    }

    /// The spacing scale. Stick to these so gaps line up across tabs.
    enum Space {
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 24
    }

    /// Type styles. All are built on text styles, so they follow Dynamic Type.
    enum Typography {
        static let screenTitle = Font.system(.title3, design: .rounded, weight: .bold)
        static let cardTitle = Font.system(.subheadline, design: .rounded, weight: .semibold)
        static let body = Font.system(.body, design: .rounded, weight: .medium)
        static let label = Font.system(.subheadline, design: .rounded, weight: .semibold)
        static let caption = Font.system(.caption, design: .rounded, weight: .semibold)
        static let micro = Font.system(.caption2, design: .rounded, weight: .heavy)
        static let value = Font.system(.title2, design: .rounded, weight: .bold)
        static let readout = Font.system(.headline, design: .rounded, weight: .bold)
        static let mono = Font.system(.caption, design: .monospaced)
    }
}

extension Color {
    /// A colour that follows the current light or dark appearance.
    init(light: UIColor, dark: UIColor) {
        self.init(uiColor: UIColor { $0.userInterfaceStyle == .dark ? dark : light })
    }
}

// MARK: - Appearance

/// The user's light/dark choice. Dark is the default: it is easier on the eyes
/// outdoors at dusk and keeps the camera picture the brightest thing on screen.
enum AppearancePreference: String, CaseIterable, Identifiable {
    case system, dark, light

    static let storageKey = "appearance"
    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: "Automatic"
        case .dark: "Dark"
        case .light: "Light"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .dark: .dark
        case .light: .light
        }
    }
}

// MARK: - Haptics

/// One place for the controller's haptic vocabulary, usable from views and from gesture code.
@MainActor
enum Haptics {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let rigid = UIImpactFeedbackGenerator(style: .rigid)
    private static let heavy = UIImpactFeedbackGenerator(style: .heavy)
    private static let selectionGenerator = UISelectionFeedbackGenerator()
    private static let notification = UINotificationFeedbackGenerator()

    /// Call when a touch begins, so the first tick has no lag.
    static func prepare() {
        light.prepare()
        selectionGenerator.prepare()
    }

    static func tap() { light.impactOccurred() }
    static func detent() { rigid.impactOccurred(intensity: 0.7) }
    static func selection() { selectionGenerator.selectionChanged() }
    static func stop() { heavy.impactOccurred() }
    static func success() { notification.notificationOccurred(.success) }
    static func warning() { notification.notificationOccurred(.warning) }
}

// MARK: - Shared components

/// The page backdrop with a soft orange glow from the top.
struct Backdrop: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            Theme.background
            RadialGradient(
                colors: [Theme.accent.opacity(colorScheme == .dark ? 0.16 : 0.10), .clear],
                center: .top, startRadius: 10, endRadius: 420
            )
        }
        .ignoresSafeArea()
    }
}

struct Card<Content: View>: View {
    var title: String?
    var symbol: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            if let title {
                HStack(spacing: 6) {
                    if let symbol { Image(systemName: symbol).foregroundStyle(Theme.accent) }
                    Text(title)
                }
                .font(Theme.Typography.cardTitle)
                .foregroundStyle(Theme.secondary)
                .accessibilityAddTraits(.isHeader)
            }
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).strokeBorder(Theme.hairline)
        }
    }
}

/// A slider with a large live value, used for every setting.
struct SettingSlider: View {
    let title: String
    var hint: String?
    let unit: String
    let range: ClosedRange<Double>
    let step: Double
    let value: Int
    let onChange: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(Theme.Typography.body)
                Spacer()
                Text("\(value)")
                    .font(Theme.Typography.value)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                if !unit.isEmpty {
                    Text(unit).font(.system(.footnote, design: .rounded)).foregroundStyle(Theme.secondary)
                }
            }
            .accessibilityHidden(true)
            Slider(
                value: Binding(get: { Double(value) }, set: { onChange(Int($0)) }),
                in: range,
                step: step
            )
            .tint(Theme.accent)
            .accessibilityLabel(title)
            .accessibilityValue(unit.isEmpty ? "\(value)" : "\(value) \(unit == "cm" ? "centimeters" : unit)")
            if let hint {
                Text(hint).font(.footnote).foregroundStyle(Theme.secondary)
            }
        }
    }
}

struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// A compact rounded button for rows such as Use, View and Delete.
struct PillButton: View {
    let title: String
    var tint: Color = Theme.raised
    var foreground: Color = Theme.primary
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(Theme.Typography.label)
                .foregroundStyle(foreground)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background(tint, in: Capsule())
        }
        .buttonStyle(PressableStyle())
    }
}

/// Deletes on the second tap, so a stray tap can't lose a saved run.
struct ConfirmDeleteButton: View {
    let action: () -> Void
    @State private var armed = false

    var body: some View {
        PillButton(
            title: armed ? "Sure?" : "Delete",
            tint: armed ? Theme.danger : Theme.raised,
            foreground: armed ? .white : Theme.primary
        ) {
            if armed {
                action()
            } else {
                armed = true
                Haptics.warning()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { armed = false }
            }
        }
        .accessibilityHint(armed ? "Tap again to delete" : "Tap twice to delete")
    }
}

/// A small two- or three-way switch, used for the Drive tab's view and control choices.
struct SegmentedChips<Value: Hashable>: View {
    let options: [(value: Value, symbol: String, label: String)]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options.indices, id: \.self) { index in
                let option = options[index]
                let selected = option.value == selection
                Button {
                    guard !selected else { return }
                    Haptics.selection()
                    withAnimation(.snappy(duration: 0.22)) { selection = option.value }
                } label: {
                    Label(option.label, systemImage: option.symbol)
                        .labelStyle(.titleAndIcon)
                        .font(Theme.Typography.caption)
                        .lineLimit(1)
                        .foregroundStyle(selected ? Theme.onAccent : Theme.secondary)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 30)
                        .background {
                            if selected { Capsule().fill(Theme.accentGradient) }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Theme.card, in: Capsule())
        .overlay { Capsule().strokeBorder(Theme.hairline) }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }
}

extension CarMode {
    var symbol: String {
        switch self {
        case .standby: "power"
        case .manual: "gamecontroller.fill"
        case .obstacle: "exclamationmark.triangle.fill"
        case .line: "point.topleft.down.curvedto.point.bottomright.up.fill"
        case .radar: "dot.radiowaves.left.and.right"
        case .follow: "figure.walk"
        case .scan: "scope"
        case .cop: "light.beacon.max.fill"
        }
    }

    /// Modes where the car moves by itself.
    var isAutonomous: Bool { self != .standby && self != .manual && self != .radar && self != .scan }
}
