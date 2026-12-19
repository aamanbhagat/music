import SwiftUI

/// Vocal isolation controls: mute instruments and keep centred vocals
/// forward in real time. Changes are heard as they are made.
struct VocalIsolationView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private var vocalIsolation: VocalIsolation { model.player.vocalIsolation }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Toggle(isOn: Binding(
                        get: { vocalIsolation.isOn },
                        set: { on in update { $0.isOn = on } }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Vocals only")
                                .font(.headline)
                            Text(vocalIsolation.isOn ? "\(vocalIsolation.preset.name) isolation active" : "Off")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .contentTransition(.opacity)
                        }
                    }
                    .toggleStyle(.switch)
                    .tint(Theme.accent)

                    presets

                    VStack(alignment: .leading, spacing: 18) {
                        slider(
                            "Instrument mute",
                            value: vocalIsolation.strength,
                            low: "Light",
                            high: "Full"
                        ) { value in update { $0.strength = value } }

                        slider(
                            "Voice brightness",
                            value: vocalIsolation.brightness,
                            low: "Warm",
                            high: "Clear"
                        ) { value in update { $0.brightness = value } }
                    }
                    .opacity(vocalIsolation.isOn ? 1 : 0.5)

                    Text("Works live on this device without changing your songs. Best on stereo mixes where the singer sits in the centre; centred drums or instruments in the vocal range may still be heard faintly.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(20)
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Vocals Only")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 460)
        #endif
        .presentationDetents([.large])
    }

    private var presets: some View {
        HStack(spacing: 12) {
            ForEach(VocalIsolationPreset.allCases) { preset in
                let chosen = vocalIsolation.preset == preset
                Button {
                    withAnimation(.spring(duration: 0.4)) {
                        update {
                            $0.isOn = true
                            $0.preset = preset
                            $0.strength = preset.defaultStrength
                            $0.brightness = preset.defaultBrightness
                        }
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        Image(systemName: preset.symbol)
                            .font(.title2)
                        Text(preset.name)
                            .font(Theme.display(.headline))
                        Text(preset.tagline)
                            .font(.caption)
                            .opacity(0.75)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
                    .padding(14)
                    .foregroundStyle(chosen && vocalIsolation.isOn ? Theme.onAccent : Color.primary)
                    .background(
                        chosen && vocalIsolation.isOn ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.quaternary),
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                    )
                }
                .buttonStyle(PressableStyle())
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .sensoryFeedback(.selection, trigger: vocalIsolation.preset)
    }

    private func slider(
        _ title: String, value: Float, low: String, high: String, onChange: @escaping (Float) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline.weight(.semibold))
            Slider(
                value: Binding(get: { Double(value) }, set: { onChange(Float($0)) }),
                in: 0...1
            ) {
                EmptyView()
            } minimumValueLabel: {
                Text(low).font(.caption)
            } maximumValueLabel: {
                Text(high).font(.caption)
            }
            .tint(Theme.accent)
            .disabled(!vocalIsolation.isOn)
            .accessibilityLabel(title)
        }
    }

    private func update(_ change: (inout VocalIsolation) -> Void) {
        var next = vocalIsolation
        change(&next)
        model.setVocalIsolation(next)
    }
}
