import SwiftUI

/// Cadence's own visual identity: a teal-to-indigo palette and generated
/// artwork tiles. Structure and materials come from the system.
public enum Theme {
    public static let teal = Color(red: 0.07, green: 0.72, blue: 0.69)
    public static let indigo = Color(red: 0.33, green: 0.30, blue: 0.86)
    public static let accent = Color(red: 0.16, green: 0.56, blue: 0.80)

    public static let brandGradient = LinearGradient(
        colors: [teal, indigo], startPoint: .topLeading, endPoint: .bottomTrailing
    )

    public static let cornerRadius: CGFloat = 10
    public static let rowArtSize: CGFloat = 46
    public static let tileSize: CGFloat = 148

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

extension View {
    /// Present a short message from the model and clear it when dismissed.
    func noticeAlert(_ notice: Binding<String?>) -> some View {
        alert(
            "Cadence",
            isPresented: Binding(get: { notice.wrappedValue != nil }, set: { if !$0 { notice.wrappedValue = nil } }),
            actions: { Button("OK", role: .cancel) {} },
            message: { Text(notice.wrappedValue ?? "") }
        )
    }
}
