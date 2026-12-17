import SwiftUI

/// The song's own outline as the position control: the part already heard
/// is solid, the rest is faint, and dragging anywhere on it moves through
/// the song.
struct WaveformScrubber: View {
    /// Heights from 0 to 1; nil until the song has been read once.
    let bars: [Float]?
    let duration: TimeInterval
    let isPlaying: Bool
    /// The position right now, asked for on every frame while playing.
    let position: () -> TimeInterval
    let onSeek: (TimeInterval) -> Void
    var tint: Color = .white
    var height: CGFloat = 56
    /// Called with the time under the finger while dragging, nil when let go.
    var onScrub: (TimeInterval?) -> Void = { _ in }

    @State private var dragFraction: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var liveFraction: Double {
        duration > 0 ? min(max(position() / duration, 0), 1) : 0
    }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !isPlaying || dragFraction != nil)) { _ in
                let fraction = dragFraction ?? liveFraction
                Canvas { canvas, size in
                    draw(in: &canvas, size: size, fraction: fraction)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let fraction = min(max(value.location.x / max(width, 1), 0), 1)
                        dragFraction = fraction
                        onScrub(fraction * duration)
                    }
                    .onEnded { _ in
                        if let fraction = dragFraction { onSeek(fraction * duration) }
                        dragFraction = nil
                        onScrub(nil)
                    }
            )
        }
        .frame(height: height)
        .sensoryFeedback(.selection, trigger: dragFraction.map { Int($0 * 48) })
        .accessibilityElement()
        .accessibilityLabel("Position")
        .accessibilityValue("\(Format.duration(seconds: liveFraction * duration)) of \(Format.duration(seconds: duration))")
        .accessibilityAdjustableAction { direction in
            let step: TimeInterval = direction == .increment ? 10 : -10
            onSeek(min(max(position() + step, 0), duration))
        }
    }

    private func draw(in canvas: inout GraphicsContext, size: CGSize, fraction: Double) {
        let barWidth: CGFloat = 3
        let gap: CGFloat = 2
        let count = max(1, Int((size.width + gap) / (barWidth + gap)))
        let step = (size.width + gap) / CGFloat(count)
        let playedUpTo = fraction * Double(count)
        let dragging = dragFraction != nil

        for i in 0..<count {
            var level = CGFloat(Self.level(at: i, of: count, in: bars))
            // Under the finger the bars stand up, so it is clear where it will land.
            if dragging, !reduceMotion {
                let distance = abs(Double(i) + 0.5 - playedUpTo)
                level = min(1, level * (1 + 0.45 * CGFloat(max(0, 1 - distance / 7))))
            }
            let barHeight = max(barWidth, size.height * level)
            let rect = CGRect(
                x: CGFloat(i) * step, y: (size.height - barHeight) / 2,
                width: barWidth, height: barHeight
            )
            let path = Path(roundedRect: rect, cornerRadius: barWidth / 2)
            // The bar the playhead is in fills gradually.
            let played = min(max(playedUpTo - Double(i), 0), 1)
            canvas.fill(path, with: .color(tint.opacity(0.3 + 0.7 * played)))
        }
    }

    /// The height of display bar `index` out of `count`, averaged from the
    /// stored outline. A flat row when the outline is not known yet.
    static func level(at index: Int, of count: Int, in bars: [Float]?) -> Float {
        guard let bars, !bars.isEmpty, count > 0 else { return 0.12 }
        let start = index * bars.count / count
        let end = max(start + 1, (index + 1) * bars.count / count)
        let slice = bars[min(start, bars.count - 1)..<min(end, bars.count)]
        let mean = slice.reduce(0, +) / Float(slice.count)
        return max(0.06, min(mean, 1))
    }
}
