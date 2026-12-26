import SwiftUI

enum AppTab: String, CaseIterable, Identifiable {
    case drive = "Drive", debug = "Debug", sounds = "Sounds", tune = "Tune", runs = "Runs"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .drive: "steeringwheel"
        case .debug: "waveform.path.ecg"
        case .sounds: "speaker.wave.2.fill"
        case .tune: "slider.horizontal.3"
        case .runs: "record.circle"
        }
    }
}

struct ContentView: View {
    @Environment(CarLink.self) private var link
    @State private var tab = AppTab.drive
    @State private var showConnection = false

    var body: some View {
        VStack(spacing: 0) {
            Header(showConnection: $showConnection)
            if let notice = link.notice {
                NoticeBanner(text: notice) { link.notice = nil }
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            Group {
                switch tab {
                case .drive: DriveView()
                case .debug: DebugView()
                case .sounds: SoundsView()
                case .tune: TuneView()
                case .runs: RunsView()
                }
            }
            .frame(maxHeight: .infinity)
            StopButton()
            TabBar(selection: $tab)
        }
        .background(Backdrop())
        .animation(.easeInOut(duration: 0.2), value: link.notice)
        // A control removed mid-press never sees its own release, so stop here too.
        .onChange(of: tab) { _, _ in link.releaseDrive() }
        .sensoryFeedback(trigger: link.isConnected) { _, connected in
            connected ? .success : .warning
        }
        .sheet(isPresented: $showConnection) {
            ConnectionSheet()
                .presentationDetents([.medium, .large])
        }
    }
}

/// Always-visible status: what the car is doing, how good the link is, and whether we're connected.
private struct Header: View {
    @Environment(CarLink.self) private var link
    @Binding var showConnection: Bool

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            ModeChip(mode: link.isConnected ? link.mode : nil, guardOn: link.isConnected && link.guardOn)
            Spacer(minLength: Theme.Space.s)
            Button { showConnection = true } label: {
                HStack(spacing: 7) {
                    StatusDot(color: dotColor, pulsing: !link.isConnected)
                    Text(statusText)
                        .lineLimit(1)
                    if link.isConnected {
                        SignalBars(level: signalLevel)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Theme.secondary)
                }
                .font(.system(.footnote, design: .rounded, weight: .medium))
                .foregroundStyle(Theme.primary)
                .padding(.horizontal, Theme.Space.m)
                .frame(minHeight: 36)
                .background(Theme.card, in: Capsule())
                .overlay { Capsule().strokeBorder(Theme.hairline) }
            }
            .buttonStyle(PressableStyle())
            .accessibilityLabel("Connection")
            .accessibilityValue(accessibilityStatus)
            .accessibilityHint("Opens connection settings")
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, Theme.Space.s)
        .animation(.snappy(duration: 0.25), value: link.status)
        .animation(.snappy(duration: 0.25), value: link.mode)
    }

    private var statusText: String {
        switch link.status {
        case .offline: "Offline"
        case .searching: link.isReconnecting ? "Reconnecting…" : "Searching…"
        case .connected(let host): host
        }
    }

    private var accessibilityStatus: String {
        switch link.status {
        case .offline: "Offline"
        case .searching: link.isReconnecting ? "Connection lost, reconnecting" : "Looking for the car"
        case .connected(let host): "Connected to \(host), signal \(signalLevel) of 3"
        }
    }

    private var dotColor: Color {
        switch link.status {
        case .offline: Theme.danger
        case .searching: link.isReconnecting ? Theme.danger : Theme.caution
        case .connected: signalLevel <= 1 ? Theme.caution : Theme.good
        }
    }

    /// 0 to 3 bars, from the car's Wi-Fi RSSI, or from how fresh its data is on older firmware.
    private var signalLevel: Int {
        if let rssi = link.telemetry?.rssi, rssi != 0 {
            switch rssi {
            case (-60)...: return 3
            case (-70)...: return 2
            case (-80)...: return 1
            default: return 0
            }
        }
        guard let at = link.lastDataAt else { return 0 }
        let age = Date().timeIntervalSince(at)
        return age < 0.5 ? 3 : age < 1.5 ? 2 : age < 3 ? 1 : 0
    }
}

private struct ModeChip: View {
    let mode: CarMode?
    let guardOn: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: mode?.symbol ?? "car.side")
                .font(.system(size: 13, weight: .bold))
                .symbolEffect(.pulse, options: .repeating, isActive: mode?.isAutonomous ?? false)
            Text(mode?.title.uppercased() ?? "ROBOT CAR")
                .font(Theme.Typography.micro)
                .tracking(1)
                .lineLimit(1)
            if guardOn {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Theme.good)
                    .accessibilityLabel("Collision guard on")
            }
        }
        .foregroundStyle(mode?.isAutonomous == true ? Theme.onAccent : Theme.primary)
        .padding(.horizontal, Theme.Space.m)
        .frame(minHeight: 36)
        .background {
            if mode?.isAutonomous == true {
                Capsule().fill(Theme.accentGradient)
            } else {
                Capsule().fill(Theme.card).overlay { Capsule().strokeBorder(Theme.hairline) }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(mode.map { "Mode: \($0.title)" + ($0.isAutonomous ? ", driving itself" : "") } ?? "No mode, not connected")
    }
}

private struct StatusDot: View {
    let color: Color
    let pulsing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var glow = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .shadow(color: color, radius: 4)
            .overlay {
                Circle()
                    .stroke(color, lineWidth: 1.5)
                    .scaleEffect(glow ? 2.4 : 1)
                    .opacity(glow ? 0 : 0.8)
                    .opacity(pulsing && !reduceMotion ? 1 : 0)
            }
            .onAppear { glow = false; withAnimation(.easeOut(duration: 1.2).repeatForever(autoreverses: false)) { glow = true } }
            .accessibilityHidden(true)
    }
}

private struct SignalBars: View {
    let level: Int

    var body: some View {
        HStack(alignment: .bottom, spacing: 1.5) {
            ForEach(0..<3) { bar in
                RoundedRectangle(cornerRadius: 1)
                    .fill(bar < level ? Theme.primary : Theme.secondary.opacity(0.35))
                    .frame(width: 3, height: CGFloat(5 + bar * 3))
            }
        }
        .accessibilityHidden(true)
    }
}

private struct NoticeBanner: View {
    let text: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.caution)
            Text(text).font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.footnote.weight(.bold)).frame(width: 28, height: 28)
            }
            .foregroundStyle(Theme.secondary)
            .accessibilityLabel("Dismiss")
        }
        .padding(12)
        .background(Theme.caution.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }
}

struct StopButton: View {
    @Environment(CarLink.self) private var link
    @State private var presses = 0

    var body: some View {
        Button {
            presses += 1
            link.emergencyStop()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "stop.fill")
                Text("STOP").tracking(1.5)
            }
            .font(.system(.headline, design: .rounded, weight: .heavy))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(Theme.dangerGradient, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .shadow(color: Theme.danger.opacity(0.35), radius: 10, y: 3)
        }
        .buttonStyle(PressableStyle())
        .sensoryFeedback(.impact(weight: .heavy), trigger: presses)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .accessibilityLabel("Emergency stop")
        .accessibilityHint("Stops the motors and puts the car in Standby")
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }
}

private struct TabBar: View {
    @Binding var selection: AppTab

    var body: some View {
        HStack(spacing: 0) {
            ForEach(AppTab.allCases) { tab in
                Button { selection = tab } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.symbol).font(.system(size: 19, weight: .semibold))
                        Text(tab.rawValue).font(.system(.caption2, design: .rounded, weight: .semibold))
                    }
                    .foregroundStyle(selection == tab ? Theme.accent : Theme.secondary)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == tab ? .isSelected : [])
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 6)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .sensoryFeedback(.selection, trigger: selection)
    }
}

private struct ConnectionSheet: View {
    @Environment(CarLink.self) private var link
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @AppStorage(AppearancePreference.storageKey) private var appearance = AppearancePreference.dark

    var body: some View {
        NavigationStack {
            Form {
                Section("Status") {
                    switch link.status {
                    case .connected(let host):
                        LabeledContent("Connected to", value: host)
                    case .searching:
                        Label(link.isReconnecting ? "Lost the car. Reconnecting…" : "Looking for the car on this network…",
                              systemImage: "antenna.radiowaves.left.and.right")
                    case .offline:
                        Label("Offline", systemImage: "wifi.slash")
                    }
                    Button("Find the car again") { link.searchAgain(); dismiss() }
                }
                if !link.isConnected {
                    Section("If the car doesn’t show up") {
                        Label("Join the same Wi-Fi as the car, or turn on your Personal Hotspot with Maximize Compatibility on.", systemImage: "wifi")
                        Label("Turn on Local Network for Robot Car in Settings → Privacy & Security.", systemImage: "lock.shield")
                        Label("Quit server.py on your Mac. The car talks to one app at a time.", systemImage: "laptopcomputer")
                    }
                    .font(.footnote)
                }
                Section {
                    TextField("Like 192.168.8.52", text: $address)
                        .keyboardType(.numbersAndPunctuation)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button("Connect") { link.connect(to: address); dismiss() }
                        .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
                } header: {
                    Text("Car address")
                } footer: {
                    Text("Usually you can leave this empty, because the app finds the car by itself. The car prints its address to the Serial Monitor when it starts.")
                }
                Section("Appearance") {
                    Picker("Appearance", selection: $appearance) {
                        ForEach(AppearancePreference.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
            }
            .navigationTitle("Connection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .onAppear { address = link.savedHost ?? "" }
    }
}

#Preview {
    ContentView()
        .environment(CarLink())
        .environment(RunStore())
        .environment(CameraLink())
        .tint(Theme.accent)
}
