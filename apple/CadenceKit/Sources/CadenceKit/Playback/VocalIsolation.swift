import AVFoundation
import AudioToolbox
import Foundation

/// How aggressively instruments are pushed back to keep the voice forward.
public enum VocalIsolationPreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case soft, balanced, strong

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .soft: "Soft"
        case .balanced: "Balanced"
        case .strong: "Strong"
        }
    }

    public var tagline: String {
        switch self {
        case .soft: "Lightly softens instruments"
        case .balanced: "Voice clear, backing pushed back"
        case .strong: "Strongest cut for centre vocals"
        }
    }

    public var symbol: String {
        switch self {
        case .soft: "waveform"
        case .balanced: "person.wave.2"
        case .strong: "person.wave.2.fill"
        }
    }

    var defaultStrength: Float {
        switch self {
        case .soft: 0.5
        case .balanced: 0.8
        case .strong: 1.0
        }
    }

    var defaultBrightness: Float {
        switch self {
        case .soft: 0.65
        case .balanced: 0.5
        case .strong: 0.35
        }
    }
}

/// Real-time vocal isolation settings: mute bass, high percussion, and
/// stereo-panned instruments so centred vocals stand out.
public struct VocalIsolation: Equatable, Codable, Sendable {
    public var isOn: Bool
    public var preset: VocalIsolationPreset
    /// How strongly non-vocal instruments are reduced, 0 to 1.
    public var strength: Float
    /// How much upper vocal air / brightness to keep, 0 (warm) to 1 (clear).
    public var brightness: Float

    public init(
        isOn: Bool = false,
        preset: VocalIsolationPreset = .balanced,
        strength: Float? = nil,
        brightness: Float? = nil
    ) {
        self.isOn = isOn
        self.preset = preset
        self.strength = VocalIsolation.unit(strength ?? preset.defaultStrength, fallback: preset.defaultStrength)
        self.brightness = VocalIsolation.unit(brightness ?? preset.defaultBrightness, fallback: preset.defaultBrightness)
    }

    private enum CodingKeys: String, CodingKey { case isOn, preset, strength, brightness }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let preset = (try? values.decode(VocalIsolationPreset.self, forKey: .preset)) ?? .balanced
        self.init(
            isOn: (try? values.decode(Bool.self, forKey: .isOn)) ?? false,
            preset: preset,
            strength: try? values.decode(Float.self, forKey: .strength),
            brightness: try? values.decode(Float.self, forKey: .brightness)
        )
    }

    static func unit(_ value: Float, fallback: Float) -> Float {
        value.isFinite ? min(max(value, 0), 1) : fallback
    }

    /// Plain numeric parameters consumed by the audio-thread DSP.
    public struct Chain: Equatable, Sendable {
        public var isActive: Bool
        public var strength: Float
        public var brightness: Float

        public static let off = Chain(isActive: false, strength: 0, brightness: 0.5)
    }

    public var chain: Chain {
        guard isOn else { return .off }
        return Chain(
            isActive: true,
            strength: VocalIsolation.unit(strength, fallback: preset.defaultStrength),
            brightness: VocalIsolation.unit(brightness, fallback: preset.defaultBrightness)
        )
    }
}

/// Real-time, lock-free, allocation-free stereo vocal isolator.
///
/// How it works:
/// 1. Converts stereo input into Mid (`(L+R)/2`, where lead vocals usually sit)
///    and Side (`(L-R)/2`, where stereo guitars, pads, keys and reverb sit).
/// 2. Cuts sub-bass and kick rumble below ~180 Hz with a cascaded 4th-order
///    high-pass filter.
/// 3. Splits the remaining signal into vocal body (`180 Hz–1.2 kHz`) and
///    presence (`1.2 kHz+`) and applies a smooth per-band Mid/Side ratio gate so
///    wide instruments duck while centred vocals pass through cleanly.
/// 4. Rolls off high percussion above a brightness-controlled cutoff and glides
///    dry/wet smoothly so toggling never clicks.
public final class VocalIsolatorDSP: @unchecked Sendable {
    private struct Biquad {
        var b0: Float = 1
        var b1: Float = 0
        var b2: Float = 0
        var a1: Float = 0
        var a2: Float = 0
        var z1: Float = 0
        var z2: Float = 0

        mutating func reset() {
            z1 = 0
            z2 = 0
        }

        mutating func process(_ x: Float) -> Float {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }

        mutating func setHighPass(cutoff: Double, sampleRate: Double, q: Double = 0.707_106_78) {
            let sr = max(sampleRate, 8_000)
            let fc = min(max(cutoff, 20), sr * 0.45)
            let w0 = 2.0 * Double.pi * fc / sr
            let cosw = cos(w0)
            let alpha = sin(w0) / (2.0 * q)
            let a0 = 1.0 + alpha
            b0 = Float(((1.0 + cosw) * 0.5) / a0)
            b1 = Float((-(1.0 + cosw)) / a0)
            b2 = b0
            a1 = Float((-2.0 * cosw) / a0)
            a2 = Float((1.0 - alpha) / a0)
        }

        mutating func setLowPass(cutoff: Double, sampleRate: Double, q: Double = 0.707_106_78) {
            let sr = max(sampleRate, 8_000)
            let fc = min(max(cutoff, 20), sr * 0.45)
            let w0 = 2.0 * Double.pi * fc / sr
            let cosw = cos(w0)
            let alpha = sin(w0) / (2.0 * q)
            let a0 = 1.0 + alpha
            b0 = Float(((1.0 - cosw) * 0.5) / a0)
            b1 = Float((1.0 - cosw) / a0)
            b2 = b0
            a1 = Float((-2.0 * cosw) / a0)
            a2 = Float((1.0 - alpha) / a0)
        }
    }

    // Main-thread targets read atomically as plain floats on the audio thread.
    private var wetTarget: Float = 0
    private var strengthTarget: Float = 0.8
    private var brightnessTarget: Float = 0.5

    // Audio-thread state.
    private var sampleRate: Double
    private var wetNow: Float = 0
    private var lastBrightness: Float = -1

    private var midHP1 = Biquad()
    private var midHP2 = Biquad()
    private var sideHP1 = Biquad()
    private var sideHP2 = Biquad()
    private var midSplit = Biquad()
    private var sideSplit = Biquad()
    private var outLP1 = Biquad()
    private var outLP2 = Biquad()

    private var midLowEnv: Float = 0
    private var sideLowEnv: Float = 0
    private var midHighEnv: Float = 0
    private var sideHighEnv: Float = 0
    private var lowMaskNow: Float = 1
    private var highMaskNow: Float = 1

    public init(sampleRate: Double = 48_000) {
        self.sampleRate = max(sampleRate, 8_000)
        updateStaticFilters()
        updateOutputFilter(brightness: 0.5)
    }

    public func update(_ chain: VocalIsolation.Chain) {
        let strength = chain.strength.isFinite ? min(max(chain.strength, 0), 1) : 0
        let brightness = chain.brightness.isFinite ? min(max(chain.brightness, 0), 1) : 0.5
        strengthTarget = strength
        brightnessTarget = brightness
        wetTarget = chain.isActive ? 1 : 0
    }

    public func setSampleRate(_ newRate: Double) {
        let clamped = max(newRate, 8_000)
        guard abs(clamped - sampleRate) > 0.5 else { return }
        sampleRate = clamped
        updateStaticFilters()
        updateOutputFilter(brightness: lastBrightness >= 0 ? lastBrightness : brightnessTarget)
        reset()
    }

    public func reset() {
        midHP1.reset()
        midHP2.reset()
        sideHP1.reset()
        sideHP2.reset()
        midSplit.reset()
        sideSplit.reset()
        outLP1.reset()
        outLP2.reset()
        midLowEnv = 0
        sideLowEnv = 0
        midHighEnv = 0
        sideHighEnv = 0
        lowMaskNow = 1
        highMaskNow = 1
        wetNow = wetTarget
    }

    private func updateStaticFilters() {
        // 4th-order high-pass (two cascaded 2nd-order Butterworth sections).
        midHP1.setHighPass(cutoff: 180, sampleRate: sampleRate)
        midHP2.setHighPass(cutoff: 180, sampleRate: sampleRate)
        sideHP1.setHighPass(cutoff: 180, sampleRate: sampleRate)
        sideHP2.setHighPass(cutoff: 180, sampleRate: sampleRate)
        // Crossover between vocal body and vocal presence/consonants.
        midSplit.setLowPass(cutoff: 1_200, sampleRate: sampleRate)
        sideSplit.setLowPass(cutoff: 1_200, sampleRate: sampleRate)
    }

    private func updateOutputFilter(brightness: Float) {
        let b = Double(min(max(brightness, 0), 1))
        // Warm: 3.6 kHz, Balanced: 5.8 kHz, Clear: 9.5 kHz.
        let cutoff = 3_600.0 + b * b * 5_900.0
        outLP1.setLowPass(cutoff: cutoff, sampleRate: sampleRate)
        outLP2.setLowPass(cutoff: cutoff, sampleRate: sampleRate)
        lastBrightness = brightness
    }

    /// Processes `frames` samples of stereo non-interleaved audio.
    /// Input and output pointers may alias for in-place processing.
    public func process(
        frames: Int,
        inLeft: UnsafePointer<Float>,
        inRight: UnsafePointer<Float>,
        outLeft: UnsafeMutablePointer<Float>,
        outRight: UnsafeMutablePointer<Float>
    ) {
        guard frames > 0 else { return }
        let wetGoal = wetTarget
        let strength = strengthTarget
        let brightness = brightnessTarget

        if abs(brightness - lastBrightness) > 0.005 {
            updateOutputFilter(brightness: brightness)
        }

        // Exact passthrough once faded out.
        if wetGoal == 0 && wetNow < 0.0005 {
            wetNow = 0
            for i in 0..<frames {
                outLeft[i] = inLeft[i]
                outRight[i] = inRight[i]
            }
            return
        }

        let rate = Float(sampleRate)
        let wetGlide = 1 - exp(-1 / (0.018 * rate))
        let envAttack = 1 - exp(-1 / (0.004 * rate))
        let envRelease = 1 - exp(-1 / (0.065 * rate))
        let maskGlide = 1 - exp(-1 / (0.008 * rate))

        // Higher strength sharpens side rejection and lifts vocal presence slightly.
        let sideWeight: Float = 0.8 + strength * 2.4
        let exponent: Float = 1.0 + strength * 2.4
        let maskFloor: Float = 0.25 * (1 - strength) + 0.02
        let presenceLift: Float = 1.0 + strength * 0.22
        let mixStrength = min(max(strength, 0), 1)

        for i in 0..<frames {
            let rawL = inLeft[i]
            let rawR = inRight[i]
            let dryL = rawL.isFinite ? rawL : 0
            let dryR = rawR.isFinite ? rawR : 0

            wetNow += (wetGoal - wetNow) * wetGlide
            let blend = wetNow * mixStrength

            let midIn = 0.5 * (dryL + dryR)
            let sideIn = 0.5 * (dryL - dryR)

            // Remove sub-bass and kick rumble.
            let mid = midHP2.process(midHP1.process(midIn))
            let side = sideHP2.process(sideHP1.process(sideIn))

            // Exact-reconstruction 2-band split.
            let midLow = midSplit.process(mid)
            let midHigh = mid - midLow
            let sideLow = sideSplit.process(side)
            let sideHigh = side - sideLow

            // Envelope tracking per band.
            let ml = abs(midLow)
            let sl = abs(sideLow)
            let mh = abs(midHigh)
            let sh = abs(sideHigh)
            midLowEnv += (ml - midLowEnv) * (ml > midLowEnv ? envAttack : envRelease)
            sideLowEnv += (sl - sideLowEnv) * (sl > sideLowEnv ? envAttack : envRelease)
            midHighEnv += (mh - midHighEnv) * (mh > midHighEnv ? envAttack : envRelease)
            sideHighEnv += (sh - sideHighEnv) * (sh > sideHighEnv ? envAttack : envRelease)

            // Center ratio gate per band (1 when centred, near floor when wide/side-only).
            let lowRatio = midLowEnv / (midLowEnv + sideLowEnv * sideWeight + 1e-6)
            let highRatio = midHighEnv / (midHighEnv + sideHighEnv * sideWeight + 1e-6)
            let lowTarget = max(maskFloor, powf(lowRatio, exponent))
            let highTarget = max(maskFloor, powf(highRatio, exponent * 0.85))
            lowMaskNow += (lowTarget - lowMaskNow) * maskGlide
            highMaskNow += (highTarget - highMaskNow) * maskGlide

            let focused = midLow * lowMaskNow + midHigh * highMaskNow * presenceLift
            let isolated = outLP2.process(outLP1.process(focused))

            let yL = dryL + blend * (isolated - dryL)
            let yR = dryR + blend * (isolated - dryR)
            outLeft[i] = yL.isFinite ? max(-1, min(1, yL)) : 0
            outRight[i] = yR.isFinite ? max(-1, min(1, yR)) : 0
        }
    }
}

/// Pre-allocated stereo scratch memory so `VocalIsolatorAudioUnit` never
/// allocates on the audio thread.
private final class RenderScratch: @unchecked Sendable {
    let capacity: Int
    let left: UnsafeMutablePointer<Float>
    let right: UnsafeMutablePointer<Float>
    private let bufferListMemory: UnsafeMutableRawPointer
    var bufferList: UnsafeMutablePointer<AudioBufferList> {
        bufferListMemory.assumingMemoryBound(to: AudioBufferList.self)
    }

    init(capacity: Int) {
        self.capacity = capacity
        left = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        right = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        left.initialize(repeating: 0, count: capacity)
        right.initialize(repeating: 0, count: capacity)
        bufferListMemory = UnsafeMutableRawPointer.allocate(
            byteCount: AudioBufferList.sizeInBytes(maximumBuffers: 2),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        bufferList.pointee.mNumberBuffers = 2
    }

    deinit {
        left.deallocate()
        right.deallocate()
        bufferListMemory.deallocate()
    }

    func prepare(frames: AUAudioFrameCount) {
        let bytes = frames * UInt32(MemoryLayout<Float>.size)
        bufferList.pointee.mNumberBuffers = 2
        let list = UnsafeMutableAudioBufferListPointer(bufferList)
        list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: left)
        list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: right)
    }
}

private final class RenderState: @unchecked Sendable {
    var scratch: RenderScratch?
}

/// In-process `AUAudioUnit` wrapping `VocalIsolatorDSP` so `AVAudioEngine`
/// can mute instruments inline while keeping gapless playback, scrubbing,
/// equaliser and concert mode intact.
public final class VocalIsolatorAudioUnit: AUAudioUnit {
    public static let componentDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: 0x6376_6f63, // 'cvoc'
        componentManufacturer: 0x6361_646e, // 'cadn'
        componentFlags: 0,
        componentFlagsMask: 0
    )

    private static let registration: Void = {
        AUAudioUnit.registerSubclass(
            VocalIsolatorAudioUnit.self,
            as: componentDescription,
            name: "Cadence: Vocal Isolator",
            version: 1
        )
    }()

    public static func registerIfNeeded() {
        _ = registration
    }

    public let dsp = VocalIsolatorDSP()
    private let renderState = RenderState()
    private var inputBus: AUAudioUnitBus!
    private var outputBus: AUAudioUnitBus!
    private var _inputBusses: AUAudioUnitBusArray!
    private var _outputBusses: AUAudioUnitBusArray!

    public override init(
        componentDescription: AudioComponentDescription,
        options: AudioComponentInstantiationOptions = []
    ) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        try super.init(componentDescription: componentDescription, options: options)
        inputBus = try AUAudioUnitBus(format: format)
        outputBus = try AUAudioUnitBus(format: format)
        _inputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [inputBus])
        _outputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outputBus])
    }

    public override var inputBusses: AUAudioUnitBusArray { _inputBusses }
    public override var outputBusses: AUAudioUnitBusArray { _outputBusses }

    public override var maximumFramesToRender: AUAudioFrameCount {
        get { super.maximumFramesToRender }
        set { super.maximumFramesToRender = newValue }
    }

    public override func allocateRenderResources() throws {
        guard inputBus.format.channelCount == outputBus.format.channelCount,
              outputBus.format.channelCount == 2
        else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
        }
        try super.allocateRenderResources()
        dsp.setSampleRate(outputBus.format.sampleRate)
        dsp.reset()
        renderState.scratch = RenderScratch(capacity: Int(max(maximumFramesToRender, 4_096)))
    }

    public override func deallocateRenderResources() {
        super.deallocateRenderResources()
        renderState.scratch = nil
    }

    public override var internalRenderBlock: AUInternalRenderBlock {
        let dsp = self.dsp
        let renderState = self.renderState
        return { actionFlags, timestamp, frameCount, _, outputData, _, pullInputBlock in
            guard let pullInputBlock else { return kAudioUnitErr_NoConnection }
            guard let scratch = renderState.scratch, Int(frameCount) <= scratch.capacity else {
                return kAudioUnitErr_TooManyFramesToProcess
            }
            scratch.prepare(frames: frameCount)
            let status = pullInputBlock(actionFlags, timestamp, frameCount, 0, scratch.bufferList)
            guard status == noErr else { return status }

            let inBuffers = UnsafeMutableAudioBufferListPointer(scratch.bufferList)
            guard inBuffers.count >= 2,
                  let inLeft = inBuffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let inRight = inBuffers[1].mData?.assumingMemoryBound(to: Float.self)
            else {
                return kAudioUnitErr_FormatNotSupported
            }

            let outBuffers = UnsafeMutableAudioBufferListPointer(outputData)
            guard outBuffers.count >= 2 else { return kAudioUnitErr_FormatNotSupported }
            let byteCount = frameCount * UInt32(MemoryLayout<Float>.size)
            outBuffers[0].mDataByteSize = byteCount
            outBuffers[1].mDataByteSize = byteCount

            let outLeft: UnsafeMutablePointer<Float>
            let outRight: UnsafeMutablePointer<Float>
            if let l = outBuffers[0].mData?.assumingMemoryBound(to: Float.self),
               let r = outBuffers[1].mData?.assumingMemoryBound(to: Float.self)
            {
                outLeft = l
                outRight = r
            } else {
                outBuffers[0].mData = UnsafeMutableRawPointer(inLeft)
                outBuffers[1].mData = UnsafeMutableRawPointer(inRight)
                outLeft = inLeft
                outRight = inRight
            }

            dsp.process(
                frames: Int(frameCount),
                inLeft: inLeft,
                inRight: inRight,
                outLeft: outLeft,
                outRight: outRight
            )
            return noErr
        }
    }
}
