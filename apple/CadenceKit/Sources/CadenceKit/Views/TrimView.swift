import AVFoundation
import CoreBindings
import SwiftUI

/// Plays any part of a song's file, for hearing where a trim will land.
/// Separate from the main player, which only plays what is left after
/// trimming.
@MainActor
@Observable
final class TrimPreview {
    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private let node = AVAudioPlayerNode()
    @ObservationIgnored private var file: AVAudioFile?
    @ObservationIgnored private var timer: Timer?
    /// Counts plays, so the end of an earlier one is not taken for this one's.
    @ObservationIgnored private var turn = 0
    @ObservationIgnored private var startedAt: TimeInterval = 0
    private(set) var isPlaying = false
    /// Where in the file the preview is, in seconds.
    private(set) var time: TimeInterval = 0
    /// The length of the whole file, zero until one is loaded.
    private(set) var duration: TimeInterval = 0

    func load(_ url: URL) {
        guard file == nil, let opened = try? AVAudioFile(forReading: url) else { return }
        let format = opened.processingFormat
        guard format.sampleRate > 0, opened.length > 0 else { return }
        file = opened
        duration = Double(opened.length) / format.sampleRate
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
    }

    /// Play from `start`, stopping at `end` or where the file does.
    func play(from start: TimeInterval, until end: TimeInterval? = nil) {
        guard let file else { return }
        let rate = file.processingFormat.sampleRate
        let first = min(max(0, AVAudioFramePosition((start * rate).rounded())), file.length)
        let last = min(file.length, AVAudioFramePosition(((end ?? duration) * rate).rounded()))
        guard last > first else { return }
        turn += 1
        let mine = turn
        node.stop()
        do {
            #if os(iOS)
            try AVAudioSession.sharedInstance().setActive(true)
            #endif
            if !engine.isRunning { try engine.start() }
        } catch {
            isPlaying = false
            return
        }
        node.scheduleSegment(
            file, startingFrame: first, frameCount: AVAudioFrameCount(last - first), at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.turn == mine else { return }
                self.stop()
            }
        }
        node.play()
        startedAt = Double(first) / rate
        time = startedAt
        isPlaying = true
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    func stop() {
        turn += 1
        node.stop()
        isPlaying = false
        timer?.invalidate()
        timer = nil
    }

    /// Stop and let go of the sound output.
    func close() {
        stop()
        engine.stop()
    }

    private func tick() {
        guard isPlaying, let rendered = node.lastRenderTime, let played = node.playerTime(forNodeTime: rendered),
              played.sampleRate > 0
        else { return }
        time = min(duration, startedAt + max(0, Double(played.sampleTime) / played.sampleRate))
    }
}

/// Cut off an intro or an ending: drag the two ends in over the song's
/// outline. Nothing is removed from the file; Cadence just plays less of it.
struct TrimSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let track: Track

    @State private var preview = TrimPreview()
    @State private var bars: [Float]?
    @State private var start: TimeInterval = 0
    @State private var end: TimeInterval = 0
    @State private var length: TimeInterval = 0
    @State private var resumeAfter = false
    @State private var looking = false
    @State private var lookupNote: String?

    /// The shortest stretch a trim may leave, in seconds.
    static let shortest: TimeInterval = 1
    /// How much is played to check an end.
    private static let audition: TimeInterval = 5

    private var isTrimmed: Bool { start > 0.05 || end < length - 0.05 }
    private var videoID: String? { TrimSuggestion.videoID(from: track.sourceUrl) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(track.title)
                            .font(Theme.display(.title3))
                            .lineLimit(2)
                        Text("Drag the ends in to cut off an intro or an ending. The file is not changed, so you can undo this any time.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    TrimBar(
                        bars: bars, length: length, start: $start, end: $end,
                        playhead: preview.isPlaying ? preview.time : nil,
                        onRelease: released
                    )
                    .frame(height: 104)

                    HStack(alignment: .top) {
                        edge("Starts at", time: start, label: "start") { nudge(.start, by: $0) }
                        Spacer(minLength: 12)
                        edge("Ends at", time: end, label: "end", alignment: .trailing) { nudge(.end, by: $0) }
                    }

                    FlowLayout(spacing: 10) {
                        Button("Play the start", systemImage: "play.fill") {
                            preview.play(from: start, until: min(end, start + Self.audition))
                        }
                        Button("Play the ending", systemImage: "play.fill") {
                            preview.play(from: max(start, end - Self.audition), until: end)
                        }
                        if preview.isPlaying {
                            Button("Stop", systemImage: "stop.fill") { preview.stop() }
                        }
                    }
                    .buttonStyle(.bordered)
                    .animation(.snappy, value: preview.isPlaying)

                    Text(summary)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())

                    if videoID != nil {
                        VStack(alignment: .leading, spacing: 6) {
                            Button {
                                Task { await lookUp() }
                            } label: {
                                Label(looking ? "Looking…" : "Find the intro and ending for me", systemImage: "wand.and.stars")
                            }
                            .disabled(looking)
                            Text(lookupNote ?? "Asks SponsorBlock, a community list of the parts of videos that are not music. A few kilobytes.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(20)
                .frame(maxWidth: 640, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Trim")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem {
                    Button("Reset") {
                        withAnimation(.spring(duration: 0.35)) {
                            start = 0
                            end = length
                        }
                    }
                    .disabled(!isTrimmed)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(length <= 0)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 500)
        #endif
        .sensoryFeedback(.selection, trigger: Int(start * 2))
        .sensoryFeedback(.selection, trigger: Int(end * 2))
        .task { await prepare() }
        .onDisappear {
            preview.close()
            if resumeAfter { model.player.resume() }
        }
    }

    private var summary: String {
        let playing = Format.duration(seconds: max(0, end - start))
        let whole = Format.duration(seconds: length)
        return isTrimmed ? "Plays \(playing) of \(whole)" : "Plays all \(whole)"
    }

    /// One end's time, with buttons that move it half a second.
    private func edge(
        _ title: String, time: TimeInterval, label: String, alignment: HorizontalAlignment = .leading,
        move: @escaping (TimeInterval) -> Void
    ) -> some View {
        VStack(alignment: alignment, spacing: 6) {
            Text(title)
                .font(.footnote)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button {
                    move(-0.5)
                } label: {
                    Image(systemName: "minus").frame(width: 22, height: 22)
                }
                .accessibilityLabel("Move the \(label) half a second earlier")
                Text(Format.preciseDuration(seconds: time))
                    .font(.title3.monospacedDigit().weight(.semibold))
                    .contentTransition(.numericText())
                    .frame(minWidth: 74)
                Button {
                    move(0.5)
                } label: {
                    Image(systemName: "plus").frame(width: 22, height: 22)
                }
                .accessibilityLabel("Move the \(label) half a second later")
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
        }
    }

    // MARK: Actions

    private func prepare() async {
        let player = model.player
        resumeAfter = player.isPlaying
        player.pause()
        let url = URL(fileURLWithPath: model.core.absolutePath(relPath: track.relPath))
        preview.load(url)
        length = preview.duration > 0 ? preview.duration : track.durationSeconds
        start = min(TimeInterval(track.trimStartMs ?? 0) / 1000, length)
        end = track.trimEndMs.map { min(TimeInterval($0) / 1000, length) } ?? length
        if end - start < Self.shortest {
            start = 0
            end = length
        }
        bars = await model.fullWaveform(for: track)
    }

    private func nudge(_ which: TrimBar.Handle, by amount: TimeInterval) {
        switch which {
        case .start: start = max(0, min(start + amount, end - Self.shortest))
        case .end: end = max(min(length, end + amount), start + Self.shortest)
        }
        released(.handle(which))
    }

    /// After an end is moved, play what the song now starts or finishes
    /// with; a touch anywhere else plays from there.
    private func released(_ what: TrimBar.Release) {
        switch what {
        case .handle(.start): preview.play(from: start, until: min(end, start + Self.audition))
        case .handle(.end): preview.play(from: max(start, end - 3), until: end)
        case .scrub(let time): preview.play(from: time)
        }
    }

    private func lookUp() async {
        guard let videoID else { return }
        looking = true
        defer { looking = false }
        do {
            guard let marks = try await TrimSuggestion.find(videoID: videoID, duration: length) else {
                lookupNote = "Nobody has marked this video yet. Drag the ends yourself."
                return
            }
            withAnimation(.spring(duration: 0.4)) {
                if let found = marks.start { start = max(0, min(found, length - Self.shortest)) }
                if let found = marks.end { end = max(min(found, length), start + Self.shortest) }
            }
            lookupNote = "Found. Listen to both ends, then save."
            released(.handle(.start))
        } catch {
            lookupNote = "SponsorBlock could not be reached. Check the connection and try again."
        }
    }

    private func save() {
        let from = start > 0.05 ? start : nil
        let to = end < length - 0.05 ? end : nil
        // Nothing was cut and nothing had been: there is nothing to save.
        if from == nil, to == nil, !track.isTrimmed {
            dismiss()
            return
        }
        if model.setTrim(track, start: from, end: to) { dismiss() }
    }
}

/// The song's outline with a handle at each end of the part that is kept.
struct TrimBar: View {
    enum Handle { case start, end }
    enum Release {
        case handle(Handle)
        case scrub(TimeInterval)
    }

    let bars: [Float]?
    let length: TimeInterval
    @Binding var start: TimeInterval
    @Binding var end: TimeInterval
    /// Where the preview is playing, if it is.
    var playhead: TimeInterval?
    var onRelease: (Release) -> Void = { _ in }

    private enum Grab {
        case handle(Handle)
        case scrub
    }

    @State private var grab: Grab?
    @State private var scrubTime: TimeInterval?
    private let inset: CGFloat = 14

    var body: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width - inset * 2)
            let x: (TimeInterval) -> CGFloat = { time in
                inset + (length > 0 ? CGFloat(time / length) : 0) * width
            }
            ZStack(alignment: .topLeading) {
                Canvas { canvas, size in
                    draw(&canvas, size: size, width: width)
                }
                handle(.start).position(x: x(start), y: proxy.size.height / 2)
                handle(.end).position(x: x(end), y: proxy.size.height / 2)
                if let now = scrubTime ?? playhead {
                    Capsule()
                        .fill(Color.primary)
                        .frame(width: 2, height: proxy.size.height - 8)
                        .position(x: x(min(max(now, 0), length)), y: proxy.size.height / 2)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let time = Self.time(at: value.location.x - inset, width: width, length: length)
                        if grab == nil {
                            grab = Self.hold(at: value.startLocation.x, startX: x(start), endX: x(end))
                        }
                        switch grab {
                        case .handle(.start): start = min(max(0, time), end - TrimSheet.shortest)
                        case .handle(.end): end = max(min(length, time), start + TrimSheet.shortest)
                        case .scrub, nil: scrubTime = time
                        }
                    }
                    .onEnded { _ in
                        switch grab {
                        case .handle(let which): onRelease(.handle(which))
                        case .scrub, nil: if let scrubTime { onRelease(.scrub(scrubTime)) }
                        }
                        grab = nil
                        scrubTime = nil
                    }
            )
        }
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityRepresentation {
            Slider(value: $start, in: 0...max(TrimSheet.shortest, end - TrimSheet.shortest), step: 0.5) { Text("Start") }
            Slider(value: $end, in: min(length, start + TrimSheet.shortest)...max(length, start + TrimSheet.shortest), step: 0.5) { Text("End") }
        }
    }

    /// The time under a point `x` along a bar `width` wide.
    static func time(at x: CGFloat, width: CGFloat, length: TimeInterval) -> TimeInterval {
        guard width > 0, length > 0 else { return 0 }
        return min(max(Double(x / width), 0), 1) * length
    }

    /// What a touch at `x` takes hold of: the nearer end if it is within
    /// reach, otherwise the playhead.
    private static func hold(at x: CGFloat, startX: CGFloat, endX: CGFloat) -> Grab {
        switch nearestHandle(to: x, startX: startX, endX: endX) {
        case .some(let which): .handle(which)
        case .none: .scrub
        }
    }

    static func nearestHandle(to x: CGFloat, startX: CGFloat, endX: CGFloat, reach: CGFloat = 26) -> Handle? {
        let toStart = abs(x - startX), toEnd = abs(x - endX)
        guard min(toStart, toEnd) <= reach else { return nil }
        // Where the two meet, a touch outside the kept part takes the end on that side.
        if toStart == toEnd { return x <= startX ? .start : .end }
        return toStart < toEnd ? .start : .end
    }

    private func handle(_ which: Handle) -> some View {
        let held: Bool = if case .handle(let grabbed) = grab { grabbed == which } else { false }
        return Capsule()
            .fill(Theme.accent)
            .frame(width: held ? 8 : 6)
            .padding(.vertical, 4)
            .overlay {
                Capsule().fill(Theme.onAccent).frame(width: 2, height: 18)
            }
            .shadow(color: .black.opacity(0.2), radius: 3, y: 1)
            .animation(.spring(duration: 0.2), value: held)
            .allowsHitTesting(false)
    }

    private func draw(_ canvas: inout GraphicsContext, size: CGSize, width: CGFloat) {
        let barWidth: CGFloat = 3
        let gap: CGFloat = 2
        let count = max(1, Int((width + gap) / (barWidth + gap)))
        let step = (width + gap) / CGFloat(count)
        let from = length > 0 ? start / length : 0
        let to = length > 0 ? end / length : 1
        for i in 0..<count {
            let level = CGFloat(WaveformScrubber.level(at: i, of: count, in: bars))
            let barHeight = max(barWidth, (size.height - 28) * level)
            let rect = CGRect(
                x: inset + CGFloat(i) * step, y: (size.height - barHeight) / 2,
                width: barWidth, height: barHeight
            )
            let middle = (Double(i) + 0.5) / Double(count)
            let kept = middle >= from && middle <= to
            canvas.fill(
                Path(roundedRect: rect, cornerRadius: barWidth / 2),
                with: .color(kept ? Theme.accent : Color.primary.opacity(0.22))
            )
        }
    }
}
