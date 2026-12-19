import CoreBindings
import SwiftUI

#if os(iOS)
import AVKit
#endif

extension View {
    /// Marks the view the full-screen player grows out of (iPhone).
    @ViewBuilder
    func nowPlayingSource(_ namespace: Namespace.ID?) -> some View {
        #if os(iOS)
        if let namespace {
            matchedTransitionSource(id: "now-playing", in: namespace)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

/// The compact player above the tab bar on iPhone. Tap it to open the
/// player, swipe it sideways to change song.
struct MiniPlayerView: View {
    @Environment(AppModel.self) private var model
    var namespace: Namespace.ID?
    @State private var drag: CGFloat = 0

    var body: some View {
        let player = model.player
        HStack(spacing: 12) {
            if let track = player.current {
                Button {
                    model.showingNowPlaying = true
                } label: {
                    HStack(spacing: 10) {
                        ArtworkView(track: track, model: model, cornerRadius: 7)
                            .frame(width: 34, height: 34)
                            .nowPlayingSource(namespace)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(track.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text(track.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Now playing: \(track.title) by \(track.artist)")
                .accessibilityHint("Opens the player")
            } else {
                Label("Nothing playing", systemImage: "music.note")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }

            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(PressableStyle(scale: 0.85))
            .disabled(player.current == nil)
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

            Button {
                player.next()
            } label: {
                Image(systemName: "forward.fill")
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableStyle(scale: 0.85))
            .disabled(player.current == nil)
            .accessibilityLabel("Next")
        }
        .padding(.horizontal, 12)
        .offset(x: drag)
        .gesture(
            DragGesture(minimumDistance: 18)
                .onChanged { drag = $0.translation.width * 0.3 }
                .onEnded { value in
                    if value.translation.width < -60 {
                        player.next()
                    } else if value.translation.width > 60 {
                        player.previous()
                    }
                    withAnimation(.spring(duration: 0.35, bounce: 0.3)) { drag = 0 }
                }
        )
        .sensoryFeedback(.impact(weight: .light), trigger: player.isPlaying)
        .sensoryFeedback(.selection, trigger: player.current?.id)
    }
}

#if os(macOS)
/// The player along the bottom of the Mac window: the song, the transport,
/// its outline to scrub on, and the volume.
struct DeckView: View {
    @Environment(AppModel.self) private var model
    @State private var bars: [Float]?
    @State private var scrubTime: TimeInterval?

    var body: some View {
        let player = model.player
        // The volume gives way first when the window is narrow.
        ViewThatFits(in: .horizontal) {
            row(showingVolume: true)
            row(showingVolume: false)
        }
        .padding(.horizontal, 16)
        .frame(height: 58)
        .task(id: player.current?.outlineKey) {
            bars = nil
            if let track = player.current { bars = await model.waveform(for: track) }
        }
    }

    private func row(showingVolume: Bool) -> some View {
        let player = model.player
        return HStack(spacing: 14) {
            Button {
                model.showingNowPlaying = true
            } label: {
                HStack(spacing: 10) {
                    if let track = player.current {
                        ArtworkView(track: track, model: model, cornerRadius: 7)
                            .frame(width: 38, height: 38)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(track.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                            Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    } else {
                        Label("Nothing playing", systemImage: "music.note")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: 190, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(player.current == nil)
            .help("Open the player")

            HStack(spacing: 4) {
                deckButton("backward.fill", label: "Previous") { player.previous() }
                deckButton(player.isPlaying ? "pause.fill" : "play.fill", label: player.isPlaying ? "Pause" : "Play", size: .title2) {
                    player.togglePlayPause()
                }
                deckButton("forward.fill", label: "Next") { player.next() }
            }
            .disabled(player.current == nil)

            Text(Format.duration(seconds: scrubTime ?? player.position))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 38, alignment: .trailing)
            WaveformScrubber(
                bars: bars,
                duration: player.duration,
                isPlaying: player.isPlaying,
                position: { player.livePosition() },
                onSeek: { player.seek(to: $0) },
                tint: .primary,
                height: 26,
                onScrub: { scrubTime = $0 }
            )
            .frame(minWidth: 130, idealWidth: 130, maxWidth: .infinity)
            .disabled(player.current == nil)
            Text(Format.duration(seconds: player.duration))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 38, alignment: .leading)

            if showingVolume {
                HStack(spacing: 6) {
                    Image(systemName: player.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 18)
                    Slider(
                        value: Binding(get: { Double(player.volume) }, set: { model.setVolume(Float($0)) }),
                        in: 0...1
                    )
                    .controlSize(.small)
                    .frame(width: 76)
                    .accessibilityLabel("Volume")
                }
            }
        }
    }

    private func deckButton(
        _ symbol: String, label: String, size: Font = .body, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(size)
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(PressableStyle(scale: 0.85))
        .accessibilityLabel(label)
        .help(label)
    }
}
#endif

#if os(iOS)
/// The system's AirPlay and Bluetooth output picker.
private struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = UIColor(Theme.teal)
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}
#endif

/// The full-screen player. The artwork's colours fill the background; the
/// song's outline is the scrubber.
struct NowPlayingView: View {
    enum Pane: String {
        case artwork, lyrics, queue
    }

    @Environment(AppModel.self) private var model

    @State private var pane: Pane
    @State private var showingEqualiser: Bool
    @State private var showingConcert: Bool
    @State private var showingVocalIsolation = false
    @State private var trimming: Track?
    @State private var bars: [Float]?
    @State private var scrubTime: TimeInterval?
    @State private var swipe: CGFloat = 0
    @State private var hearts = 0

    init(pane: Pane = .artwork, showingEqualiser: Bool = false, showingConcert: Bool = false) {
        _pane = State(initialValue: pane)
        _showingEqualiser = State(initialValue: showingEqualiser)
        _showingConcert = State(initialValue: showingConcert)
    }

    var body: some View {
        let player = model.player
        ZStack {
            ArtBackdrop(track: player.current, model: model)
                .ignoresSafeArea()
                #if os(macOS)
                // The player covers the title bar, so its background moves the window.
                .gesture(WindowDragGesture())
                #endif
            ConcertLights(isOn: player.concert.isOn)
                .ignoresSafeArea()
            if let track = player.current {
                GeometryReader { proxy in
                    // A wide window (Mac) puts the controls beside the
                    // artwork; a tall screen (iPhone) stacks them under it.
                    if proxy.size.width >= 820 {
                        wide(track)
                    } else {
                        tall(track)
                    }
                }
            } else {
                VStack(spacing: 16) {
                    ContentUnavailableView(
                        "Nothing playing", systemImage: "music.note",
                        description: Text("Pick a song and it shows up here.")
                    )
                    Button("Close") { close() }
                        .onArtButtonStyle()
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .animation(.spring(duration: 0.4), value: pane)
        .task(id: player.current?.outlineKey) {
            bars = nil
            if let track = player.current { bars = await model.waveform(for: track) }
        }
        .sheet(isPresented: $showingEqualiser) {
            EqualiserView().environment(model)
        }
        .sheet(isPresented: $showingConcert) {
            ConcertView().environment(model)
        }
        .sheet(isPresented: $showingVocalIsolation) {
            VocalIsolationView().environment(model)
        }
        .sheet(item: $trimming) { track in
            TrimSheet(track: track).environment(model)
        }
        .onAppear {
            if DemoMode.screen == "trim", trimming == nil { trimming = player.current }
        }
        #if os(iOS)
        // On the Mac the window's own confirmations show above the player.
        .toasts(model)
        #endif
    }

    private func close() {
        model.showingNowPlaying = false
    }

    private func tall(_ track: Track) -> some View {
        VStack(spacing: 18) {
            topBar(track)
            stage(track)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            titleRow(track)
            scrubber(track)
            transport
            paneBar
        }
        .padding(.horizontal, 26)
        .padding(.bottom, 18)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func wide(_ track: Track) -> some View {
        VStack(spacing: 0) {
            topBar(track)
            HStack(spacing: 56) {
                stage(track)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                VStack(spacing: 24) {
                    titleRow(track)
                    scrubber(track)
                    transport
                    paneBar
                }
                .frame(width: 440)
            }
            .padding(.vertical, 28)
        }
        .padding(.horizontal, 40)
        .padding(.bottom, 12)
        .frame(maxWidth: 1180)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Top

    private func topBar(_ track: Track) -> some View {
        let player = model.player
        return HStack(spacing: 10) {
            Button {
                close()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.headline)
                    .frame(width: 38, height: 38)
                    .onArtDisc()
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close player")
            Spacer()
            #if os(iOS)
            RoutePicker()
                .frame(width: 44, height: 44)
                .accessibilityLabel("Play on another device")
            #endif
            Menu {
                Menu("Sleep Timer", systemImage: player.sleepDeadline == nil ? "moon" : "moon.fill") {
                    Button("15 minutes") { player.sleep(after: 15 * 60) }
                    Button("30 minutes") { player.sleep(after: 30 * 60) }
                    Button("1 hour") { player.sleep(after: 60 * 60) }
                    if player.sleepDeadline != nil {
                        Divider()
                        Button("Turn off timer", role: .destructive) { player.sleep(after: nil) }
                    }
                }
                Button("Equaliser", systemImage: "slider.vertical.3") { showingEqualiser = true }
                Button(
                    player.vocalIsolation.isOn ? "Turn Off Vocals Only" : "Turn On Vocals Only",
                    systemImage: player.vocalIsolation.isOn ? "person.wave.2.fill" : "person.wave.2"
                ) { model.toggleVocalIsolation() }
                Button("Vocal Isolation Settings…", systemImage: "slider.horizontal.3") {
                    showingVocalIsolation = true
                }
                Button(
                    player.concert.isOn ? "Turn Off Concert Mode" : "Turn On Concert Mode",
                    systemImage: "music.mic"
                ) { model.toggleConcert() }
                Divider()
                TrackMenu(track: track, onTrim: { trimming = track })
            } label: {
                Image(systemName: "ellipsis")
                    .font(.headline)
                    .frame(width: 38, height: 38)
                    .onArtDisc()
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More")
        }
        .padding(.top, 12)
    }

    // MARK: Stage

    @ViewBuilder
    private func stage(_ track: Track) -> some View {
        switch pane {
        case .artwork:
            artwork(track)
                .transition(.scale(scale: 0.9).combined(with: .opacity))
        case .lyrics:
            LyricsPane(track: track)
                .transition(.opacity)
        case .queue:
            QueueView()
                .transition(.opacity)
        }
    }

    /// The artwork: swipe sideways to change song, double-tap to favourite.
    private func artwork(_ track: Track) -> some View {
        let player = model.player
        return ArtworkView(track: track, model: model, cornerRadius: 20)
            .shadow(color: .black.opacity(0.35), radius: 28, y: 14)
            .scaleEffect(player.isPlaying ? 1 : 0.86)
            .animation(.spring(duration: 0.5, bounce: 0.3), value: player.isPlaying)
            .overlay { HeartBurst(trigger: hearts) }
            .offset(x: swipe)
            .rotationEffect(.degrees(Double(swipe) / 30))
            .frame(maxWidth: 520)
            .gesture(
                DragGesture(minimumDistance: 14)
                    .onChanged { swipe = $0.translation.width }
                    .onEnded { value in
                        if value.translation.width < -90 {
                            player.next()
                        } else if value.translation.width > 90 {
                            player.previous()
                        }
                        withAnimation(.spring(duration: 0.45, bounce: 0.3)) { swipe = 0 }
                    }
            )
            .onTapGesture(count: 2) {
                if !track.favourite { model.toggleFavourite(track) }
                hearts += 1
            }
            .sensoryFeedback(.success, trigger: hearts)
            .accessibilityElement()
            .accessibilityLabel("Artwork")
            .accessibilityHint("Swipe sideways to change song, double-tap to favourite")
            .accessibilityAction(named: "Next song") { player.next() }
            .accessibilityAction(named: "Previous song") { player.previous() }
    }

    // MARK: Title

    private func titleRow(_ track: Track) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(track.title)
                    .font(Theme.display(.title2))
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                Text(track.artist)
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button {
                model.toggleFavourite(track)
            } label: {
                Image(systemName: track.favourite ? "heart.fill" : "heart")
                    .font(.title2)
                    .foregroundStyle(track.favourite ? Theme.pulse : .white)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .symbolEffect(.bounce, value: track.favourite)
            }
            .buttonStyle(PressableStyle(scale: 0.8))
            .sensoryFeedback(.success, trigger: track.favourite)
            .accessibilityLabel(track.favourite ? "Remove favourite" : "Favourite")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Scrubber

    private func scrubber(_ track: Track) -> some View {
        let player = model.player
        let shown = scrubTime ?? player.position
        return VStack(spacing: 6) {
            WaveformScrubber(
                bars: bars,
                duration: player.duration,
                isPlaying: player.isPlaying,
                position: { player.livePosition() },
                onSeek: { player.seek(to: $0) },
                onScrub: { scrubTime = $0 }
            )
            HStack {
                Text(Format.duration(seconds: shown))
                Spacer()
                Text(Format.qualityShort(of: track))
                Spacer()
                Text("-" + Format.duration(seconds: max(0, player.duration - shown)))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(scrubTime == nil ? 0.6 : 1))
        }
    }

    // MARK: Transport

    private var transport: some View {
        let player = model.player
        return VStack(spacing: 14) {
            HStack(spacing: 30) {
                Button {
                    player.previous()
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 30))
                        .frame(width: 64, height: 64)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Previous")

                Button {
                    player.togglePlayPause()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 34, weight: .bold))
                        .frame(width: 84, height: 84)
                        .contentTransition(.symbolEffect(.replace))
                        .onArtDisc()
                }
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                .keyboardShortcut(.space, modifiers: [])

                Button {
                    player.next()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 30))
                        .frame(width: 64, height: 64)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Next")
            }
            .buttonStyle(PressableStyle(scale: 0.88))
            .sensoryFeedback(.impact, trigger: player.isPlaying)
            .sensoryFeedback(.selection, trigger: player.current?.id)

            #if os(macOS)
            HStack(spacing: 10) {
                Image(systemName: "speaker.fill")
                Slider(
                    value: Binding(get: { Double(player.volume) }, set: { model.setVolume(Float($0)) }),
                    in: 0...1
                )
                .tint(.white)
                .accessibilityLabel("Volume")
                Image(systemName: "speaker.wave.3.fill")
            }
            .font(.caption)
            .foregroundStyle(.white.opacity(0.7))
            .frame(maxWidth: 300)
            #endif
        }
    }

    // MARK: Panes

    private var paneBar: some View {
        @Bindable var player = model.player
        return GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                chip("shuffle", label: "Shuffle", isOn: player.shuffle) { player.shuffle.toggle() }
                chip(
                    player.repeatMode == .one ? "repeat.1" : "repeat",
                    label: "Repeat", isOn: player.repeatMode != .off
                ) { player.repeatMode = player.repeatMode.next }
                chip("slider.vertical.3", label: "Equaliser", isOn: player.equaliser.isOn) {
                    showingEqualiser = true
                }
                #if os(macOS)
                chip(
                    player.vocalIsolation.isOn ? "person.wave.2.fill" : "person.wave.2",
                    label: "Vocals only",
                    isOn: player.vocalIsolation.isOn
                ) {
                    model.toggleVocalIsolation()
                }
                .contextMenu {
                    ForEach(VocalIsolationPreset.allCases) { preset in
                        Button(preset.name, systemImage: preset.symbol) {
                            model.setVocalIsolation(VocalIsolation(isOn: true, preset: preset))
                        }
                    }
                    Divider()
                    Button("Vocal Isolation Settings…", systemImage: "slider.horizontal.3") {
                        showingVocalIsolation = true
                    }
                }
                #endif
                chip("music.mic", label: "Concert mode", isOn: player.concert.isOn) {
                    model.toggleConcert()
                }
                .contextMenu {
                    ForEach(Venue.allCases) { venue in
                        Button(venue.name, systemImage: venue.symbol) {
                            var next = player.concert
                            next.isOn = true
                            next.venue = venue
                            model.setConcert(next)
                        }
                    }
                    Divider()
                    Button("Concert Settings…", systemImage: "slider.horizontal.3") { showingConcert = true }
                }
                chip("quote.bubble", label: "Lyrics", isOn: pane == .lyrics) {
                    pane = pane == .lyrics ? .artwork : .lyrics
                }
                chip("list.bullet", label: "Playing next", isOn: pane == .queue) {
                    pane = pane == .queue ? .artwork : .queue
                }
            }
            // Six round buttons are as wide as a phone allows at the larger size.
            #if os(iOS)
            .controlSize(.regular)
            #else
            .controlSize(.large)
            #endif
        }
        .sensoryFeedback(.selection, trigger: pane)
        .sensoryFeedback(.selection, trigger: player.shuffle)
        .sensoryFeedback(.selection, trigger: player.repeatMode)
        .sensoryFeedback(.selection, trigger: player.concert.isOn)
        .sensoryFeedback(.selection, trigger: player.vocalIsolation.isOn)
    }

    /// A round control that is filled while its feature is on.
    @ViewBuilder
    private func chip(_ symbol: String, label: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        let icon = Image(systemName: symbol)
            .frame(width: 24, height: 24)
            .contentTransition(.symbolEffect(.replace))
        if isOn {
            Button(action: action) { icon }
                .onArtButtonStyle(prominent: true)
                .accessibilityLabel(label)
                .accessibilityAddTraits(.isSelected)
                .help(label)
        } else {
            Button(action: action) { icon }
                .onArtButtonStyle()
                .accessibilityLabel(label)
                .help(label)
        }
    }
}

/// The heart that pops over the artwork on a double-tap.
private struct HeartBurst: View {
    let trigger: Int

    var body: some View {
        Image(systemName: "heart.fill")
            .font(.system(size: 96))
            .foregroundStyle(Theme.pulse)
            .shadow(color: .black.opacity(0.3), radius: 12)
            .phaseAnimator([0, 1, 2], trigger: trigger) { view, phase in
                view
                    .scaleEffect(phase == 1 ? 1 : (phase == 0 ? 0.4 : 1.3))
                    .opacity(phase == 1 ? 1 : 0)
            } animation: { phase in
                phase == 1 ? .spring(duration: 0.3, bounce: 0.5) : .easeOut(duration: 0.4)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// What plays next, inside the full-screen player: tap to jump, drag to
/// reorder, swipe to remove.
private struct QueueView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let player = model.player
        let upNext = player.upNext
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Playing next")
                    .font(Theme.display(.headline))
                Spacer()
                if !upNext.isEmpty {
                    Button("Clear") {
                        withAnimation { player.clearUpNext() }
                    }
                    .onArtButtonStyle()
                    .controlSize(.small)
                }
            }
            if upNext.isEmpty {
                ContentUnavailableView(
                    "Nothing queued", systemImage: "text.line.last.and.arrowtriangle.forward",
                    description: Text("Swipe a song in any list, or choose Play Next from its menu.")
                )
            } else {
                List {
                    ForEach(Array(upNext.enumerated()), id: \.offset) { _, track in
                        Button {
                            player.jump(to: track)
                        } label: {
                            HStack(spacing: 10) {
                                ArtworkView(track: track, model: model, cornerRadius: 6)
                                    .frame(width: 42, height: 42)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(track.title).lineLimit(1)
                                    Text(track.artist)
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.65))
                                        .lineLimit(1)
                                }
                                Spacer()
                                Text(Format.duration(ms: track.playableMs))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.65))
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 5, leading: 0, bottom: 5, trailing: 0))
                        .listRowSeparator(.hidden)
                    }
                    .onMove { player.moveUpNext(fromOffsets: $0, toOffset: $1) }
                    .onDelete { player.removeUpNext(atOffsets: $0) }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .scrollIndicators(.never)
                Text("Drag to reorder. Swipe to remove.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.5))
            }
        }
        .frame(maxWidth: 440, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// The song's lyrics. Timed lyrics follow the music and can be tapped to
/// jump there.
private struct LyricsPane: View {
    @Environment(AppModel.self) private var model
    let track: Track
    @State private var lyrics: LyricsInfo?
    @State private var loading = true

    var body: some View {
        Group {
            if loading {
                ProgressView()
            } else if let lyrics, !lyrics.lines.isEmpty {
                TimedLyricsView(lines: lyrics.lines)
            } else if let lyrics, lyrics.instrumental {
                ContentUnavailableView(
                    "Instrumental", systemImage: "pianokeys",
                    description: Text("This one has no words.")
                )
            } else if let plain = lyrics?.plain, !plain.isEmpty {
                ScrollView {
                    Text(plain)
                        .font(Theme.display(.title3, weight: .semibold))
                        .lineSpacing(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
            } else {
                ContentUnavailableView {
                    Label("No lyrics found", systemImage: "quote.bubble")
                } description: {
                    Text("Check the song's title and artist, then search again.")
                } actions: {
                    Button("Search again") { Task { await load(again: true) } }
                        .onArtButtonStyle()
                }
            }
        }
        .frame(maxWidth: 440, maxHeight: .infinity)
        .task(id: track.id) { await load(again: false) }
    }

    private func load(again: Bool) async {
        loading = true
        lyrics = await model.lyrics(for: track, searchAgain: again)
        loading = false
    }
}

private struct TimedLyricsView: View {
    @Environment(AppModel.self) private var model
    let lines: [LyricLine]

    /// The line being sung: the last one that has started, shown a moment early.
    private var currentIndex: Int? {
        // Lyrics are timed against the whole file; the player counts from
        // where a trimmed song starts.
        let now = Int64((model.player.position + model.player.trimOffset + 0.25) * 1000)
        return lines.lastIndex { $0.timeMs <= now }
    }

    var body: some View {
        let current = currentIndex
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        Button {
                            model.player.seek(to: max(0, TimeInterval(line.timeMs) / 1000 - model.player.trimOffset))
                        } label: {
                            Text(line.text.isEmpty ? "♪" : line.text)
                                .font(Theme.display(.title2))
                                .foregroundStyle(.white.opacity(index == current ? 1 : 0.4))
                                .scaleEffect(index == current ? 1.0 : 0.96, anchor: .leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .multilineTextAlignment(.leading)
                        }
                        .buttonStyle(.plain)
                        .id(index)
                    }
                }
                .padding(.vertical, 120)
            }
            .scrollIndicators(.never)
            .mask(LinearGradient(
                stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.15),
                        .init(color: .black, location: 0.85), .init(color: .clear, location: 1)],
                startPoint: .top, endPoint: .bottom
            ))
            .onChange(of: current) { _, index in
                guard let index else { return }
                withAnimation(.spring(duration: 0.5)) { proxy.scrollTo(index, anchor: .center) }
            }
            .onAppear {
                if let current { proxy.scrollTo(current, anchor: .center) }
            }
        }
        .animation(.easeInOut(duration: 0.3), value: current)
    }
}
