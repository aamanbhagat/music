import Foundation

/// A place to hear the music in.
public enum Venue: String, CaseIterable, Codable, Identifiable, Sendable {
    case club, theatre, arena, stadium

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .club: "Club"
        case .theatre: "Theatre"
        case .arena: "Arena"
        case .stadium: "Stadium"
        }
    }

    public var tagline: String {
        switch self {
        case .club: "A small room, close to the stage"
        case .theatre: "A warm hall with a balcony"
        case .arena: "A big room with a long echo"
        case .stadium: "Open and huge, far from the stage"
        }
    }

    public var symbol: String {
        switch self {
        case .club: "music.mic"
        case .theatre: "theatermasks.fill"
        case .arena: "sportscourt.fill"
        case .stadium: "person.3.fill"
        }
    }

    /// The reverb the system provides that is closest to this room.
    enum Room: Sendable { case mediumRoom, mediumHall, largeHall, largeHall2 }

    var room: Room {
        switch self {
        case .club: .mediumRoom
        case .theatre: .mediumHall
        case .arena: .largeHall
        case .stadium: .largeHall2
        }
    }

    /// How much of the sound is the room's, at full strength, in percent.
    var wet: Float {
        switch self {
        case .club: 14
        case .theatre: 24
        case .arena: 32
        case .stadium: 40
        }
    }

    /// The echo off the back wall: its delay in seconds, how much of it is
    /// mixed in (percent), how much repeats (percent) and how dull it is (Hz).
    var echo: (delay: Double, mix: Float, feedback: Float, cutoff: Float) {
        switch self {
        case .club: (0.014, 6, 6, 4_500)
        case .theatre: (0.028, 9, 10, 4_000)
        case .arena: (0.055, 14, 14, 3_500)
        case .stadium: (0.095, 18, 18, 3_000)
        }
    }

    /// Gains in decibels for the four tone bands (see `Concert.toneBands`):
    /// the thump a PA adds, a little less mud, voices and cymbals forward,
    /// and the highs a big room soaks up.
    var tone: [Float] {
        switch self {
        case .club: [3.0, -1.0, 2.0, -1.0]
        case .theatre: [2.5, -1.5, 1.5, -2.0]
        case .arena: [3.5, -2.0, 2.0, -3.0]
        case .stadium: [4.0, -2.5, 1.5, -4.0]
        }
    }

    /// How big the crowd is, compared with an arena's.
    var crowdSize: Float {
        switch self {
        case .club: 0.5
        case .theatre: 0.75
        case .arena: 1.0
        case .stadium: 1.25
        }
    }
}

/// Concert mode: play the music as if heard from the audience of a live
/// show. A room around the sound, an echo off the back wall, the tone of a
/// PA system and a crowd that cheers between songs.
public struct Concert: Equatable, Codable, Sendable {
    public var isOn: Bool
    public var venue: Venue
    /// How much of the room is heard, 0 to 1.
    public var intensity: Float
    /// How loud the crowd is, 0 to 1.
    public var crowd: Float

    public init(isOn: Bool = false, venue: Venue = .arena, intensity: Float = 0.7, crowd: Float = 0.5) {
        self.isOn = isOn
        self.venue = venue
        self.intensity = Concert.unit(intensity, fallback: 0.7)
        self.crowd = Concert.unit(crowd, fallback: 0.5)
    }

    private enum CodingKeys: String, CodingKey { case isOn, venue, intensity, crowd }

    /// Settings saved by another version, or damaged, fall back to the defaults.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            isOn: (try? values.decode(Bool.self, forKey: .isOn)) ?? false,
            venue: (try? values.decode(Venue.self, forKey: .venue)) ?? .arena,
            intensity: (try? values.decode(Float.self, forKey: .intensity)) ?? 0.7,
            crowd: (try? values.decode(Float.self, forKey: .crowd)) ?? 0.5
        )
    }

    static func unit(_ value: Float, fallback: Float) -> Float {
        value.isFinite ? min(max(value, 0), 1) : fallback
    }

    /// Centre of the four tone bands, in hertz: a low shelf, a dip in the
    /// low mids, a presence peak and a high shelf.
    public static let toneBands: [Float] = [95, 320, 3_200, 9_500]

    /// What the audio chain should do right now.
    public var chain: Chain {
        guard isOn else { return .off }
        let k = Concert.unit(intensity, fallback: 0.7)
        let echo = venue.echo
        let tone = venue.tone.map { $0 * k }
        let crowd = Concert.unit(self.crowd, fallback: 0.5) * venue.crowdSize
        return Chain(
            isActive: true,
            room: venue.room,
            roomMix: venue.wet * k,
            echoDelay: echo.delay,
            echoMix: echo.mix * k,
            echoFeedback: echo.feedback,
            echoCutoff: echo.cutoff,
            tone: tone,
            // The boosted bands and the room's own energy need space, as
            // with the equaliser, so that loud passages stay clean.
            headroom: -(max(0, tone.max() ?? 0) + 1.5 * k),
            murmur: crowd,
            applause: crowd
        )
    }

    /// The settings of every audio unit that makes up the sound of the room.
    public struct Chain: Equatable, Sendable {
        public var isActive: Bool
        var room: Venue.Room
        /// Percent of the sound that is the room's.
        public var roomMix: Float
        public var echoDelay: Double
        /// Percent of the sound that is the echo.
        public var echoMix: Float
        public var echoFeedback: Float
        public var echoCutoff: Float
        /// Gain of each tone band, in decibels.
        public var tone: [Float]
        /// Overall gain that keeps the louder sound from distorting, in decibels (zero or less).
        public var headroom: Float
        /// Level of the crowd's murmur and of its applause, 0 to about 1.25.
        public var murmur: Float
        public var applause: Float

        static let off = Chain(
            isActive: false, room: .mediumRoom, roomMix: 0, echoDelay: 0.02, echoMix: 0, echoFeedback: 0,
            echoCutoff: 4_000, tone: [0, 0, 0, 0], headroom: 0, murmur: 0, applause: 0
        )
    }
}

/// Makes the sound of a crowd from scratch: a murmur of voices between
/// songs, and applause that swells and fades when a song ends. Nothing is
/// recorded; it is noise, shaped. `render` is called on the audio thread
/// and does no allocation and takes no locks.
///
/// The settings are plain numbers the main thread writes and the audio
/// thread reads; a number is read whole or not at all, so no lock is needed.
public final class CrowdSynth: @unchecked Sendable {
    public static let sampleRate: Double = 48_000

    /// Level of the murmur, 0 for none.
    public var murmur: Float = 0
    /// Level of the applause, 0 for none.
    public var applause: Float = 0

    private var cheerCount = 0
    private var cheerSeconds: Float = 4

    // Audio-thread state, kept in plain memory so rendering never allocates
    // or checks for overlapping access.
    private var seenCheers = 0
    private var time: Float = -1  // seconds since the cheer began; negative when not cheering
    private var length: Float = 4
    private var murmurNow: Float = 0
    private var applauseNow: Float = 0
    private var wobble: Float = 0.8
    private var wobbleTarget: Float = 0.8
    private var untilNewWobble = 0
    /// Random number generator state, left and right.
    private let rng = UnsafeMutablePointer<UInt32>.allocate(capacity: 2)
    /// Filter memory: low-pass, slow low-pass, bright low-pass and clap
    /// loudness, each left then right.
    private let memory = UnsafeMutablePointer<Float>.allocate(capacity: 8)

    public init(seed: UInt32 = 0x9E37_79B9) {
        rng[0] = seed | 1
        rng[1] = (seed &* 2_654_435_761) | 1
        memory.initialize(repeating: 0, count: 8)
    }

    deinit {
        rng.deallocate()
        memory.deallocate()
    }

    /// Start the crowd cheering for about `seconds`, swelling up quickly
    /// and fading away.
    public func cheer(for seconds: Double) {
        cheerSeconds = Float(min(max(seconds, 0.5), 20))
        cheerCount &+= 1
    }

    // MARK: Rendering

    private static let attack: Float = 0.35
    private static let murmurGain: Float = 0.22
    private static let applauseGain: Float = 0.5

    /// The cheer's loudness `t` seconds in, 0 to 1: a quick swell, a
    /// plateau, then a fade.
    static func envelope(at t: Float, length: Float) -> Float {
        guard t >= 0 else { return 0 }
        if t < attack {
            let x = t / attack
            return x * x * (3 - 2 * x)
        }
        let hold = length * 0.35
        if t < hold { return 1 }
        return exp(-(t - hold) / (length * 0.22))
    }

    private static func random(_ state: inout UInt32) -> Float {
        // xorshift32, mapped to -1...1
        state ^= state << 13
        state ^= state >> 17
        state ^= state << 5
        return Float(Int32(bitPattern: state)) / Float(Int32.max)
    }

    /// Fill `frames` samples of each channel.
    public func render(frames: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        let murmurTarget = murmur.isFinite ? min(max(murmur, 0), 2) : 0
        let applauseTarget = applause.isFinite ? min(max(applause, 0), 2) : 0
        if cheerCount != seenCheers {
            seenCheers = cheerCount
            length = cheerSeconds
            time = 0
        }
        // Silent, and finished fading out: nothing to make.
        if murmurTarget == 0, applauseTarget == 0, murmurNow < 0.0005, applauseNow < 0.0005 {
            murmurNow = 0
            applauseNow = 0
            time = -1
            left.update(repeating: 0, count: frames)
            right.update(repeating: 0, count: frames)
            return
        }

        let rate = Float(Self.sampleRate)
        let step = 1 / rate
        // One-pole filters: the murmur lives between about 250 and 1800 Hz,
        // applause is the noise above about 1200 Hz.
        let lowCoefficient: Float = 1 - exp(-2 * .pi * 1_800 / rate)
        let slowCoefficient: Float = 1 - exp(-2 * .pi * 250 / rate)
        let brightCoefficient: Float = 1 - exp(-2 * .pi * 1_200 / rate)
        let clapDecay: Float = exp(-1 / (0.006 * rate))
        // Levels glide to their new values over a few hundredths of a
        // second, so that turning the crowd up or down does not click.
        let glide: Float = 0.0005

        for i in 0..<frames {
            murmurNow += (murmurTarget - murmurNow) * glide
            applauseNow += (applauseTarget - applauseNow) * glide

            var cheer: Float = 0
            if time >= 0 {
                cheer = Self.envelope(at: time, length: length)
                time += step
                if time > Self.attack, cheer < 0.001 {
                    time = -1
                    cheer = 0
                }
            }
            // The crowd's murmur rises and falls over a few seconds.
            if untilNewWobble <= 0 {
                wobbleTarget = 0.55 + 0.45 * (Self.random(&rng[0]) * 0.5 + 0.5)
                untilNewWobble = Int(Self.sampleRate * 0.4)
            }
            untilNewWobble -= 1
            wobble += (wobbleTarget - wobble) * 0.00008

            // How many claps a second: a few at rest, hundreds at the peak.
            let clapChance = cheer > 0 ? (20 + 260 * cheer) / rate : 0

            for channel in 0..<2 {
                let n = Self.random(&rng[channel])
                let low = memory + channel
                let slow = memory + 2 + channel
                let bright = memory + 4 + channel
                let clap = memory + 6 + channel

                low.pointee += lowCoefficient * (n - low.pointee)
                slow.pointee += slowCoefficient * (low.pointee - slow.pointee)
                let voices = (low.pointee - slow.pointee) * Self.murmurGain * murmurNow * wobble

                var clapping: Float = 0
                if cheer > 0 {
                    let roll = Self.random(&rng[channel]) * 0.5 + 0.5
                    if roll < clapChance {
                        clap.pointee = max(clap.pointee, 0.5 + 0.5 * (Self.random(&rng[channel]) * 0.5 + 0.5))
                    }
                    let grit = Self.random(&rng[channel])
                    bright.pointee += brightCoefficient * (grit - bright.pointee)
                    clapping = (grit - bright.pointee) * clap.pointee * (0.35 + 0.65 * cheer)
                        * Self.applauseGain * applauseNow
                }
                clap.pointee *= clapDecay
                // Keep the sum inside the range a speaker can take.
                let value = max(-0.9, min(0.9, voices + clapping))
                if channel == 0 { left[i] = value } else { right[i] = value }
            }
        }
    }
}
