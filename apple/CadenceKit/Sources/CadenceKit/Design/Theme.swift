import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Cadence's own visual identity.
///
/// - Colour: one interactive colour (Lagoon teal), the brand pair for the
///   mark, and Pulse for favourites only. Now Playing takes its colour from
///   the song's own artwork.
/// - Type: titles in the expanded width of the system face, like the
///   lettering on a hi-fi faceplate; everything else in the standard width.
/// - Structure and materials come from the system.
public enum Theme {
    /// Lagoon: the one colour for things you can act on.
    public static let accent = Color.adaptive(
        light: Color(red: 0.04, green: 0.49, blue: 0.58),
        dark: Color(red: 0.25, green: 0.83, blue: 0.78)
    )
    /// Text and symbols on top of the accent.
    public static let onAccent = Color.adaptive(light: .white, dark: Color(red: 0.02, green: 0.13, blue: 0.14))
    public static let teal = Color(red: 0.07, green: 0.72, blue: 0.69)
    /// Dusk: only ever next to teal, in the mark.
    public static let indigo = Color(red: 0.29, green: 0.27, blue: 0.78)
    /// Pulse: favourites, and nothing else.
    public static let pulse = Color(red: 1.0, green: 0.31, blue: 0.43)

    public static let brandGradient = LinearGradient(
        colors: [teal, indigo], startPoint: .topLeading, endPoint: .bottomTrailing
    )

    public static let cornerRadius: CGFloat = 10
    public static let rowArtSize: CGFloat = 46
    public static let tileSize: CGFloat = 156

    /// Title lettering: the system face at its expanded width.
    public static func display(_ style: Font.TextStyle, weight: Font.Weight = .bold) -> Font {
        Font.system(style, weight: weight).width(.expanded)
    }

    /// A stable pair of colours for any piece of text, so every album gets
    /// its own tile that looks the same each launch.
    public static func colors(for seed: String) -> (Color, Color) {
        // FNV-1a: small, fast and stable across launches (unlike `hashValue`).
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        let hue = Double(hash % 360) / 360
        let shift = 0.08 + Double((hash >> 12) % 100) / 100 * 0.14
        let first = Color(hue: hue, saturation: 0.62, brightness: 0.78)
        let second = Color(hue: (hue + shift).truncatingRemainder(dividingBy: 1), saturation: 0.74, brightness: 0.48)
        return (first, second)
    }
}

extension Color {
    /// A colour with separate light and dark versions.
    static func adaptive(light: Color, dark: Color) -> Color {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(dark) : NSColor(light)
        })
        #else
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark ? UIColor(dark) : UIColor(light)
        })
        #endif
    }
}

/// The Cadence mark: a rising arc of rounded bars. Used for the in-app
/// logo and as the motif on generated artwork.
public struct CadenceMark: Shape {
    public var bars: Int = 5

    public init(bars: Int = 5) {
        self.bars = bars
    }

    public func path(in rect: CGRect) -> Path {
        var path = Path()
        let count = max(bars, 1)
        let slot = rect.width / CGFloat(count)
        let width = slot * 0.52
        for i in 0..<count {
            // Heights follow half a sine wave: low, high, low.
            let t = (CGFloat(i) + 0.5) / CGFloat(count)
            let height = rect.height * (0.32 + 0.68 * sin(t * .pi))
            let x = rect.minX + slot * CGFloat(i) + (slot - width) / 2
            let y = rect.midY - height / 2
            path.addRoundedRect(
                in: CGRect(x: x, y: y, width: width, height: height),
                cornerSize: CGSize(width: width / 2, height: width / 2)
            )
        }
        return path
    }
}

/// A button that gives a little under the finger.
struct PressableStyle: ButtonStyle {
    var scale: CGFloat = 0.96

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.spring(duration: 0.22), value: configuration.isPressed)
    }
}

/// A control that sits on a song's own colours (the player, the card on
/// the home page): white on a soft white wash, or solid white when it is
/// the main thing to press.
struct OnArtButtonStyle: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .foregroundStyle(prominent ? Color.black.opacity(0.82) : Color.white)
            .padding(.horizontal, 14)
            .frame(minWidth: 38, minHeight: 34)
            .background(
                prominent ? Color.white : Color.white.opacity(configuration.isPressed ? 0.3 : 0.18),
                in: Capsule()
            )
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.spring(duration: 0.22), value: configuration.isPressed)
    }
}

extension View {
    /// Buttons on artwork colours: Liquid Glass on iPhone, a white wash on
    /// the Mac, where glass over a dark picture turns almost black.
    @ViewBuilder
    func onArtButtonStyle(prominent: Bool = false) -> some View {
        #if os(macOS)
        buttonStyle(OnArtButtonStyle(prominent: prominent))
        #else
        if prominent {
            buttonStyle(.glassProminent)
        } else {
            buttonStyle(.glass)
        }
        #endif
    }

    /// The round backing of a single-symbol control on artwork colours.
    @ViewBuilder
    func onArtDisc() -> some View {
        #if os(macOS)
        background(Color.white.opacity(0.18), in: Circle())
        #else
        glassEffect(.regular.interactive(), in: .circle)
        #endif
    }
}

/// Lays chips out in rows, starting a new row when one is full.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let offered = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let rows = arrange(subviews, width: offered ?? .infinity)
        return CGSize(width: offered ?? rows.width, height: rows.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrange(subviews, width: bounds.width)
        for (subview, point) in zip(subviews, rows.points) {
            subview.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .unspecified)
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (points: [CGPoint], width: CGFloat, height: CGFloat) {
        Self.arrange(sizes: subviews.map { $0.sizeThatFits(.unspecified) }, width: width, spacing: spacing)
    }

    /// Where each item goes, and the space they take in all.
    static func arrange(sizes: [CGSize], width: CGFloat, spacing: CGFloat) -> (points: [CGPoint], width: CGFloat, height: CGFloat) {
        var points: [CGPoint] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var widest: CGFloat = 0
        for size in sizes {
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (points, widest, y + rowHeight)
    }
}

/// Four small bars that move while a song plays: marks the current song in
/// lists.
struct PlayingBars: View {
    var isPlaying: Bool
    var color: Color = .white
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20, paused: !isPlaying || reduceMotion)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            Canvas { canvas, size in
                let count = 4
                let slot = size.width / CGFloat(count)
                let width = slot * 0.58
                for i in 0..<count {
                    let phase = t * (3.1 + Double(i) * 0.9) + Double(i) * 1.7
                    let resting: [Double] = [0.5, 0.9, 0.65, 0.4]
                    let level: Double = isPlaying && !reduceMotion ? 0.35 + 0.65 * abs(sin(phase)) : resting[i]
                    let height = max(width, size.height * CGFloat(level))
                    let rect = CGRect(
                        x: slot * CGFloat(i) + (slot - width) / 2, y: size.height - height,
                        width: width, height: height
                    )
                    canvas.fill(Path(roundedRect: rect, cornerRadius: width / 2), with: .color(color))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// The short confirmation that drops in from the top.
struct ToastView: View {
    let toast: Toast

    var body: some View {
        Label(toast.text, systemImage: toast.symbol)
            .font(.subheadline.weight(.medium))
            .lineLimit(2)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: .capsule)
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .accessibilityAddTraits(.isStaticText)
    }
}

extension View {
    /// Present a message that needs attention and clear it when dismissed.
    func noticeAlert(_ notice: Binding<String?>) -> some View {
        alert(
            "Cadence",
            isPresented: Binding(get: { notice.wrappedValue != nil }, set: { if !$0 { notice.wrappedValue = nil } }),
            actions: { Button("OK", role: .cancel) {} },
            message: { Text(notice.wrappedValue ?? "") }
        )
    }

    /// Show the model's confirmations over this view.
    func toasts(_ model: AppModel) -> some View {
        overlay(alignment: .top) {
            if let toast = model.toast {
                ToastView(toast: toast)
                    .id(toast.id)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .onTapGesture { model.dismissToast() }
            }
        }
        .animation(.spring(duration: 0.35), value: model.toast)
    }
}
