import SwiftUI

/// The equaliser: drag across the graph to shape the sound, or pick a
/// preset. Changes are heard as they are made.
struct EqualiserView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private var equaliser: Equaliser { model.player.equaliser }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    Toggle(isOn: Binding(
                        get: { equaliser.isOn },
                        set: { on in update { $0.isOn = on } }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Equaliser")
                                .font(.headline)
                            Text(equaliser.isOn ? (equaliser.preset?.name ?? "Your own curve") : "Off")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .contentTransition(.opacity)
                        }
                    }
                    .tint(Theme.accent)

                    EqualiserGraph(
                        gains: equaliser.gains,
                        isOn: equaliser.isOn,
                        onChange: { band, gain in
                            update {
                                $0.isOn = true
                                $0.set(band: band, to: gain)
                            }
                        }
                    )
                    .frame(height: 250)

                    presets

                    Text("Raising a band lowers the overall level by the same amount, so loud passages stay clean.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(20)
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Equaliser")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Reset") {
                        withAnimation(.spring(duration: 0.4)) { update { $0.gains = Equaliser.flat } }
                    }
                    .disabled(equaliser.isFlat)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 520)
        #endif
        .presentationDetents([.large])
    }

    private var presets: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Equaliser.Preset.all) { preset in
                    let chosen = equaliser.isOn && equaliser.preset == preset
                    Button {
                        withAnimation(.spring(duration: 0.4)) {
                            update {
                                $0.isOn = true
                                $0.gains = preset.gains
                            }
                        }
                    } label: {
                        Text(preset.name)
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .foregroundStyle(chosen ? Color.white : Color.primary)
                            .background(
                                chosen ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.quaternary),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(PressableStyle())
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
            .padding(.horizontal, 20)
        }
        .padding(.horizontal, -20)
        .sensoryFeedback(.selection, trigger: equaliser.preset?.name)
    }

    private func update(_ change: (inout Equaliser) -> Void) {
        var next = equaliser
        change(&next)
        model.setEqualiser(next)
    }
}

/// The curve itself. Touch anywhere: the nearest band follows the finger,
/// and sweeping sideways draws across several.
struct EqualiserGraph: View {
    let gains: [Float]
    let isOn: Bool
    let onChange: (Int, Float) -> Void

    @State private var activeBand: Int?
    private let labelHeight: CGFloat = 22
    private let inset: CGFloat = 16

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let plot = CGRect(
                x: inset, y: 8, width: max(1, size.width - inset * 2), height: max(1, size.height - labelHeight - 16)
            )
            ZStack(alignment: .topLeading) {
                Canvas { canvas, _ in
                    drawGrid(&canvas, plot: plot)
                    drawCurve(&canvas, plot: plot)
                }
                ForEach(0..<Equaliser.bandCount, id: \.self) { band in
                    Text(Equaliser.label(forBand: band))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(band == activeBand ? Color.primary : Color.secondary)
                        .position(x: x(of: band, in: plot), y: size.height - labelHeight / 2)
                }
                if let band = activeBand, gains.indices.contains(band) {
                    Text(Self.decibels(gains[band]))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Theme.accent, in: Capsule())
                        .foregroundStyle(.white)
                        .position(
                            x: min(max(x(of: band, in: plot), 30), size.width - 30),
                            y: max(14, y(of: gains[band], in: plot) - 26)
                        )
                        .transition(.opacity)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let band = nearestBand(to: value.location.x, in: plot)
                        activeBand = band
                        onChange(band, gain(at: value.location.y, in: plot))
                    }
                    .onEnded { _ in
                        withAnimation(.easeOut(duration: 0.3)) { activeBand = nil }
                    }
            )
        }
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .sensoryFeedback(.selection, trigger: activeBand.map { Int((gains[safe: $0] ?? 0).rounded()) + $0 * 100 })
        .accessibilityRepresentation {
            ForEach(0..<Equaliser.bandCount, id: \.self) { band in
                Slider(
                    value: Binding(
                        get: { Double(gains[safe: band] ?? 0) },
                        set: { onChange(band, Float($0)) }
                    ),
                    in: Double(-Equaliser.range)...Double(Equaliser.range),
                    step: 1
                ) {
                    Text("\(Equaliser.label(forBand: band)) hertz")
                }
            }
        }
    }

    // MARK: Geometry

    private func x(of band: Int, in plot: CGRect) -> CGFloat {
        plot.minX + plot.width * (CGFloat(band) + 0.5) / CGFloat(Equaliser.bandCount)
    }

    private func y(of gain: Float, in plot: CGRect) -> CGFloat {
        plot.midY - CGFloat(gain / Equaliser.range) * plot.height / 2
    }

    private func nearestBand(to x: CGFloat, in plot: CGRect) -> Int {
        let slot = (x - plot.minX) / plot.width * CGFloat(Equaliser.bandCount)
        return min(max(Int(slot.rounded(.down)), 0), Equaliser.bandCount - 1)
    }

    private func gain(at y: CGFloat, in plot: CGRect) -> Float {
        let raw = Float((plot.midY - y) / (plot.height / 2)) * Equaliser.range
        let clamped = min(max(raw, -Equaliser.range), Equaliser.range)
        // Half-decibel steps, and a little pull towards flat.
        let stepped = (clamped * 2).rounded() / 2
        return abs(stepped) < 0.75 ? 0 : stepped
    }

    static func decibels(_ gain: Float) -> String {
        if abs(gain) < 0.05 { return "0 dB" }
        let text = gain.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(gain)) : String(format: "%.1f", gain)
        return (gain > 0 ? "+" : "") + text + " dB"
    }

    // MARK: Drawing

    private func drawGrid(_ canvas: inout GraphicsContext, plot: CGRect) {
        for (line, strength) in [(Float(12), 0.10), (6, 0.10), (0, 0.32), (-6, 0.10), (-12, 0.10)] {
            var path = Path()
            let lineY = y(of: line, in: plot)
            path.move(to: CGPoint(x: plot.minX, y: lineY))
            path.addLine(to: CGPoint(x: plot.maxX, y: lineY))
            canvas.stroke(path, with: .color(.primary.opacity(strength)), lineWidth: 1)
        }
    }

    private func drawCurve(_ canvas: inout GraphicsContext, plot: CGRect) {
        let shown = Equaliser.fitted(gains)
        let points = shown.enumerated().map { CGPoint(x: x(of: $0.offset, in: plot), y: y(of: $0.element, in: plot)) }
        guard let first = points.first, let last = points.last else { return }
        let color = isOn ? Theme.accent : Color.secondary

        // A smooth line through the bands, held level out to both edges.
        var line = Path()
        line.move(to: CGPoint(x: plot.minX, y: first.y))
        line.addLine(to: first)
        for i in 1..<points.count {
            let a = points[i - 1], b = points[i]
            let midX = (a.x + b.x) / 2
            line.addCurve(to: b, control1: CGPoint(x: midX, y: a.y), control2: CGPoint(x: midX, y: b.y))
        }
        line.addLine(to: CGPoint(x: plot.maxX, y: last.y))

        // The area between the line and flat shows what is added and taken away.
        var area = line
        area.addLine(to: CGPoint(x: plot.maxX, y: plot.midY))
        area.addLine(to: CGPoint(x: plot.minX, y: plot.midY))
        area.closeSubpath()
        canvas.fill(area, with: .color(color.opacity(isOn ? 0.22 : 0.1)))
        canvas.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))

        for (band, point) in points.enumerated() {
            let radius: CGFloat = band == activeBand ? 9 : 5.5
            let dot = Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
            canvas.fill(dot, with: .color(color))
            canvas.stroke(dot, with: .color(.white.opacity(0.9)), lineWidth: 2)
        }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
