import AVFoundation
import CoreBindings
import Foundation
import MediaPlayer
import Observation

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
/// library stores (Opus in CAF, AAC, ALAC, FLAC, WAV) and gives us a place
/// to add an equaliser and crossfades later.
@MainActor
@Observable
public final class PlayerEngine {
    // MARK: Observable state

    public private(set) var queue: [Track] = []
    public private(set) var currentIndex: Int?
    public private(set) var isPlaying = false
    public private(set) var position: TimeInterval = 0
    public private(set) var duration: TimeInterval = 0
    public var shuffle = false { didSet { if shuffle != oldValue { reshuffle() } } }
    public var repeatMode: RepeatMode = .off
    /// Fires when the timer set by `sleep(after:)` runs out.
    public private(set) var sleepDeadline: Date?
    /// Play every song at a similar loudness, using its measurement.
    public var levelVolume = true { didSet { if levelVolume != oldValue { applyGain() } } }
    /// The gain applied to the current song, in decibels.
    public private(set) var levelGainDB: Float = 0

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
    /// Volume levelling: a gain stage between the player and the output.
    private let leveller = AVAudioUnitEQ(numberOfBands: 0)
    private var file: AVAudioFile?
    /// Frame of `file` at which the currently scheduled segment starts.
    private var segmentStart: AVAudioFramePosition = 0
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
        engine.attach(leveller)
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
    }

    /// Add to the end of the queue.
    public func playLater(_ track: Track) {
        guard currentIndex != nil else { return play([track]) }
        queue.append(track)
        order.append(queue.count - 1)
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
        do {
            try activateSession()
            if !engine.isRunning { try engine.start() }
            node.play()
            isPlaying = true
            startTicker()
            publishNowPlaying()
        } catch {
            isPlaying = false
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
        let target = AVAudioFramePosition(max(0, min(seconds, duration)) * rate)
        let wasPlaying = isPlaying
        schedule(file, from: min(target, max(0, file.length - 1)))
        if wasPlaying { node.play() }
        updatePosition()
        publishNowPlaying()
    }

    public func stop() {
        finishListening()
        generation += 1
        node.stop()
        engine.stop()
        file = nil
        queue = []
        order = []
        currentIndex = nil
        isPlaying = false
        position = 0
        duration = 0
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
        let wasCurrent = removed == currentIndex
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
        } else if let i = currentIndex {
            currentIndex = shift(i)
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
        // The current song may just have been measured.
        applyGain()
        publishNowPlaying()
    }

    private func applyGain() {
        let gain = levelVolume ? VolumeLevel.gainDB(lufs: current?.loudnessLufs, peak: current?.peak) : 0
        levelGainDB = Float(gain)
        leveller.globalGain = Float(gain)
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
    }

    private func nextIndex(after index: Int, wrap: Bool) -> Int? {
        guard let at = order.firstIndex(of: index) else { return nil }
        if at + 1 < order.count { return order[at + 1] }
        return wrap ? order.first : nil
    }

    // MARK: - Engine

    private func start_(index: Int, autoplay: Bool) {
        guard queue.indices.contains(index) else { return }
        currentIndex = index
        let track = queue[index]
        listened = 0
        lastTick = nil

        let url = URL(fileURLWithPath: core.absolutePath(relPath: track.relPath))
        do {
            let opened = try AVAudioFile(forReading: url)
            file = opened
            duration = Double(opened.length) / opened.processingFormat.sampleRate

            // Formats differ between files, so reconnect for each one.
            generation += 1
            node.stop()
            engine.disconnectNodeOutput(node)
            engine.disconnectNodeOutput(leveller)
            engine.connect(node, to: leveller, format: opened.processingFormat)
            engine.connect(leveller, to: engine.mainMixerNode, format: opened.processingFormat)
            applyGain()
            schedule(opened, from: 0)

            if autoplay {
                try activateSession()
                if !engine.isRunning { try engine.start() }
                node.play()
                isPlaying = true
                startTicker()
            } else {
                isPlaying = false
            }
            position = 0
            publishNowPlaying()
        } catch {
            // Unreadable file: skip it rather than stall the queue.
            file = nil
            duration = 0
            if let next = nextIndex(after: index, wrap: false) {
                start_(index: next, autoplay: autoplay)
            } else {
                isPlaying = false
                stopTicker()
            }
        }
    }

    /// Throw away whatever is scheduled and schedule `file` from `frame` to its end.
    private func schedule(_ file: AVAudioFile, from frame: AVAudioFramePosition) {
        generation += 1
        let token = generation
        node.stop()
        segmentStart = frame
        restingFrame = frame
        let remaining = file.length - frame
        guard remaining > 0 else { return }
        node.scheduleSegment(
            file,
            startingFrame: frame,
            frameCount: AVAudioFrameCount(remaining),
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, token == self.generation else { return }
                self.trackFinished()
            }
        }
    }

    private func trackFinished() {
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
            start_(index: next, autoplay: keepPlaying)
        } else if userInitiated, let first = order.first {
            // Skipping past the end goes back to the top, paused.
            start_(index: first, autoplay: false)
        } else {
            generation += 1
            node.stop()
            isPlaying = false
            restingFrame = 0
            segmentStart = 0
            if let file { schedule(file, from: 0) }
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
        return segmentStart + max(0, playerTime.sampleTime)
    }

    private func updatePosition() {
        guard let file else {
            position = 0
            return
        }
        position = min(duration, Double(currentFrame()) / file.processingFormat.sampleRate)
    }

    // MARK: - Ticker and listening time

    private func startTicker() {
        stopTicker()
        lastTick = Date()
        ticker = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.accumulateListening()
                self?.updatePosition()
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
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
        #endif
    }
}
