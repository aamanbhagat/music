import AVFoundation
import CoreBindings
import Foundation
import MediaPlayer
import Observation

#if os(macOS)
import AppKit
#else
import UIKit
#endif

public enum RepeatMode: String, Sendable {
    case off, all, one

    public var next: RepeatMode {
        switch self {
        case .off: .all
        case .all: .one
        case .one: .off
        }
    }
}

/// Plays tracks from the library and owns the play queue.
///
/// Audio goes through `AVAudioEngine`, which decodes every format the
/// library stores (Opus in CAF, AAC, ALAC, FLAC, WAV), with an equaliser
/// and volume levelling between the player and the output.
///
/// Songs follow each other without a gap: shortly before one ends, the next
/// is scheduled right behind it on the same player, so the audio never
/// stops in between.
@MainActor
@Observable
public final class PlayerEngine {
    // MARK: Observable state

    public private(set) var queue: [Track] = []
    public private(set) var currentIndex: Int?
    public private(set) var isPlaying = false { didSet { if isPlaying != oldValue { applyConcert() } } }
    public private(set) var position: TimeInterval = 0
    public private(set) var duration: TimeInterval = 0
    public var shuffle = false { didSet { if shuffle != oldValue { reshuffle() } } }
    public var repeatMode: RepeatMode = .off { didSet { if repeatMode != oldValue { upcomingChanged() } } }
    /// Fires when the timer set by `sleep(after:)` runs out.
    public private(set) var sleepDeadline: Date?
    /// Play every song at a similar loudness, using its measurement.
    public var levelVolume = true { didSet { if levelVolume != oldValue { applyGain() } } }
    /// The gain applied to the current song, in decibels.
    public private(set) var levelGainDB: Float = 0
    /// Tone controls. Changes are heard at once.
    public var equaliser = Equaliser() { didSet { if equaliser != oldValue { applyEqualiser() } } }
    /// The sound of a live show: a room around the music, an echo, the tone of a
    /// PA system and a crowd that cheers between songs. Changes are heard at once.
    public var concert = Concert() { didSet { if concert != oldValue { applyConcert() } } }
    /// Real-time vocal isolation: mute bass, percussion and wide instruments
    /// while keeping centred vocals forward.
    public var vocalIsolation = VocalIsolation() { didSet { if vocalIsolation != oldValue { applyVocalIsolation() } } }
    /// Output volume, 0 to 1 (the Mac's own slider; iPhone uses its buttons).
    public var volume: Float = 1 { didSet { applyVolume() } }
    /// How far into its file the current song starts, in seconds: more than
    /// zero when its intro was trimmed off. `position` and `duration` only
    /// count the part that is played.
    public private(set) var trimOffset: TimeInterval = 0

    public var current: Track? {
        guard let i = currentIndex, queue.indices.contains(i) else { return nil }
        return queue[i]
    }

    /// Tracks that will play after the current one, in play order.
    public var upNext: [Track] {
        guard let i = currentIndex else { return [] }
        return order.drop { $0 != i }.dropFirst().map { queue[$0] }
    }

    // MARK: Private state

    private let core: CadenceCore
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    /// The equaliser; its overall gain also does the volume levelling.
    private let eq = AVAudioUnitEQ(numberOfBands: Equaliser.bandCount)
    /// Converts the song into stereo before vocal isolation and before the
    /// crowd is mixed in (so concert cheering stays unaffected).
    private let songBus = AVAudioMixerNode()
    /// In-process audio unit that isolates vocals in real time.
    private var vocalUnit: AVAudioUnit?
    private var vocalDSP: VocalIsolatorDSP?
    private var vocalConnected = false
    private var vocalLoading = false
    /// Joins the equaliser's output (and the crowd) into one stereo signal,
    /// whatever the song's own channel layout.
    private let bus = AVAudioMixerNode()
    /// The tone of a PA system, only in the signal path while concert mode is on.
    private let stageEQ = AVAudioUnitEQ(numberOfBands: Concert.toneBands.count)
    private let delay = AVAudioUnitDelay()
    private let reverb = AVAudioUnitReverb()
    private let crowd = CrowdSynth()
    /// Made when sound output first becomes available, since a machine may have none.
    private var crowdNode: AVAudioSourceNode?
    private var crowdFormat: AVAudioFormat?
    private var loadedRoom: Venue.Room?
    private var concertBypass: Task<Void, Never>?
    private var connectedFormat: AVAudioFormat?
    private var file: AVAudioFile?
    /// The part of `file` that is played: all of it, unless the song was trimmed.
    private var window = PlayWindow(start: 0, end: 0)
    /// Frame of `file` at which the currently scheduled segment starts.
    private var segmentStart: AVAudioFramePosition = 0
    /// The player's own clock (in frames) when that segment started. Zero
    /// until a song has followed another without a gap.
    private var baseSample: AVAudioFramePosition = 0
    /// The song already scheduled behind the current one.
    private struct Queued {
        var index: Int
        var trackID: String
        var file: AVAudioFile
        var window: PlayWindow
    }
    private var queued: Queued?
    /// A next song that cannot follow without a gap (another format, or
    /// unreadable): not tried again until the plan changes.
    private var notGapless: Int?
    /// How many times a song has taken over from the one before it without
    /// the player stopping.
    @ObservationIgnored private(set) var gaplessHandovers = 0
    private var artworkCache: (id: String, artwork: MPMediaItemArtwork)?
    /// Position to report while the node is not rendering.
    private var restingFrame: AVAudioFramePosition = 0
    /// Bumped whenever scheduled audio is thrown away, so the completion
    /// callbacks of old segments can tell they are stale.
    private var generation = 0
    /// Queue indices in the order they will be played.
    private var order: [Int] = []
    private var ticker: Timer?
    private var sleepTimer: Timer?
    /// Listening time on the current track, reported to the library.
    private var listened: TimeInterval = 0
    private var lastTick: Date?

    public init(core: CadenceCore) {
        self.core = core
        engine.attach(node)
        engine.attach(eq)
        for (band, frequency) in zip(eq.bands, Equaliser.frequencies) {
            band.filterType = .parametric
            band.frequency = frequency
            band.bandwidth = 1
            band.gain = 0
            band.bypass = false
        }
        engine.attach(songBus)
        engine.attach(bus)
        engine.attach(stageEQ)
        engine.attach(delay)
        engine.attach(reverb)
        for (band, frequency) in zip(stageEQ.bands, Concert.toneBands) {
            band.filterType = .parametric
            band.frequency = frequency
            band.bandwidth = 1
            band.gain = 0
            band.bypass = false
        }
        stageEQ.bands[0].filterType = .lowShelf
        stageEQ.bands[3].filterType = .highShelf
        for unit in [stageEQ, delay, reverb] as [AVAudioUnitEffect] { unit.bypass = true }
        loadVocalUnitIfNeeded()
        configureRemoteCommands()
        observeInterruptions()
    }

    // MARK: - Starting playback

    /// Replace the queue with `tracks` and start at `index`.
    public func play(_ tracks: [Track], startingAt index: Int = 0) {
        guard !tracks.isEmpty else { return }
        finishListening()
        queue = tracks
        let start = min(max(index, 0), tracks.count - 1)
        rebuildOrder(startingAt: start)
        start_(index: start, autoplay: true)
        cheer(for: 2.5)
    }

    /// Load `tracks` as the queue without starting to play.
    public func prepare(_ tracks: [Track], startingAt index: Int = 0) {
        guard !tracks.isEmpty else { return }
        finishListening()
        queue = tracks
        let start = min(max(index, 0), tracks.count - 1)
        rebuildOrder(startingAt: start)
        start_(index: start, autoplay: false)
    }

    /// Shuffle `tracks` and play them.
    public func playShuffled(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        shuffle = true
        play(tracks, startingAt: Int.random(in: 0..<tracks.count))
    }

    /// Insert right after the current track.
    public func playNext(_ track: Track) {
        guard let i = currentIndex else { return play([track]) }
        queue.append(track)
        let new = queue.count - 1
        let at = (order.firstIndex(of: i) ?? order.count - 1) + 1
        order.insert(new, at: at)
        upcomingChanged()
    }

    /// Add to the end of the queue.
    public func playLater(_ track: Track) {
        guard currentIndex != nil else { return play([track]) }
        queue.append(track)
        order.append(queue.count - 1)
        upcomingChanged()
    }

    /// Reorder the songs waiting after the current one. Offsets are
    /// positions in `upNext`.
    public func moveUpNext(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard let i = currentIndex, let at = order.firstIndex(of: i) else { return }
        var tail = Array(order[(at + 1)...])
        let valid = source.filter { tail.indices.contains($0) }
        guard !valid.isEmpty else { return }
        let moving = valid.map { tail[$0] }
        var target = min(max(destination, 0), tail.count)
        for offset in valid.reversed() {
            tail.remove(at: offset)
            if offset < destination { target -= 1 }
        }
        tail.insert(contentsOf: moving, at: min(max(target, 0), tail.count))
        order = Array(order[...at]) + tail
        upcomingChanged()
    }

    /// Take songs out of what plays next. Offsets are positions in `upNext`.
    public func removeUpNext(atOffsets offsets: IndexSet) {
        guard let i = currentIndex, let at = order.firstIndex(of: i) else { return }
        let tail = Array(order[(at + 1)...])
        let targets = offsets.filter { tail.indices.contains($0) }.map { tail[$0] }
        // Highest first, so the positions still to be removed do not shift.
        for index in targets.sorted(by: >) {
            removeQueueIndex(index)
        }
    }

    /// Forget everything waiting after the current song.
    public func clearUpNext() {
        removeUpNext(atOffsets: IndexSet(integersIn: 0..<upNext.count))
    }

    /// Jump to a track that is already in the queue.
    public func jump(to track: Track) {
        guard let i = queue.firstIndex(where: { $0.id == track.id }) else { return }
        finishListening()
        start_(index: i, autoplay: true)
    }

    // MARK: - Transport

    public func togglePlayPause() {
        isPlaying ? pause() : resume()
    }

    public func resume() {
        guard file != nil else {
            if let i = currentIndex { start_(index: i, autoplay: true) }
            return
        }
        startOutput()
        publishNowPlaying()
    }

    private func startOutput() {
        // No output device last time; one may have been plugged in since.
        if connectedFormat == nil, let file { schedule(file, from: restingFrame) }
        guard connectedFormat != nil else {
            isPlaying = false
            stopTicker()
            return
        }
        do {
            try activateSession()
            if !engine.isRunning { try engine.start() }
            node.play()
            isPlaying = true
            startTicker()
        } catch {
            isPlaying = false
            stopTicker()
        }
    }

    public func pause() {
        guard isPlaying else { return }
        restingFrame = currentFrame()
        node.pause()
        isPlaying = false
        accumulateListening()
        stopTicker()
        updatePosition()
        publishNowPlaying()
    }

    public func next() {
        advance(userInitiated: true)
    }

    /// Restart the track, or go to the previous one when near its start.
    public func previous() {
        if position > 3 {
            seek(to: 0)
            return
        }
        guard let i = currentIndex, let at = order.firstIndex(of: i) else { return }
        if at > 0 {
            finishListening()
            start_(index: order[at - 1], autoplay: isPlaying)
        } else {
            seek(to: 0)
        }
    }

    public func seek(to seconds: TimeInterval) {
        guard let file else { return }
        let rate = file.processingFormat.sampleRate
        let target = window.start + AVAudioFramePosition(max(0, min(seconds, duration)) * rate)
        let wasPlaying = isPlaying
        schedule(file, from: min(target, max(window.start, window.end - 1)))
        if wasPlaying { node.play() }
        updatePosition()
        publishNowPlaying()
    }

    /// Jump forward or back by a few seconds.
    public func skip(by seconds: TimeInterval) {
        seek(to: livePosition() + seconds)
    }

    /// The position right now. `position` only moves a few times a second;
    /// this is for drawing that follows the music smoothly.
    public func livePosition() -> TimeInterval {
        guard let file else { return 0 }
        return min(duration, max(0, Double(currentFrame() - window.start) / file.processingFormat.sampleRate))
    }

    public func stop() {
        finishListening()
        generation += 1
        queued = nil
        notGapless = nil
        if connectedFormat != nil {
            node.stop()
            engine.stop()
        }
        file = nil
        queue = []
        order = []
        currentIndex = nil
        isPlaying = false
        position = 0
        duration = 0
        trimOffset = 0
        stopTicker()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    /// Pause after `interval`; pass `nil` to cancel.
    public func sleep(after interval: TimeInterval?) {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepDeadline = nil
        guard let interval else { return }
        sleepDeadline = Date().addingTimeInterval(interval)
        sleepTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.pause()
                self?.sleepDeadline = nil
            }
        }
    }

    // MARK: - Queue upkeep

    /// Drop a track from the queue, for example because it was deleted.
    public func remove(trackID: String) {
        guard let removed = queue.firstIndex(where: { $0.id == trackID }) else { return }
        removeQueueIndex(removed)
    }

    private func removeQueueIndex(_ removed: Int) {
        guard queue.indices.contains(removed) else { return }
        let wasCurrent = removed == currentIndex
        let hadQueued = queued != nil
        let wasPlaying = isPlaying
        let successor: Int? = wasCurrent ? nextIndex(after: removed, wrap: false) : nil

        queue.remove(at: removed)
        order = order.filter { $0 != removed }.map { $0 > removed ? $0 - 1 : $0 }
        let shift: (Int) -> Int = { $0 > removed ? $0 - 1 : $0 }

        if wasCurrent {
            listened = 0
            if let successor {
                start_(index: shift(successor), autoplay: wasPlaying)
            } else {
                stop()
            }
        } else {
            if let i = currentIndex { currentIndex = shift(i) }
            notGapless = nil
            // Positions moved under the song scheduled next: plan it again.
            if hadQueued { rescheduleCurrent() }
        }
    }

    /// Refresh queued tracks with their latest library versions (edited
    /// titles, favourite state) and drop any that no longer exist.
    func libraryDidChange(_ tracks: [Track]) {
        guard !queue.isEmpty else { return }
        let byID = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for gone in queue.map(\.id) where byID[gone] == nil {
            remove(trackID: gone)
        }
        queue = queue.map { byID[$0.id] ?? $0 }
        // The current song may just have been measured, or trimmed.
        applyGain()
        if let file, let track = current {
            let fresh = PlayWindow(track: track, file: file)
            if fresh != window { use(fresh, for: file, keepingPlace: true) }
        }
        if let lined = queued, queue.indices.contains(lined.index),
           PlayWindow(track: queue[lined.index], file: lined.file) != lined.window
        {
            rescheduleCurrent()
        }
        publishNowPlaying()
    }

    private func applyGain() {
        let gain = levelVolume ? VolumeLevel.gainDB(lufs: current?.loudnessLufs, peak: current?.peak) : 0
        levelGainDB = Float(gain)
        // Raised bands get the same amount taken off overall, so they cannot clip.
        eq.globalGain = min(max(Float(gain) + equaliser.headroom, -96), 24)
    }

    // MARK: - Concert mode

    /// A crowd's cheer at the end of a song, when concert mode is on.
    private func cheer(for seconds: Double) {
        guard concert.isOn, concert.crowd > 0, isPlaying else { return }
        crowd.cheer(for: seconds)
    }

    /// Let the crowd cheer now, to hear it. Only while concert mode is on and a song plays.
    public func previewCrowd() {
        cheer(for: 4)
    }

    private func applyConcert() {
        let chain = concert.chain
        concertBypass?.cancel()
        concertBypass = nil

        if chain.isActive {
            for unit in [stageEQ, delay, reverb] as [AVAudioUnitEffect] { unit.bypass = false }
            if loadedRoom != chain.room {
                reverb.loadFactoryPreset(Self.preset(for: chain.room))
                loadedRoom = chain.room
            }
        }
        reverb.wetDryMix = chain.roomMix
        delay.delayTime = chain.echoDelay
        delay.feedback = chain.echoFeedback
        delay.lowPassCutoff = chain.echoCutoff
        delay.wetDryMix = chain.echoMix
        // A band near or above half the sample rate cannot be built, so leave it out.
        let rate = Float(connectedFormat?.sampleRate ?? 44_100)
        for (band, gain) in zip(stageEQ.bands, chain.tone) {
            band.gain = gain
            band.bypass = band.frequency > rate * 0.45
        }
        stageEQ.globalGain = chain.headroom
        crowd.murmur = isPlaying ? chain.murmur : 0
        crowd.applause = isPlaying ? chain.applause : 0

        if !chain.isActive {
            // Let the room's tail die away before the units are taken out of the path.
            concertBypass = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled, let self else { return }
                for unit in [self.stageEQ, self.delay, self.reverb] as [AVAudioUnitEffect] {
                    unit.bypass = true
                }
            }
        }
    }

    private static func preset(for room: Venue.Room) -> AVAudioUnitReverbPreset {
        switch room {
        case .mediumRoom: .mediumRoom
        case .mediumHall: .mediumHall
        case .largeHall: .largeHall
        case .largeHall2: .largeHall2
        }
    }

    /// The crowd as an audio source. Made outside the player's actor, because
    /// the audio thread calls its render block.
    private nonisolated static func makeCrowdNode(_ synth: CrowdSynth, format: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { silence, _, frames, list in
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            guard buffers.count >= 2,
                  let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self)
            else {
                silence.pointee = true
                return noErr
            }
            synth.render(frames: Int(frames), left: left, right: right)
            return noErr
        }
    }

    // MARK: - Vocal isolation

    private func loadVocalUnitIfNeeded() {
        guard vocalUnit == nil, !vocalLoading else { return }
        vocalLoading = true
        VocalIsolatorAudioUnit.registerIfNeeded()
        AVAudioUnit.instantiate(with: VocalIsolatorAudioUnit.componentDescription, options: []) { [weak self] unit, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.vocalLoading = false
                guard let unit, self.vocalUnit == nil else { return }
                self.vocalUnit = unit
                self.vocalDSP = (unit.auAudioUnit as? VocalIsolatorAudioUnit)?.dsp
                self.vocalDSP?.update(self.vocalIsolation.chain)
                self.engine.attach(unit)
                if self.connectedFormat != nil, !self.vocalConnected, self.vocalIsolation.isOn || !self.isPlaying {
                    self.spliceVocalUnit()
                }
            }
        }
    }

    private func applyVocalIsolation() {
        vocalDSP?.update(vocalIsolation.chain)
        if vocalIsolation.isOn {
            if vocalUnit == nil {
                loadVocalUnitIfNeeded()
            } else if connectedFormat != nil, !vocalConnected {
                spliceVocalUnit()
            }
        }
    }

    private func spliceVocalUnit() {
        guard vocalUnit != nil, !vocalConnected, connectedFormat != nil else { return }
        let wasPlaying = isPlaying
        let frame = currentFrame()
        if let file {
            node.stop()
            engine.stop()
            connectedFormat = nil
            schedule(file, from: min(max(window.start, frame), max(window.start, window.end - 1)))
            if wasPlaying { startOutput() }
        } else {
            connectedFormat = nil
        }
        vocalDSP?.update(vocalIsolation.chain)
    }

    private func applyEqualiser() {
        for (band, gain) in zip(eq.bands, equaliser.applied) {
            band.gain = gain
        }
        applyGain()
    }

    private func rebuildOrder(startingAt start: Int) {
        var indices = Array(queue.indices)
        if shuffle {
            indices.removeAll { $0 == start }
            indices.shuffle()
            indices.insert(start, at: 0)
        }
        order = indices
    }

    private func reshuffle() {
        guard let i = currentIndex else { return }
        if shuffle {
            var rest = order.filter { $0 != i }
            rest.shuffle()
            order = [i] + rest
        } else {
            order = Array(queue.indices)
        }
        upcomingChanged()
    }

    /// What follows `index` when its song plays to the end.
    private func upcomingIndex(after index: Int) -> Int? {
        if repeatMode == .one { return index }
        return nextIndex(after: index, wrap: repeatMode == .all)
    }

    private func nextIndex(after index: Int, wrap: Bool) -> Int? {
        guard let at = order.firstIndex(of: index) else { return nil }
        if at + 1 < order.count { return order[at + 1] }
        return wrap ? order.first : nil
    }

    // MARK: - Engine

    private func url(of track: Track) -> URL {
        URL(fileURLWithPath: core.absolutePath(relPath: track.relPath))
    }

    private func start_(index: Int, autoplay: Bool) {
        guard queue.indices.contains(index) else { return }
        generation += 1
        queued = nil
        notGapless = nil
        if connectedFormat != nil { node.stop() }
        listened = 0
        lastTick = nil

        // An unreadable file is skipped rather than stalling the queue.
        var index = index
        var opened: AVAudioFile?
        for _ in 0..<queue.count {
            if let readable = try? AVAudioFile(forReading: url(of: queue[index])), readable.length > 0 {
                opened = readable
                break
            }
            guard let next = nextIndex(after: index, wrap: false) else { break }
            index = next
        }
        currentIndex = index
        guard let opened else {
            file = nil
            duration = 0
            position = 0
            trimOffset = 0
            isPlaying = false
            stopTicker()
            publishNowPlaying()
            return
        }

        file = opened
        window = PlayWindow(track: queue[index], file: opened)
        duration = window.seconds(at: opened.processingFormat.sampleRate)
        trimOffset = Double(window.start) / opened.processingFormat.sampleRate
        applyGain()
        schedule(opened, from: window.start)
        position = 0
        if autoplay {
            startOutput()
        } else {
            isPlaying = false
            stopTicker()
        }
        publishNowPlaying()
    }

    /// Formats differ between files, so the player is wired up for each new
    /// one. False when this machine has nowhere to play sound (no output
    /// device): the song is still loaded, it just cannot be heard.
    private func connect(for format: AVAudioFormat) -> Bool {
        guard engine.outputNode.outputFormat(forBus: 0).channelCount > 0 else {
            connectedFormat = nil
            return false
        }
        guard connectedFormat != format else { return true }
        // Every song's own format goes up to the bus; from there on the sound
        // is stereo at the song's sample rate.
        let stereo = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 2) ?? format
        if crowdNode == nil, let crowdFormat = AVAudioFormat(standardFormatWithSampleRate: CrowdSynth.sampleRate, channels: 2) {
            let made = Self.makeCrowdNode(crowd, format: crowdFormat)
            engine.attach(made)
            crowdNode = made
            self.crowdFormat = crowdFormat
        }
        for unit in [node, eq, songBus, bus, stageEQ, delay, reverb] as [AVAudioNode] { engine.disconnectNodeOutput(unit) }
        if let vocalUnit { engine.disconnectNodeOutput(vocalUnit) }
        engine.connect(node, to: eq, format: format)
        engine.connect(eq, to: songBus, format: format)
        if let vocalUnit {
            engine.connect(songBus, to: vocalUnit, format: stereo)
            engine.connect(vocalUnit, to: bus, format: stereo)
            vocalConnected = true
        } else {
            engine.connect(songBus, to: bus, format: stereo)
            vocalConnected = false
        }
        engine.connect(bus, to: stageEQ, format: stereo)
        engine.connect(stageEQ, to: delay, format: stereo)
        engine.connect(delay, to: reverb, format: stereo)
        engine.connect(reverb, to: engine.mainMixerNode, format: stereo)
        if let crowdNode, let crowdFormat {
            engine.disconnectNodeOutput(crowdNode)
            engine.connect(crowdNode, to: bus, format: crowdFormat)
        }
        connectedFormat = format
        vocalDSP?.setSampleRate(format.sampleRate)
        vocalDSP?.update(vocalIsolation.chain)
        applyVolume()
        applyConcert()
        return true
    }

    private func applyVolume() {
        guard connectedFormat != nil else { return }
        engine.mainMixerNode.outputVolume = min(max(volume, 0), 1)
    }

    /// Change the part of the current file that is played, staying where
    /// the listener is if that is still inside it.
    private func use(_ fresh: PlayWindow, for file: AVAudioFile, keepingPlace: Bool) {
        let frame = keepingPlace ? currentFrame() : fresh.start
        let wasPlaying = isPlaying
        window = fresh
        let rate = file.processingFormat.sampleRate
        duration = fresh.seconds(at: rate)
        trimOffset = Double(fresh.start) / rate
        schedule(file, from: min(max(frame, fresh.start), max(fresh.start, fresh.end - 1)))
        if wasPlaying { node.play() }
        updatePosition()
    }

    /// Throw away whatever is scheduled and schedule `file` from `frame`
    /// to the end of the part that is played.
    private func schedule(_ file: AVAudioFile, from frame: AVAudioFramePosition) {
        generation += 1
        queued = nil
        notGapless = nil
        segmentStart = frame
        restingFrame = frame
        baseSample = 0
        guard connect(for: file.processingFormat) else { return }
        node.stop()
        let remaining = window.end - frame
        guard remaining > 0 else { return }
        enqueue(file, from: frame, count: remaining)
    }

    /// Add a stretch of a file to the end of what the player will play.
    private func enqueue(_ file: AVAudioFile, from frame: AVAudioFramePosition, count: AVAudioFramePosition) {
        let token = generation
        node.scheduleSegment(
            file,
            startingFrame: frame,
            frameCount: AVAudioFrameCount(count),
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, token == self.generation else { return }
                self.trackFinished()
            }
        }
    }

    /// How long before the end of a song the next one is lined up.
    private static let gaplessLead: TimeInterval = 12

    /// Near the end of a song, schedule the next one right behind it so
    /// there is no silence between them.
    private func lineUpNextIfDue() {
        guard queued == nil, isPlaying, let file, let i = currentIndex,
              duration - position < Self.gaplessLead,
              let upcoming = upcomingIndex(after: i), upcoming != notGapless
        else { return }
        let track = queue[upcoming]
        // The player keeps one format while it runs; a song in another
        // format starts the ordinary way, after this one ends.
        guard let next = try? AVAudioFile(forReading: url(of: track)), next.length > 0,
              next.processingFormat.channelCount == file.processingFormat.channelCount,
              next.processingFormat.sampleRate == file.processingFormat.sampleRate
        else {
            notGapless = upcoming
            return
        }
        let part = PlayWindow(track: track, file: next)
        enqueue(next, from: part.start, count: part.end - part.start)
        queued = Queued(index: upcoming, trackID: track.id, file: next, window: part)
    }

    /// The plan for what plays next may have changed (queue edited, shuffle
    /// or repeat switched). If a different song is already lined up, take
    /// it back.
    private func upcomingChanged() {
        notGapless = nil
        guard let lined = queued, let i = currentIndex else { return }
        if upcomingIndex(after: i) == lined.index,
           queue.indices.contains(lined.index), queue[lined.index].id == lined.trackID
        {
            return
        }
        rescheduleCurrent()
    }

    /// Schedule the current song again from where it is, dropping whatever
    /// was lined up behind it.
    private func rescheduleCurrent() {
        guard let file else { return }
        let frame = min(max(window.start, currentFrame()), max(window.start, window.end - 1))
        let wasPlaying = isPlaying
        schedule(file, from: frame)
        if wasPlaying { node.play() }
    }

    private func trackFinished() {
        if let next = queued, file != nil {
            // The next song is already sounding; only the bookkeeping moves on.
            queued = nil
            gaplessHandovers += 1
            finishListening()
            baseSample += window.end - segmentStart
            cheer(for: 3.5)
            segmentStart = next.window.start
            restingFrame = next.window.start
            currentIndex = next.index
            file = next.file
            window = next.window
            let rate = next.file.processingFormat.sampleRate
            duration = next.window.seconds(at: rate)
            trimOffset = Double(next.window.start) / rate
            applyGain()
            updatePosition()
            publishNowPlaying()
            return
        }
        if repeatMode == .one, let i = currentIndex {
            finishListening()
            start_(index: i, autoplay: true)
        } else {
            advance(userInitiated: false)
        }
    }

    private func advance(userInitiated: Bool) {
        guard let i = currentIndex else { return }
        let keepPlaying = userInitiated ? isPlaying : true
        finishListening()
        if let next = nextIndex(after: i, wrap: repeatMode == .all) {
            if !userInitiated { cheer(for: 3.5) }
            start_(index: next, autoplay: keepPlaying)
        } else if userInitiated, let first = order.first {
            // Skipping past the end goes back to the top, paused.
            start_(index: first, autoplay: false)
        } else {
            generation += 1
            node.stop()
            isPlaying = false
            if let file { schedule(file, from: window.start) }
            stopTicker()
            updatePosition()
            publishNowPlaying()
        }
    }

    private func currentFrame() -> AVAudioFramePosition {
        guard isPlaying,
              let nodeTime = node.lastRenderTime,
              let playerTime = node.playerTime(forNodeTime: nodeTime)
        else { return restingFrame }
        return segmentStart + max(0, playerTime.sampleTime - baseSample)
    }

    private func updatePosition() {
        guard let file else {
            position = 0
            return
        }
        position = min(duration, max(0, Double(currentFrame() - window.start) / file.processingFormat.sampleRate))
    }

    // MARK: - Ticker and listening time

    private func startTicker() {
        stopTicker()
        lastTick = Date()
        ticker = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.accumulateListening()
                self?.updatePosition()
                self?.lineUpNextIfDue()
            }
        }
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
        lastTick = nil
    }

    private func accumulateListening() {
        let now = Date()
        if let last = lastTick, isPlaying || ticker != nil {
            listened += min(1, now.timeIntervalSince(last))
        }
        lastTick = isPlaying ? now : nil
    }

    /// Report the time spent on the current track to the library.
    private func finishListening() {
        accumulateListening()
        guard let track = current, listened >= 1 else {
            listened = 0
            return
        }
        let ms = Int64(listened * 1000)
        listened = 0
        let core = self.core
        let id = track.id
        Task.detached(priority: .utility) {
            try? core.recordPlay(trackId: id, msPlayed: ms)
        }
    }

    // MARK: - System integration

    private func activateSession() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
        try session.setActive(true)
        #endif
    }

    private func observeInterruptions() {
        #if os(iOS)
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            let info = note.userInfo
            let type = (info?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap { AVAudioSession.InterruptionType(rawValue: $0) }
            let options = (info?[AVAudioSessionInterruptionOptionKey] as? UInt).map { AVAudioSession.InterruptionOptions(rawValue: $0) }
            Task { @MainActor in
                guard let self else { return }
                switch type {
                case .began: self.pause()
                case .ended where options?.contains(.shouldResume) == true: self.resume()
                default: break
                }
            }
        }
        // Headphones unplugged: stop rather than blare from the speaker.
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                .flatMap { AVAudioSession.RouteChangeReason(rawValue: $0) }
            guard reason == .oldDeviceUnavailable else { return }
            Task { @MainActor in self?.pause() }
        }
        #endif
        // The output device changed (or its sample rate did); the engine
        // stops itself and has to be restarted.
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isPlaying else { return }
                let at = self.position
                self.isPlaying = false
                self.seek(to: at)
                self.resume()
            }
        }
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previous() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let time = event.positionTime
            Task { @MainActor in self?.seek(to: time) }
            return .success
        }
    }

    private func publishNowPlaying() {
        guard let track = current else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if let album = track.album { info[MPMediaItemPropertyAlbumTitle] = album }
        if let artwork = artwork(for: track) { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
        #endif
    }

    /// The song's picture for the lock screen and Control Centre.
    private func artwork(for track: Track) -> MPMediaItemArtwork? {
        if let cached = artworkCache, cached.id == track.id { return cached.artwork }
        guard let rel = track.artRelPath,
              let image = PlatformImage(contentsOfFile: core.absolutePath(relPath: rel))
        else { return nil }
        let artwork = Self.makeArtwork(image)
        artworkCache = (track.id, artwork)
        return artwork
    }

    /// Outside the main actor on purpose: the system asks for the picture
    /// on its own threads.
    private nonisolated static func makeArtwork(_ image: PlatformImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
}

/// The stretch of a file that is played, in frames: the whole file, or
/// less when the song has been trimmed.
struct PlayWindow: Equatable {
    var start: AVAudioFramePosition
    var end: AVAudioFramePosition

    init(start: AVAudioFramePosition, end: AVAudioFramePosition) {
        self.start = start
        self.end = end
    }

    init(track: Track, file: AVAudioFile) {
        self = PlayWindow.frames(
            startMs: track.trimStartMs, endMs: track.trimEndMs,
            length: file.length, rate: file.processingFormat.sampleRate
        )
    }

    /// A trim in milliseconds as frames of a file `length` frames long. A
    /// trim that would leave under half a second is ignored.
    static func frames(startMs: Int64?, endMs: Int64?, length: AVAudioFramePosition, rate: Double) -> PlayWindow {
        let whole = PlayWindow(start: 0, end: max(0, length))
        guard rate > 0, length > 0 else { return whole }
        let toFrame: (Int64) -> AVAudioFramePosition = { ms in
            min(max(AVAudioFramePosition((Double(ms) / 1000 * rate).rounded()), 0), length)
        }
        let start = startMs.map(toFrame) ?? 0
        let end = endMs.map(toFrame) ?? length
        guard Double(end - start) >= rate * 0.5 else { return whole }
        return PlayWindow(start: start, end: end)
    }

    func seconds(at rate: Double) -> TimeInterval {
        rate > 0 ? Double(end - start) / rate : 0
    }
}
