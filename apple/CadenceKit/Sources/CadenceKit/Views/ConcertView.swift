import SwiftUI

/// Concert mode: pick where to hear the music, and how much of the room
/// and the crowd to let in. Changes are heard as they are made.
struct ConcertView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private var concert: Concert { model.player.concert }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Toggle(isOn: Binding(
                        get: { concert.isOn },
                        set: { on in update { $0.isOn = on } }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Concert mode")
                                .font(.headline)
                            Text(concert.isOn ? "You are in the \(concert.venue.name.lowercased())" : "Off")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .contentTransition(.opacity)
                        }
                    }
                    .toggleStyle(.switch)
                    .tint(Theme.accent)

                    venues

                    VStack(alignment: .leading, spacing: 18) {
                        slider(
                            "Hall sound", value: concert.intensity, low: "Close", high: "Far back"
                        ) { value in update { $0.intensity = value } }
                        slider(
                            "Crowd", value: concert.crowd, low: "Quiet", high: "Roaring"
                        ) { value in update { $0.crowd = value } }
                    }
                    .opacity(concert.isOn ? 1 : 0.5)

                    Button {
                        model.player.previewCrowd()
                    } label: {
                        Label("Hear the crowd", systemImage: "hands.clap.fill")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.quaternary, in: Capsule())
                    }
                    .buttonStyle(PressableStyle())
                    .disabled(!concert.isOn || !model.player.isPlaying)

                    Text("The crowd is made up on this device, not recorded. It murmurs while a song plays and cheers when one ends. Songs and files are never changed.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(20)
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Concert")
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
        .frame(minWidth: 520, minHeight: 560)
        #endif
        .presentationDetents([.large])
    }

    private var venues: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
            ForEach(Venue.allCases) { venue in
                let chosen = concert.venue == venue
                Button {
                    withAnimation(.spring(duration: 0.4)) {
                        update {
                            $0.isOn = true
                            $0.venue = venue
                        }
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        Image(systemName: venue.symbol)
                            .font(.title2)
                        Text(venue.name)
                            .font(Theme.display(.headline))
                        Text(venue.tagline)
                            .font(.caption)
                            .opacity(0.75)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 92, alignment: .topLeading)
                    .padding(14)
                    .foregroundStyle(chosen && concert.isOn ? Theme.onAccent : Color.primary)
                    .background(
                        chosen && concert.isOn ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.quaternary),
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                    )
                }
                .buttonStyle(PressableStyle())
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .sensoryFeedback(.selection, trigger: concert.venue)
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
            .disabled(!concert.isOn)
            .accessibilityLabel(title)
        }
    }

    private func update(_ change: (inout Concert) -> Void) {
        var next = concert
        change(&next)
        model.setConcert(next)
    }
}

/// Slow beams of coloured light sweeping from above the stage, behind the
/// player while concert mode is on. Still when motion is reduced.
struct ConcertLights: View {
    var isOn: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion || !isOn)) { timeline in
            let t = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate
            Canvas { canvas, size in
                canvas.blendMode = .plusLighter
                let colors: [Color] = [Theme.accent, Color(red: 0.95, green: 0.45, blue: 0.7), Color(red: 0.4, green: 0.55, blue: 1)]
                for beam in 0..<5 {
                    let phase = t * (0.18 + 0.05 * Double(beam)) + Double(beam) * 1.7
                    let base = size.width * (0.1 + 0.2 * Double(beam))
                    let tip = CGPoint(x: base, y: -10)
                    let sway = sin(phase) * size.width * 0.28
                    let reach = size.height * 0.85
                    var path = Path()
                    path.move(to: tip)
                    path.addLine(to: CGPoint(x: base + sway - 70, y: reach))
                    path.addLine(to: CGPoint(x: base + sway + 70, y: reach))
                    path.closeSubpath()
                    canvas.fill(
                        path,
                        with: .linearGradient(
                            Gradient(colors: [colors[beam % 3].opacity(0.22), colors[beam % 3].opacity(0)]),
                            startPoint: tip, endPoint: CGPoint(x: base + sway, y: reach)
                        )
                    )
                }
            }
        }
        .opacity(isOn ? 1 : 0)
        .animation(.easeInOut(duration: 0.8), value: isOn)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
