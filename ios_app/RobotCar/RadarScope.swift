import SwiftUI

/// A live sonar scope for the ultrasonic sensor on the servo.
///
/// The firmware reports one `angle,distance` reading at a time, roughly every 4 degrees.
/// Readings only reach the views five times a second, so the beam is eased between
/// positions at display rate and echoes fade out as they age; a reading that stops being
/// refreshed slowly disappears rather than sitting on screen as if it were current.
struct RadarScope: View {
    let sweep: [Int?]
    let seenAt: [Date?]
    let angle: Int
    var live: Bool = true
    /// Shows the "nearest" readout. Off for very small scopes.
    var showsReadout: Bool = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var beam = BeamTracker()

    /// How long an echo stays on screen after it was last measured.
    private static let echoLifetime: TimeInterval = 6
    private static let maxRange: Double = 200

    var body: some View {
        Group {
            if reduceMotion {
                // No gliding beam, but echoes must still fade, so redraw twice a second.
                TimelineView(.periodic(from: .now, by: 0.5)) { timeline in scope(at: timeline.date) }
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !live)) { timeline in scope(at: timeline.date) }
            }
        }
        .overlay(alignment: .topLeading) {
            if showsReadout { readout.padding(Theme.Space.s) }
        }
        .onChange(of: angle, initial: true) { _, newAngle in
            beam.retarget(to: Double(newAngle), at: Date())
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Radar")
        .accessibilityValue(accessibilitySummary)
        .accessibilityAddTraits(.updatesFrequently)
    }

    private func scope(at date: Date) -> some View {
        Canvas { context, size in
            draw(in: &context, size: size, now: date)
        }
    }

    // MARK: - Readout

    private var nearest: (slot: Int, distance: Int)? {
        let now = Date()
        var best: (Int, Int)?
        for (slot, reading) in sweep.enumerated() {
            guard let reading, reading < Int(Self.maxRange) else { continue }
            if let seen = seenAt[safe: slot] ?? nil, now.timeIntervalSince(seen) > Self.echoLifetime { continue }
            if reading < (best?.1 ?? Int.max) { best = (slot, reading) }
        }
        return best.map { (slot: $0.0, distance: $0.1) }
    }

    private var readout: some View {
        let near = nearest
        return HStack(spacing: 6) {
            Circle()
                .fill(live ? Theme.proximity(near?.distance ?? 999) : Theme.secondary)
                .frame(width: 6, height: 6)
            if let near {
                Text("\(near.distance) cm")
                    .font(Theme.Typography.caption)
                    .monospacedDigit()
                    .foregroundStyle(Theme.primary)
                Text(Self.direction(forDegrees: near.slot * 4).uppercased())
                    .font(Theme.Typography.micro)
                    .tracking(0.6)
                    .foregroundStyle(Theme.secondary)
            } else {
                Text(live ? "CLEAR" : "NO SIGNAL")
                    .font(Theme.Typography.micro)
                    .tracking(0.6)
                    .foregroundStyle(Theme.secondary)
            }
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 22)
        .background(.ultraThinMaterial, in: Capsule())
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
    }

    private var accessibilitySummary: String {
        guard live else { return "No signal" }
        guard let near = nearest else { return "Nothing within 2 meters" }
        return "Nearest object \(near.distance) centimeters, \(Self.direction(forDegrees: near.slot * 4))"
    }

    /// The servo's 0 degrees points right and 180 points left.
    static func direction(forDegrees degrees: Int) -> String {
        switch degrees {
        case ..<60: "right"
        case 60..<80: "ahead right"
        case 80...100: "ahead"
        case 101...120: "ahead left"
        default: "left"
        }
    }

    // MARK: - Drawing

    private func draw(in context: inout GraphicsContext, size: CGSize, now: Date) {
        let center = CGPoint(x: size.width / 2, y: size.height - 8)
        let radius = max(10, min(size.width / 2 - 6, size.height - 16))
        func point(_ degrees: Double, _ distance: Double) -> CGPoint {
            let a = degrees * .pi / 180, r = radius * min(distance, Self.maxRange) / Self.maxRange
            return CGPoint(x: center.x + cos(a) * r, y: center.y - sin(a) * r)
        }
        let scope = Theme.scope

        // Scope face.
        var face = Path()
        face.addArc(center: center, radius: radius, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
        face.closeSubpath()
        context.fill(face, with: .radialGradient(
            Gradient(colors: [scope.opacity(0.16), scope.opacity(0.03)]),
            center: center, startRadius: 0, endRadius: radius
        ))

        // Range rings every 50 cm, spokes every 30 degrees.
        for fraction in [0.25, 0.5, 0.75, 1.0] {
            var arc = Path()
            arc.addArc(center: center, radius: radius * fraction, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
            context.stroke(arc, with: .color(scope.opacity(fraction == 1 ? 0.45 : 0.20)),
                           style: StrokeStyle(lineWidth: fraction == 1 ? 1.2 : 0.8, dash: fraction == 1 ? [] : [3, 4]))
        }
        for degrees in stride(from: 30.0, through: 150.0, by: 30.0) {
            var spoke = Path()
            spoke.move(to: center)
            spoke.addLine(to: point(degrees, Self.maxRange))
            context.stroke(spoke, with: .color(scope.opacity(0.12)), lineWidth: 0.8)
        }
        if radius > 70 {
            for (cm, label) in [(50.0, "50"), (100.0, "100"), (150.0, "150"), (200.0, "200")] {
                context.draw(
                    Text(label).font(.system(size: 9, weight: .medium, design: .rounded)).foregroundStyle(Theme.secondary),
                    // Along the baseline, right of the car, so they never sit under the beam.
                    at: CGPoint(x: center.x + radius * cm / Self.maxRange - 9, y: center.y - 6)
                )
            }
        }

        // Sweep trail behind the beam, in the direction it is travelling.
        let beamAngle = beam.angle(at: now)
        if live {
            let trail = 26.0, steps = 13
            for i in 0..<steps {
                let a0 = beamAngle - beam.direction * trail * Double(i) / Double(steps)
                let a1 = beamAngle - beam.direction * trail * Double(i + 1) / Double(steps)
                var wedge = Path()
                wedge.move(to: center)
                wedge.addLine(to: point(a0, Self.maxRange))
                wedge.addLine(to: point(a1, Self.maxRange))
                wedge.closeSubpath()
                context.fill(wedge, with: .color(scope.opacity(0.22 * (1 - Double(i) / Double(steps)))))
            }
        }

        // Echoes, faded by age, joined into a contour so walls read as walls.
        var contour = Path()
        var contourOpen = false
        for (slot, reading) in sweep.enumerated() {
            guard let reading, Double(reading) < Self.maxRange else { contourOpen = false; continue }
            let age = (seenAt[safe: slot] ?? nil).map { now.timeIntervalSince($0) } ?? Self.echoLifetime
            let alpha = live ? max(0, 1 - age / Self.echoLifetime) : 0.35
            guard alpha > 0.02 else { contourOpen = false; continue }
            let p = point(Double(slot) * 4, Double(reading))
            if contourOpen { contour.addLine(to: p) } else { contour.move(to: p); contourOpen = true }

            let color = Theme.proximity(reading)
            let fresh = live && age < 0.5
            let halo = fresh ? 7.0 : 5.0
            context.fill(Path(ellipseIn: CGRect(x: p.x - halo, y: p.y - halo, width: halo * 2, height: halo * 2)),
                         with: .color(color.opacity(0.22 * alpha)))
            context.fill(Path(ellipseIn: CGRect(x: p.x - 2.5, y: p.y - 2.5, width: 5, height: 5)),
                         with: .color(color.opacity(alpha)))
        }
        context.stroke(contour, with: .color(scope.opacity(0.35)), style: StrokeStyle(lineWidth: 1, lineJoin: .round))

        // The beam itself.
        var beamPath = Path()
        beamPath.move(to: center)
        beamPath.addLine(to: point(beamAngle, Self.maxRange))
        context.stroke(beamPath, with: .color(live ? scope : Theme.secondary),
                       style: StrokeStyle(lineWidth: 2, lineCap: .round))

        // The car, at the origin.
        let car = CGRect(x: center.x - 7, y: center.y - 9, width: 14, height: 12)
        context.fill(Path(roundedRect: car, cornerRadius: 3), with: .color(Theme.accent))
    }
}

/// Eases the drawn beam toward the latest servo angle, so it glides instead of
/// jumping five times a second. A reference type on purpose: it is updated from
/// onChange and read while drawing, and neither should cause another body update.
private final class BeamTracker {
    private var from = 90.0
    private var to = 90.0
    private var start = Date.distantPast
    /// +1 while the servo turns toward 180, -1 toward 0. Decides which side the trail is on.
    private(set) var direction = 1.0
    private let duration: TimeInterval = 0.2

    func angle(at now: Date) -> Double {
        let t = min(1, max(0, now.timeIntervalSince(start) / duration))
        let eased = 1 - pow(1 - t, 3)
        return from + (to - from) * eased
    }

    func retarget(to newAngle: Double, at now: Date) {
        let current = angle(at: now)
        if newAngle != to, abs(newAngle - current) > 0.5 { direction = newAngle > current ? 1 : -1 }
        // Big jumps (the servo re-centring) snap rather than sweep across the scope.
        from = abs(newAngle - current) > 60 ? newAngle : current
        to = newAngle
        start = now
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
