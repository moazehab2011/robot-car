import SwiftUI

/// Aims the sonar servo by hand with W<nnn>.
///
/// The slider runs left to right the way the RadarScope draws the beam: the scope puts
/// 180 degrees on the left and 0 on the right, so the slider position is `180 - angle` and
/// dragging left swings the beam left on screen. While idle it follows the live servo angle
/// from the car's `angle,distance` lines.
struct ServoAimControl: View {
    @Environment(CarLink.self) private var link
    /// Compact is one row for the Drive tab; full adds a title and notes for Debug.
    var compact = false

    /// Slider position (0 = far left = 180 degrees) while the finger is down, or shortly after.
    @State private var dragPosition: Double?
    @State private var lastDetent: Int?
    @State private var releaseToken = 0

    private static let step = 5.0

    private var enabled: Bool { link.canAimServo }

    /// The angle to show: the one being aimed while dragging, otherwise what the car reports.
    private var shownAngle: Int {
        if let dragPosition { return Int(180 - dragPosition) }
        return link.servoAngle
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 4 : Theme.Space.s) {
            if !compact {
                HStack(alignment: .firstTextBaseline) {
                    Text("Aim sonar").font(Theme.Typography.body)
                    Spacer()
                    angleReadout
                }
            }
            HStack(spacing: Theme.Space.s) {
                if compact { angleReadout.frame(minWidth: 64, alignment: .leading) }
                if enabled {
                    slider
                } else {
                    Text(disabledReason)
                        .font(.footnote)
                        .foregroundStyle(Theme.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                centerButton
            }
            if !compact {
                Text(link.mode == .radar
                     ? "In Radar mode the car holds your angle briefly, then goes back to sweeping."
                     : "The sonar stays where you aim it.")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondary)
            }
        }
        .animation(.snappy(duration: 0.2), value: enabled)
    }

    private var angleReadout: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("\(shownAngle)°")
                .font(compact ? Theme.Typography.readout : Theme.Typography.value)
                .monospacedDigit()
                .contentTransition(.numericText())
                .foregroundStyle(enabled ? Theme.primary : Theme.secondary)
            Text(RadarScope.direction(forDegrees: shownAngle))
                .font(Theme.Typography.caption)
                .foregroundStyle(Theme.secondary)
                .lineLimit(1)
        }
        .accessibilityHidden(true)
    }

    private var slider: some View {
        HStack(spacing: 6) {
            Text("L").font(Theme.Typography.micro).foregroundStyle(Theme.secondary)
            Slider(
                value: Binding(
                    get: { dragPosition ?? Double(180 - link.servoAngle) },
                    set: { moved(to: $0) }
                ),
                in: 0...180,
                onEditingChanged: { editing in
                    if editing { began() } else { ended() }
                }
            )
            .tint(Theme.scope)
            Text("R").font(Theme.Typography.micro).foregroundStyle(Theme.secondary)
        }
        // One VoiceOver element: "increment" turns right, matching the slider's direction.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sonar aim")
        .accessibilityValue("\(shownAngle) degrees, \(RadarScope.direction(forDegrees: shownAngle))")
        .accessibilityHint("Swipe up to turn right, down to turn left")
        .accessibilityAdjustableAction { direction in
            let current = Double(shownAngle)
            let next: Double
            switch direction {
            case .increment: next = current - Self.step
            case .decrement: next = current + Self.step
            @unknown default: return
            }
            link.beginServoAim()
            moved(to: 180 - min(max(next, 0), 180))
            ended()
        }
    }

    private var centerButton: some View {
        Button {
            Haptics.detent()
            releaseToken += 1
            dragPosition = 90
            link.aimServo(90, force: true)
            settleAfterRelease()
        } label: {
            Image(systemName: "scope")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(enabled ? Theme.primary : Theme.secondary)
                .frame(width: 44, height: 44)
                .background(Theme.raised, in: Circle())
        }
        .buttonStyle(PressableStyle())
        .disabled(!enabled)
        .accessibilityLabel("Center sonar")
        .accessibilityHint("Points the sonar straight ahead")
    }

    private var disabledReason: String {
        if !link.isConnected { return "Connect to aim the sonar." }
        let name = link.mode?.title ?? "This mode"
        return "\(name) keeps the sonar facing forward."
    }

    // MARK: Interaction

    private func began() {
        releaseToken += 1
        link.beginServoAim()
        Haptics.prepare()
    }

    private func moved(to position: Double) {
        let stepped = (position / Self.step).rounded() * Self.step
        let clamped = min(max(stepped, 0), 180)
        if dragPosition != clamped {
            dragPosition = clamped
            let detent = Int(clamped) / 15
            if let lastDetent, lastDetent != detent { Haptics.tap() }
            lastDetent = detent
        }
        link.aimServo(Int(180 - clamped))
    }

    private func ended() {
        // CarLink's rate limit always delivers the last queued value, so the release angle reaches the car.
        if let dragPosition { link.aimServo(Int(180 - dragPosition)) }
        lastDetent = nil
        settleAfterRelease()
    }

    /// Keeps showing the aimed angle for a moment, so the thumb doesn't jump back
    /// before the car's next reading arrives.
    private func settleAfterRelease() {
        let token = releaseToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            if releaseToken == token { dragPosition = nil }
        }
    }
}
