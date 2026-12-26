import SwiftUI

struct RunsView: View {
    @Environment(RunStore.self) private var store
    @State private var openRun: Run?

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                RecordCard { finished in openRun = finished }

                Card(title: "Past runs", symbol: "clock.arrow.circlepath") {
                    if store.runs.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "flag.checkered")
                                .font(.largeTitle)
                                .foregroundStyle(Theme.secondary)
                            Text("Record a test drive and it shows up here.")
                                .font(.footnote)
                                .foregroundStyle(Theme.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 18)
                    }
                    ForEach(store.runs) { run in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(run.start.formatted(date: .abbreviated, time: .shortened))
                                    .font(.system(.body, design: .rounded, weight: .medium))
                                    .lineLimit(1).minimumScaleFactor(0.8)
                                Text("\(run.seconds)s · \(run.events.count) events")
                                    .font(.caption).monospacedDigit().foregroundStyle(Theme.secondary)
                            }
                            Spacer(minLength: 4)
                            PillButton(title: "View") { openRun = run }
                            ConfirmDeleteButton { store.delete(run) }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 4)
        }
        .scrollIndicators(.hidden)
        .sheet(item: $openRun) { run in
            RunDetail(run: run)
                .presentationDetents([.large])
        }
    }
}

private struct RecordCard: View {
    @Environment(RunStore.self) private var store
    let onFinish: (Run) -> Void
    @State private var pulse = false

    var body: some View {
        let recording = store.active != nil
        Card {
            Button {
                if recording {
                    if let run = store.stop() { onFinish(run) }
                } else {
                    store.start()
                }
            } label: {
                HStack(spacing: 10) {
                    Circle()
                        .fill(recording ? Color.white : Theme.danger)
                        .frame(width: 14, height: 14)
                        .opacity(recording && pulse ? 0.25 : 1)
                    Text(recording ? "Stop recording · \(store.elapsed)s" : "Start recording")
                        .font(.system(.headline, design: .rounded, weight: .bold))
                        .monospacedDigit()
                }
                .foregroundStyle(recording ? Color.white : Theme.primary)
                .frame(maxWidth: .infinity, minHeight: 54)
                .background(recording ? Theme.danger : Theme.raised, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .buttonStyle(PressableStyle())
            .onChange(of: recording) { _, isRecording in
                pulse = false
                if isRecording {
                    withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) { pulse = true }
                }
            }

            Text("Saves readings 5 times a second, up to 10 minutes. Your last 10 runs stay on this phone.")
                .font(.footnote)
                .foregroundStyle(Theme.secondary)
        }
    }
}

private struct RunDetail: View {
    @Environment(RunStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let run: Run
    @State private var csvURL: URL?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 10) {
                    HStack(spacing: 8) {
                        Summary(title: "Length", value: "\(run.seconds)s")
                        Summary(title: "Closest", value: run.closest.map { "\($0) cm" } ?? "–")
                        Summary(title: "Speed", value: "\(run.settings.speed)")
                    }

                    Card(title: "What happened", symbol: "chart.xyaxis.line") {
                        RunChart(run: run).frame(height: 170)
                        HStack(spacing: 14) {
                            Legend(color: Theme.accent, title: "Distance")
                            Legend(color: Theme.info, title: "Motor power")
                        }
                    }

                    Card(title: "Events", symbol: "list.bullet") {
                        if run.events.isEmpty {
                            Text("Nothing notable happened in this run.")
                                .font(.footnote).foregroundStyle(Theme.secondary)
                        }
                        ForEach(run.events) { event in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text(String(format: "%.1fs", Double(event.ms) / 1000))
                                    .foregroundStyle(Theme.secondary)
                                    .frame(width: 52, alignment: .trailing)
                                Text(event.text)
                            }
                            .font(.system(size: 12, design: .monospaced))
                        }
                    }

                    if let url = csvURL {
                        ShareLink(item: url) {
                            Label("Export CSV", systemImage: "square.and.arrow.up")
                                .font(.system(.headline, design: .rounded, weight: .bold))
                                .foregroundStyle(Theme.onAccent)
                                .frame(maxWidth: .infinity, minHeight: 52)
                                .background(Theme.accentGradient, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                        .buttonStyle(PressableStyle())
                    }
                }
                .padding(16)
            }
            .background(Backdrop())
            // Built off the main thread, rather than writing a file on every redraw.
            .task(id: run.id) { csvURL = await RunStore.csvFile(for: run) }
            .navigationTitle(run.start.formatted(date: .abbreviated, time: .shortened))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

private struct Summary: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(.caption, design: .rounded)).foregroundStyle(Theme.secondary)
            Text(value).font(.system(.title3, design: .rounded, weight: .bold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.hairline) }
        .accessibilityElement(children: .combine)
    }
}

private struct Legend: View {
    let color: Color
    let title: String

    var body: some View {
        HStack(spacing: 5) {
            Capsule().fill(color).frame(width: 14, height: 4)
            Text(title).font(.caption).foregroundStyle(Theme.secondary)
        }
    }
}

private struct RunChart: View {
    let run: Run

    var body: some View {
        Canvas { context, size in
            let left: CGFloat = 26, top: CGFloat = 4, bottom: CGFloat = 4, maxValue: CGFloat = 255
            let end = CGFloat(max(run.samples.last?.ms ?? 1, 1))
            func y(_ v: Int) -> CGFloat {
                top + (size.height - top - bottom) * (1 - CGFloat(min(v, 255)) / maxValue)
            }
            for mark in [0, 100, 200] {
                var line = Path()
                line.move(to: CGPoint(x: left, y: y(mark)))
                line.addLine(to: CGPoint(x: size.width, y: y(mark)))
                context.stroke(line, with: .color(Theme.hairline))
                context.draw(
                    Text("\(mark)").font(.system(size: 11, design: .rounded)).foregroundStyle(Theme.secondary),
                    at: CGPoint(x: 0, y: y(mark)), anchor: .leading
                )
            }
            func series(_ pick: (RunSample) -> Int?) -> Path {
                var path = Path()
                var drawing = false
                for sample in run.samples {
                    guard let value = pick(sample) else { drawing = false; continue }
                    let p = CGPoint(x: left + CGFloat(sample.ms) / end * (size.width - left), y: y(value))
                    if drawing { path.addLine(to: p) } else { path.move(to: p); drawing = true }
                }
                return path
            }
            context.stroke(series(\.motorPower), with: .color(Theme.info), style: StrokeStyle(lineWidth: 2, lineJoin: .round))
            context.stroke(series(\.distance), with: .color(Theme.accent), style: StrokeStyle(lineWidth: 2, lineJoin: .round))
        }
        .accessibilityLabel("Distance and motor power during this run")
    }
}
