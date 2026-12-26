import SwiftUI

struct DebugView: View {
    @Environment(CarLink.self) private var link

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                StatGrid()
                Card(title: "Distance · last 30 seconds", symbol: "chart.xyaxis.line") {
                    DistanceChart(points: link.history)
                        .frame(height: 130)
                }
                Card(title: "Radar", symbol: "dot.radiowaves.left.and.right") {
                    RadarScope(sweep: link.sweep, seenAt: link.sweepSeenAt, angle: link.servoAngle, live: link.isConnected)
                        .frame(height: 190)
                    ServoAimControl()
                }
                Card(title: "Motors", symbol: "engine.combustion.fill") {
                    MotorBar(label: "Left", value: link.telemetry?.motorLeft)
                    MotorBar(label: "Right", value: link.telemetry?.motorRight)
                }
                Card(title: "Line sensors", symbol: "line.3.horizontal") {
                    let threshold = link.settings.lineThreshold
                    SensorBar(label: "Left", value: link.telemetry?.lineLeft, threshold: threshold)
                    SensorBar(label: "Middle", value: link.telemetry?.lineMiddle, threshold: threshold)
                    SensorBar(label: "Right", value: link.telemetry?.lineRight, threshold: threshold)
                    Text("Green means on the line. The white mark is the threshold.")
                        .font(.footnote).foregroundStyle(Theme.secondary)
                }
                MessageConsole()
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 4)
        }
        .scrollIndicators(.hidden)
    }
}

private struct StatGrid: View {
    @Environment(CarLink.self) private var link
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)

    var body: some View {
        LazyVGrid(columns: columns, spacing: 8) {
            Stat(title: "Distance", value: distanceText, color: Theme.proximity(link.distance))
            Stat(title: "Servo", value: link.distance == nil ? "–" : "\(link.servoAngle)°")
            Stat(title: "Mode", value: link.mode?.title ?? "–")
            Stat(title: "Wi-Fi", value: signalText)
            Stat(title: "Last data", value: ageText)
            Stat(title: "Uptime", value: uptimeText)
        }
    }

    private var distanceText: String {
        guard let d = link.distance else { return "–" }
        return d >= 200 ? "Clear" : "\(d) cm"
    }

    private var signalText: String {
        guard let rssi = link.telemetry?.rssi, rssi != 0 else { return "–" }
        return "\(rssi) dBm"
    }

    private var ageText: String {
        guard let at = link.lastDataAt else { return "–" }
        let age = Date().timeIntervalSince(at)
        return age < 1 ? "\(Int(age * 1000)) ms" : "\(Int(age)) s"
    }

    private var uptimeText: String {
        guard let up = link.telemetry?.uptime else { return "–" }
        return up >= 60 ? "\(up / 60)m \(up % 60)s" : "\(up)s"
    }
}

private struct Stat: View {
    let title: String
    let value: String
    var color: Color = Theme.primary

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(.caption, design: .rounded)).foregroundStyle(Theme.secondary)
            Text(value)
                .font(.system(.headline, design: .rounded, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.hairline) }
        .accessibilityElement(children: .combine)
    }
}

/// Draws with Canvas: this redraws five times a second with hundreds of points.
private struct DistanceChart: View {
    let points: [DistancePoint]

    var body: some View {
        Canvas { context, size in
            let left: CGFloat = 26, maxValue: CGFloat = 200, span: TimeInterval = 30
            let plotHeight = size.height - 8
            func y(_ value: CGFloat) -> CGFloat { 4 + plotHeight * (1 - value / maxValue) }

            for mark in [0, 100, 200] {
                var line = Path()
                line.move(to: CGPoint(x: left, y: y(CGFloat(mark))))
                line.addLine(to: CGPoint(x: size.width, y: y(CGFloat(mark))))
                context.stroke(line, with: .color(Theme.hairline))
                context.draw(
                    Text("\(mark)").font(.system(size: 11, design: .rounded)).foregroundStyle(Theme.secondary),
                    at: CGPoint(x: 0, y: y(CGFloat(mark))), anchor: .leading
                )
            }

            let now = Date()
            var path = Path()
            var firstX: CGFloat?
            var lastX: CGFloat = left
            for point in points {
                let age = now.timeIntervalSince(point.date)
                guard age <= span else { continue }
                let x = left + CGFloat(1 - age / span) * (size.width - left)
                let position = CGPoint(x: x, y: y(CGFloat(min(point.centimeters, 200))))
                if firstX == nil { path.move(to: position); firstX = x } else { path.addLine(to: position) }
                lastX = x
            }
            guard let firstX else { return }

            var fill = path
            fill.addLine(to: CGPoint(x: lastX, y: y(0)))
            fill.addLine(to: CGPoint(x: firstX, y: y(0)))
            fill.closeSubpath()
            context.fill(fill, with: .linearGradient(
                Gradient(colors: [Theme.accent.opacity(0.35), Theme.accent.opacity(0)]),
                startPoint: CGPoint(x: 0, y: 0), endPoint: CGPoint(x: 0, y: size.height)
            ))
            context.stroke(path, with: .color(Theme.accent), style: StrokeStyle(lineWidth: 2, lineJoin: .round))
        }
        .accessibilityLabel("Distance over the last 30 seconds")
    }
}

private struct MotorBar: View {
    let label: String
    let value: Int?

    var body: some View {
        HStack(spacing: 10) {
            Text(label).font(.system(.subheadline, design: .rounded)).frame(width: 52, alignment: .leading)
            GeometryReader { geo in
                let half = geo.size.width / 2
                let width = CGFloat(abs(value ?? 0)) / 255 * half
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.raised)
                    Capsule()
                        .fill(Theme.accentGradient)
                        .frame(width: width)
                        .offset(x: (value ?? 0) >= 0 ? half : half - width)
                    Rectangle().fill(Theme.primary.opacity(0.7)).frame(width: 2).offset(x: half - 1)
                }
                .clipShape(Capsule())
            }
            .frame(height: 12)
            Text(value.map(String.init) ?? "–")
                .font(.system(.subheadline, design: .rounded, weight: .semibold))
                .monospacedDigit()
                .frame(width: 44, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct SensorBar: View {
    let label: String
    let value: Int?
    let threshold: Int

    var body: some View {
        HStack(spacing: 10) {
            Text(label).font(.system(.subheadline, design: .rounded)).frame(width: 52, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.raised)
                    Capsule()
                        .fill((value ?? threshold) < threshold ? Theme.good : Theme.accent)
                        .frame(width: CGFloat(value ?? 0) / 1023 * geo.size.width)
                    Rectangle()
                        .fill(Theme.primary)
                        .frame(width: 2)
                        .offset(x: CGFloat(threshold) / 1023 * geo.size.width - 1)
                }
                .clipShape(Capsule())
            }
            .frame(height: 12)
            Text(value.map(String.init) ?? "–")
                .font(.system(.subheadline, design: .rounded, weight: .semibold))
                .monospacedDigit()
                .frame(width: 44, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct MessageConsole: View {
    @Environment(CarLink.self) private var link

    var body: some View {
        @Bindable var link = link
        Card(title: "Messages", symbol: "text.alignleft") {
            Toggle("Show raw data", isOn: $link.showRawData)
                .font(.system(.subheadline, design: .rounded))
                .tint(Theme.accent)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if link.log.isEmpty {
                            Text("Nothing yet").foregroundStyle(Theme.secondary)
                        }
                        ForEach(link.log) { line in
                            Text(line.text)
                                .foregroundStyle(color(line.kind))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(line.id)
                        }
                    }
                    .font(Theme.Typography.mono)
                    .textSelection(.enabled)
                    .padding(10)
                }
                .frame(height: 180)
                .background(Theme.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .onChange(of: link.log.last?.id) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .bottom) }
                }
            }
        }
    }

    private func color(_ kind: LogLine.Kind) -> Color {
        switch kind {
        case .received: Theme.secondary
        case .sent: Theme.info
        case .warning: Theme.caution
        }
    }
}
