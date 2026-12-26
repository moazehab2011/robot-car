import SwiftUI

/// Ids match playSound() in src/main.cpp.
struct CarSound: Identifiable {
    let id: Int
    let title: String
    let symbol: String
}

private let soundGroups: [(title: String, symbol: String, sounds: [CarSound])] = [
    ("Car", "car.fill", [
        CarSound(id: 1, title: "Horn", symbol: "horn.fill"),
        CarSound(id: 3, title: "Beep", symbol: "bell.fill"),
        CarSound(id: 4, title: "Double beep", symbol: "bell.and.waves.left.and.right.fill"),
        CarSound(id: 5, title: "Siren", symbol: "light.beacon.max.fill"),
        CarSound(id: 6, title: "Police", symbol: "shield.lefthalf.filled"),
        CarSound(id: 7, title: "Alarm", symbol: "alarm.fill"),
    ]),
    ("Effects", "sparkles", [
        CarSound(id: 8, title: "Robot talk", symbol: "cpu.fill"),
        CarSound(id: 9, title: "Laser", symbol: "bolt.horizontal.fill"),
        CarSound(id: 10, title: "Power up", symbol: "bolt.fill"),
        CarSound(id: 11, title: "Power down", symbol: "battery.0percent"),
        CarSound(id: 12, title: "Success", symbol: "checkmark.circle.fill"),
        CarSound(id: 13, title: "Error", symbol: "xmark.circle.fill"),
        CarSound(id: 14, title: "Whistle", symbol: "wind"),
        CarSound(id: 15, title: "Cricket", symbol: "ant.fill"),
    ]),
    ("Songs", "music.note.list", [
        CarSound(id: 2, title: "Tune", symbol: "music.note"),
        CarSound(id: 16, title: "Fanfare", symbol: "trophy.fill"),
        CarSound(id: 17, title: "Happy Birthday", symbol: "birthday.cake.fill"),
        CarSound(id: 18, title: "Twinkle", symbol: "star.fill"),
        CarSound(id: 19, title: "Jingle Bells", symbol: "snowflake"),
        CarSound(id: 20, title: "Ode to Joy", symbol: "music.quarternote.3"),
    ]),
]

struct SoundsView: View {
    private let columns = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                ForEach(soundGroups, id: \.title) { group in
                    Card(title: group.title, symbol: group.symbol) {
                        LazyVGrid(columns: columns, spacing: 8) {
                            ForEach(group.sounds) { SoundButton(sound: $0) }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 4)
        }
        .scrollIndicators(.hidden)
    }
}

struct SoundButton: View {
    @Environment(CarLink.self) private var link
    let sound: CarSound

    var body: some View {
        let playing = link.playingSound == sound.id
        Button { link.playSound(sound.id) } label: {
            Label(sound.title, systemImage: sound.symbol)
                .font(.system(.subheadline, design: .rounded, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(playing ? Theme.onAccent : Theme.primary)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(
                    playing ? AnyShapeStyle(Theme.accentGradient) : AnyShapeStyle(Theme.raised),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
        }
        .buttonStyle(PressableStyle())
        .disabled(!link.isConnected)
        .opacity(link.isConnected ? 1 : 0.5)
        .sensoryFeedback(.impact(weight: .light), trigger: playing) { _, nowPlaying in nowPlaying }
        .accessibilityValue(playing ? "Playing" : "")
    }
}
