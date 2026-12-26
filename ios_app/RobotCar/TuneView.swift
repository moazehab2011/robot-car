import SwiftUI

struct TuneView: View {
    @Environment(CarLink.self) private var link
    @State private var presetName = ""
    @FocusState private var nameFocused: Bool

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Card(title: "Changes apply right away", symbol: "bolt.fill") {
                    VStack(spacing: 16) {
                        SettingSlider(
                            title: "Speed", unit: "", range: 80...255, step: 5,
                            value: link.settings.speed
                        ) { link.setSpeed($0) }

                        SettingSlider(
                            title: "Obstacle distance",
                            hint: "Obstacle mode starts turning when something is this close.",
                            unit: "cm", range: 10...100, step: 1,
                            value: link.settings.obstacleDistance
                        ) { link.setObstacleDistance($0) }

                        SettingSlider(
                            title: "Line threshold",
                            hint: "Readings below this count as on the line. Check the Debug tab to find a good value.",
                            unit: "", range: 0...999, step: 5,
                            value: link.settings.lineThreshold
                        ) { link.setLineThreshold($0) }

                        Button { link.apply(CarSettings()) } label: {
                            Label("Back to defaults", systemImage: "arrow.uturn.backward")
                                .font(.system(.subheadline, design: .rounded, weight: .semibold))
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(Theme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(PressableStyle())
                        .foregroundStyle(Theme.primary)
                    }
                }

                Card(title: "Saved setups", symbol: "bookmark.fill") {
                    HStack(spacing: 8) {
                        TextField("Name, like Kitchen floor", text: $presetName)
                            .focused($nameFocused)
                            .submitLabel(.done)
                            .onSubmit(savePreset)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            .background(Theme.raised, in: Capsule())
                        PillButton(title: "Save", tint: Theme.accent, foreground: Theme.onAccent, action: savePreset)
                            .disabled(trimmedName.isEmpty)
                            .opacity(trimmedName.isEmpty ? 0.5 : 1)
                    }

                    if link.presets.isEmpty {
                        Text("Save your settings here when you find ones that work.")
                            .font(.footnote).foregroundStyle(Theme.secondary)
                    }
                    ForEach(link.presets) { preset in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(preset.name)
                                    .font(.system(.body, design: .rounded, weight: .medium))
                                    .lineLimit(1)
                                Text("Speed \(preset.settings.speed) · \(preset.settings.obstacleDistance) cm · Line \(preset.settings.lineThreshold)")
                                    .font(.caption).monospacedDigit().foregroundStyle(Theme.secondary)
                                    .lineLimit(1).minimumScaleFactor(0.8)
                            }
                            Spacer(minLength: 4)
                            PillButton(title: "Use") { link.apply(preset.settings) }
                            ConfirmDeleteButton { link.deletePreset(preset) }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 4)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
    }

    private var trimmedName: String { presetName.trimmingCharacters(in: .whitespaces) }

    private func savePreset() {
        guard !trimmedName.isEmpty else { return }
        link.savePreset(named: String(trimmedName.prefix(30)))
        presetName = ""
        nameFocused = false
    }
}
