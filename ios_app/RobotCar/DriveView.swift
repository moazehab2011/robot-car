import SwiftUI

/// What the top panel of the Drive tab shows.
enum DeckView: String, CaseIterable {
    case camera, radar
}

/// How the car is steered.
enum DriveControl: String, CaseIterable {
    case buttons, stick
}

struct DriveView: View {
    @Environment(CarLink.self) private var link
    @AppStorage("deckView") private var deck = DeckView.camera
    @AppStorage("driveControl") private var control = DriveControl.buttons

    var body: some View {
        VStack(spacing: Theme.Space.s) {
            // In Radar view the panel gives up some height to the sonar aim row,
            // so the controls below stay in the same place.
            SensorDeck(view: deck, height: deck == .radar ? 148 : 196)
                .padding(.horizontal, Theme.Space.l)
            if deck == .radar {
                ServoAimControl(compact: true)
                    .frame(minHeight: 40)
                    .padding(.horizontal, Theme.Space.l)
                    .transition(.opacity)
            }

            HStack {
                SegmentedChips(options: [
                    (DeckView.camera, "video.fill", "Camera"),
                    (DeckView.radar, "dot.radiowaves.left.and.right", "Radar"),
                ], selection: $deck)
                Spacer(minLength: Theme.Space.s)
                SegmentedChips(options: [
                    (DriveControl.buttons, "dpad.fill", "Pad"),
                    (DriveControl.stick, "circle.circle.fill", "Stick"),
                ], selection: $control)
            }
            .padding(.horizontal, Theme.Space.l)

            // Outside the scroll view, so holding a control can never turn into a scroll.
            Group {
                switch control {
                case .buttons: DriveDial(size: 208, buttonSize: 64)
                case .stick: DriveStick(size: 208)
                }
            }
            .transition(.opacity.combined(with: .scale(scale: 0.96)))
            .onChange(of: control) { _, _ in link.releaseDrive() }

            ScrollView {
                VStack(spacing: 10) {
                    Card {
                        SettingSlider(
                            title: control == .stick ? "Top speed" : "Speed",
                            hint: control == .stick ? "The stick goes from slow at the centre up to this speed at the edge." : nil,
                            unit: "", range: 80...255, step: 5,
                            value: link.settings.speed
                        ) { link.setSpeed($0) }
                    }
                    ModeGrid()
                    SoundRow()
                    GuardRow()
                }
                .padding(.horizontal, Theme.Space.l)
                .padding(.bottom, 4)
            }
            .scrollIndicators(.hidden)
        }
    }
}

// MARK: - Camera / radar panel

private struct SensorDeck: View {
    @Environment(CarLink.self) private var link
    let view: DeckView
    let height: CGFloat

    var body: some View {
        switch view {
        case .camera:
            CameraPreview(height: height)
        case .radar:
            RadarScope(
                sweep: link.sweep,
                seenAt: link.sweepSeenAt,
                angle: link.servoAngle,
                live: link.isConnected
            )
            .padding(.horizontal, Theme.Space.s)
            .padding(.top, Theme.Space.s)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.hairline) }
        }
    }
}

// MARK: - Button pad

struct DriveDial: View {
    @Environment(CarLink.self) private var link
    var size: CGFloat = 256
    var buttonSize: CGFloat = 72

    var body: some View {
        ZStack {
            ControlBase(size: size)

            DistanceHub(distance: link.distance, enabled: link.isConnected, canDrive: link.mode?.canDrive ?? true)

            VStack {
                DriveButton(command: "F", symbol: "chevron.up", label: "Forward", size: buttonSize)
                Spacer()
                DriveButton(command: "B", symbol: "chevron.down", label: "Backward", size: buttonSize)
            }
            .padding(8)
            HStack {
                DriveButton(command: "L", symbol: "arrow.counterclockwise", label: "Spin left", size: buttonSize)
                Spacer()
                DriveButton(command: "R", symbol: "arrow.clockwise", label: "Spin right", size: buttonSize)
            }
            .padding(8)
        }
        .frame(width: size, height: size)
        .onDisappear { link.releaseDrive() }
    }
}

/// The round plate under the pad and the stick.
private struct ControlBase: View {
    let size: CGFloat

    var body: some View {
        Circle()
            .fill(RadialGradient(colors: [Theme.raised, Theme.card], center: .center, startRadius: 20, endRadius: size / 2))
            .overlay { Circle().strokeBorder(Theme.hairline) }
            .shadow(color: Theme.shadow, radius: 14, y: 8)
    }
}

private struct DistanceHub: View {
    let distance: Int?
    let enabled: Bool
    let canDrive: Bool

    var body: some View {
        let color = Theme.proximity(distance)
        VStack(spacing: 0) {
            if !enabled {
                Image(systemName: "wifi.slash").font(.title3).foregroundStyle(Theme.secondary)
            } else if !canDrive {
                Text("Choose\nManual")
                    .multilineTextAlignment(.center)
                    .font(.system(.footnote, design: .rounded, weight: .semibold))
                    .foregroundStyle(Theme.secondary)
            } else if let distance, distance < 200 {
                Text("\(distance)")
                    .font(Theme.Typography.value)
                    .monospacedDigit()
                    .foregroundStyle(color)
                    .contentTransition(.numericText())
                Text("cm").font(.system(.caption2, design: .rounded)).foregroundStyle(Theme.secondary)
            } else {
                Text("Clear")
                    .font(.system(.subheadline, design: .rounded, weight: .bold))
                    .foregroundStyle(distance == nil ? Theme.secondary : color)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        if !enabled { return "Not connected" }
        if !canDrive { return "Choose Manual mode to drive" }
        return distance.map { $0 < 200 ? "Distance \($0) centimeters" : "Path clear" } ?? "No distance reading"
    }
}

private struct DriveButton: View {
    @Environment(CarLink.self) private var link
    let command: String
    let symbol: String
    let label: String
    var size: CGFloat = 72
    @GestureState private var pressed = false

    private var enabled: Bool { link.isConnected && (link.mode?.canDrive ?? true) }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.36, weight: .bold))
            .foregroundStyle(pressed ? Theme.onAccent : Theme.primary)
            .frame(width: size, height: size)
            .background {
                Circle()
                    .fill(pressed ? AnyShapeStyle(Theme.accentGradient) : AnyShapeStyle(Theme.background.opacity(0.75)))
                    .overlay { Circle().strokeBorder(pressed ? .clear : Theme.hairline) }
                    .shadow(color: pressed ? Theme.accent.opacity(0.7) : .clear, radius: 14)
            }
            .scaleEffect(pressed ? 0.94 : 1)
            .animation(.spring(response: 0.18, dampingFraction: 0.7), value: pressed)
            .opacity(enabled ? 1 : 0.35)
            .contentShape(Circle())
            .gesture(
                // GestureState also resets if the system cancels the touch, so the car always gets its stop.
                DragGesture(minimumDistance: 0).updating($pressed) { _, state, _ in state = true }
            )
            .onChange(of: pressed) { _, isPressed in
                if isPressed { link.drive(command) } else { link.endDrive() }
            }
            // GestureState is thrown away with the view, so onChange never sees the release.
            .onDisappear { if link.heldCommand == command { link.endDrive() } }
            .allowsHitTesting(enabled)
            .sensoryFeedback(.impact(weight: .light), trigger: pressed) { _, isPressed in isPressed }
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(enabled ? "Double-tap to move briefly. In normal use, press and hold." : "Unavailable until the car is in Manual mode")
            .accessibilityAction { link.nudge(command) }
    }
}

// MARK: - Analog stick

/// A thumbstick for the same four drive commands as the pad.
///
/// The firmware only knows F/B/L/R/S plus a speed (V), so the stick's angle picks the
/// command and its distance from the centre sets the speed, from the slowest the car
/// accepts (80) up to the Top speed slider. Direction changes need the thumb to move a
/// clear 12 degrees past a sector boundary, so a thumb resting on a diagonal doesn't make
/// the car flick between commands. Letting go sends S, then puts the saved speed back.
/// The heartbeat is untouched: CarLink repeats the held command with it exactly as it
/// does for the pad.
struct DriveStick: View {
    @Environment(CarLink.self) private var link
    var size: CGFloat = 208

    @GestureState private var touch: CGPoint?
    @State private var command: String?
    @State private var throttle = 0.0
    @State private var speed: Int?

    private static let deadZone = 0.22
    private static let hysteresis = 12.0
    private static let minimumSpeed = 80

    private var knobSize: CGFloat { size * 0.36 }
    private var travel: CGFloat { size / 2 - knobSize / 2 - 6 }
    private var enabled: Bool { link.isConnected && (link.mode?.canDrive ?? true) }

    var body: some View {
        ZStack {
            ControlBase(size: size)

            // Throttle ring.
            Circle()
                .trim(from: 0, to: throttle)
                .stroke(Theme.accentGradient, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(5)
                .opacity(command == nil ? 0 : 1)

            // Dead zone.
            Circle()
                .strokeBorder(Theme.hairline, style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
                .frame(width: knobSize + travel * 2 * Self.deadZone, height: knobSize + travel * 2 * Self.deadZone)

            ForEach(Self.directions, id: \.command) { direction in
                Image(systemName: direction.symbol)
                    .font(.system(size: 15, weight: .heavy))
                    .foregroundStyle(command == direction.command ? Theme.accent : Theme.secondary.opacity(0.7))
                    .scaleEffect(command == direction.command ? 1.25 : 1)
                    .offset(x: cos(direction.degrees * .pi / 180) * (size / 2 - 16),
                            y: -sin(direction.degrees * .pi / 180) * (size / 2 - 16))
                    .animation(.snappy(duration: 0.15), value: command)
            }

            knob
                .offset(knobOffset)
                .animation(touch == nil ? .spring(response: 0.28, dampingFraction: 0.62) : nil, value: knobOffset)
        }
        .frame(width: size, height: size)
        .opacity(enabled ? 1 : 0.4)
        .contentShape(Circle())
        .gesture(
            // Like the pad: if the system cancels the touch, GestureState resets and the car stops.
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .updating($touch) { value, state, _ in state = value.location }
        )
        .onChange(of: touch) { old, new in
            if old == nil, new != nil { Haptics.prepare() }
            update(new)
        }
        .onChange(of: enabled) { _, isEnabled in
            if !isEnabled { release() }
        }
        .onDisappear { release() }
        .allowsHitTesting(enabled)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Drive stick")
        .accessibilityValue(accessibilityValue)
        .accessibilityHint(enabled ? "Use the actions rotor to move briefly in a direction" : "Unavailable until the car is in Manual mode")
        .accessibilityAction(named: "Forward") { link.nudge("F") }
        .accessibilityAction(named: "Backward") { link.nudge("B") }
        .accessibilityAction(named: "Spin left") { link.nudge("L") }
        .accessibilityAction(named: "Spin right") { link.nudge("R") }
    }

    private var knob: some View {
        let active = command != nil
        return ZStack {
            Circle()
                .fill(active ? AnyShapeStyle(Theme.accentGradient) : AnyShapeStyle(Theme.background.opacity(0.85)))
                .overlay { Circle().strokeBorder(active ? .clear : Theme.hairline) }
                .shadow(color: active ? Theme.accent.opacity(0.6) : Theme.shadow, radius: active ? 16 : 8, y: active ? 0 : 4)
            VStack(spacing: 0) {
                if !link.isConnected {
                    Image(systemName: "wifi.slash").font(.title3)
                } else if !(link.mode?.canDrive ?? true) {
                    Text("Choose\nManual")
                        .multilineTextAlignment(.center)
                        .font(.system(.caption2, design: .rounded, weight: .semibold))
                } else if active, let speed {
                    Text("\(speed)")
                        .font(Theme.Typography.readout)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Text("SPD").font(Theme.Typography.micro).tracking(0.6).opacity(0.7)
                } else if let distance = link.distance, distance < 200 {
                    Text("\(distance)")
                        .font(Theme.Typography.readout)
                        .monospacedDigit()
                        .foregroundStyle(Theme.proximity(distance))
                    Text("cm").font(.system(.caption2, design: .rounded)).foregroundStyle(Theme.secondary)
                } else {
                    Image(systemName: "move.3d").font(.title3.weight(.semibold))
                }
            }
            .foregroundStyle(active ? Theme.onAccent : Theme.secondary)
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
        }
        .frame(width: knobSize, height: knobSize)
        .scaleEffect(touch == nil ? 1 : 0.95)
    }

    private var knobOffset: CGSize {
        guard let touch else { return .zero }
        let dx = touch.x - size / 2, dy = touch.y - size / 2
        let length = hypot(dx, dy)
        guard length > travel, length > 0 else { return CGSize(width: dx, height: dy) }
        return CGSize(width: dx / length * travel, height: dy / length * travel)
    }

    // MARK: Mapping

    private func update(_ location: CGPoint?) {
        guard let location, enabled else { release(); return }
        let x = (location.x - size / 2) / travel
        let y = -(location.y - size / 2) / travel
        let reach = min(1, hypot(x, y))

        guard reach >= Self.deadZone else {
            if command != nil {
                command = nil
                link.endDrive()
                Haptics.tap()
            }
            throttle = 0
            return
        }

        let degrees = atan2(y, x) * 180 / .pi
        let next = Self.command(for: degrees, keeping: command)
        let amount = (reach - Self.deadZone) / (1 - Self.deadZone)
        let top = max(link.settings.speed, Self.minimumSpeed)
        let raw = Double(Self.minimumSpeed) + Double(top - Self.minimumSpeed) * amount
        let newSpeed = min(top, Int((raw / 5).rounded()) * 5)

        throttle = amount
        speed = newSpeed
        // Speed first, so a new direction never starts at the last drive's speed.
        link.setDriveSpeed(newSpeed)
        if next != command {
            command = next
            link.drive(next)
            Haptics.detent()
        }
    }

    private func release() {
        let wasDriving = command != nil
        command = nil
        throttle = 0
        speed = nil
        if wasDriving { link.endDrive() }
        link.setDriveSpeed(nil)
    }

    private struct Direction {
        let command: String
        let degrees: Double
        let symbol: String
    }

    private static let directions = [
        Direction(command: "F", degrees: 90, symbol: "chevron.up"),
        Direction(command: "L", degrees: 180, symbol: "arrow.counterclockwise"),
        Direction(command: "B", degrees: -90, symbol: "chevron.down"),
        Direction(command: "R", degrees: 0, symbol: "arrow.clockwise"),
    ]

    private static func separation(_ a: Double, _ b: Double) -> Double {
        abs(remainder(a - b, 360))
    }

    /// The command for a stick angle, staying with the current one until the thumb is clearly past its sector.
    static func command(for degrees: Double, keeping current: String?) -> String {
        if let current, let held = directions.first(where: { $0.command == current }),
           separation(degrees, held.degrees) <= 45 + hysteresis {
            return current
        }
        let nearest = directions.min { separation(degrees, $0.degrees) < separation(degrees, $1.degrees) }
        return nearest?.command ?? "S"
    }

    private var accessibilityValue: String {
        if !link.isConnected { return "Not connected" }
        switch command {
        case "F": return "Driving forward"
        case "B": return "Driving backward"
        case "L": return "Spinning left"
        case "R": return "Spinning right"
        default: return "Centered"
        }
    }
}

// MARK: - Rest of the tab

private struct ModeGrid: View {
    @Environment(CarLink.self) private var link
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)

    var body: some View {
        Card(title: "Mode") {
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(CarMode.allCases) { mode in
                    let active = link.mode == mode
                    Button {
                        Haptics.tap()
                        link.setMode(mode)
                    } label: {
                        VStack(spacing: 5) {
                            Image(systemName: mode.symbol).font(.system(size: 18, weight: .semibold)).frame(height: 22)
                            Text(mode.title)
                                .font(Theme.Typography.caption)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        .foregroundStyle(active ? Theme.onAccent : Theme.primary)
                        .frame(maxWidth: .infinity, minHeight: 60)
                        .background(
                            active ? AnyShapeStyle(Theme.accentGradient) : AnyShapeStyle(Theme.raised),
                            in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                        )
                    }
                    .buttonStyle(PressableStyle())
                    .disabled(!link.isConnected)
                    .opacity(link.isConnected ? 1 : 0.5)
                    .accessibilityLabel("\(mode.title) mode")
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            // Confirms the car actually switched: this fires on the car's MODE: reply, not the tap.
            .sensoryFeedback(.selection, trigger: link.mode)
        }
    }
}

private struct SoundRow: View {
    var body: some View {
        Card(title: "Sound through the motors", symbol: "speaker.wave.2.fill") {
            HStack(spacing: 8) {
                SoundButton(sound: CarSound(id: 1, title: "Horn", symbol: "horn.fill"))
                SoundButton(sound: CarSound(id: 2, title: "Tune", symbol: "music.note"))
            }
        }
    }
}

private struct GuardRow: View {
    @Environment(CarLink.self) private var link

    var body: some View {
        Card {
            Toggle(isOn: Binding(get: { link.guardOn }, set: { _ in link.toggleGuard() })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Collision guard").font(Theme.Typography.body)
                    Text("Stops the car under 10 cm").font(.footnote).foregroundStyle(Theme.secondary)
                }
            }
            .tint(Theme.good)
            .disabled(!link.isConnected)
            .sensoryFeedback(.impact(weight: .medium), trigger: link.guardOn)
        }
    }
}
