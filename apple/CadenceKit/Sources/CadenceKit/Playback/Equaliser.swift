import Foundation

/// The equaliser's settings: ten bands, an octave apart.
public struct Equaliser: Equatable, Codable, Sendable {
    /// Centre of each band, in hertz.
    public static let frequencies: [Float] = [32, 64, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000]
    public static let bandCount = frequencies.count
    /// How far a band can be raised or lowered, in decibels.
    public static let range: Float = 12

    public var isOn: Bool
    /// One gain per band, in decibels.
    public var gains: [Float]

    public init(isOn: Bool = false, gains: [Float] = Equaliser.flat) {
        self.isOn = isOn
        self.gains = Equaliser.fitted(gains)
    }

    public static let flat = [Float](repeating: 0, count: bandCount)

    /// Exactly ten gains, each inside the range.
    public static func fitted(_ gains: [Float]) -> [Float] {
        (0..<bandCount).map { i in
            let gain = i < gains.count && gains[i].isFinite ? gains[i] : 0
            return min(max(gain, -range), range)
        }
    }

    /// The preset these gains belong to, if any.
    public var preset: Preset? {
        Preset.all.first { preset in
            zip(preset.gains, gains).allSatisfy { abs($0 - $1) < 0.05 }
        }
    }

    public var isFlat: Bool { gains.allSatisfy { abs($0) < 0.05 } }

    /// How much to turn everything down so that raised bands cannot push
    /// the loudest parts into distortion: the largest boost, in decibels.
    public var headroom: Float {
        guard isOn else { return 0 }
        return -max(0, gains.max() ?? 0)
    }

    /// The gains actually applied (all zero while the equaliser is off).
    public var applied: [Float] {
        isOn ? gains : Equaliser.flat
    }

    public mutating func set(band: Int, to gain: Float) {
        guard gains.indices.contains(band) else { return }
        gains[band] = min(max(gain, -Equaliser.range), Equaliser.range)
    }

    /// Short label for a band: `32`, `1k`, `16k`.
    public static func label(forBand band: Int) -> String {
        guard frequencies.indices.contains(band) else { return "" }
        let hz = frequencies[band]
        return hz >= 1_000 ? "\(Int(hz / 1_000))k" : "\(Int(hz))"
    }

    public struct Preset: Identifiable, Equatable, Sendable {
        public let name: String
        public let gains: [Float]
        public var id: String { name }

        public static let all: [Preset] = [
            Preset(name: "Flat", gains: Equaliser.flat),
            Preset(name: "Bass Boost", gains: [6, 5, 4, 2, 0, 0, 0, 0, 0, 0]),
            Preset(name: "Bass Cut", gains: [-6, -5, -4, -2, 0, 0, 0, 0, 0, 0]),
            Preset(name: "Treble Boost", gains: [0, 0, 0, 0, 0, 1, 2, 4, 5, 6]),
            Preset(name: "Vocal", gains: [-3, -2, -1, 1, 3, 4, 4, 2, 0, -1]),
            Preset(name: "Rock", gains: [5, 4, 2, 0, -1, -1, 1, 3, 4, 5]),
            Preset(name: "Pop", gains: [-1, 0, 2, 3, 4, 3, 1, 0, -1, -1]),
            Preset(name: "Hip-Hop", gains: [6, 5, 2, 1, -1, -1, 1, 0, 2, 3]),
            Preset(name: "Electronic", gains: [5, 4, 1, 0, -2, 1, 1, 2, 4, 5]),
            Preset(name: "Jazz", gains: [3, 2, 1, 2, -1, -1, 0, 1, 2, 3]),
            Preset(name: "Classical", gains: [4, 3, 2, 1, 0, 0, 0, 2, 3, 4]),
            Preset(name: "Acoustic", gains: [4, 4, 3, 1, 1, 1, 2, 3, 3, 2]),
            Preset(name: "Late Night", gains: [-4, -2, 0, 1, 2, 3, 2, 1, 0, -2]),
        ]
    }
}
