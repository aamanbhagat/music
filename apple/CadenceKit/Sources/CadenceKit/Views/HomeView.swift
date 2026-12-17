import CoreBindings
import SwiftUI

/// The "Listen" screen: the song to pick up again, then shelves.
struct HomeView: View {
    @Environment(AppModel.self) private var model
    @Binding var showingAddLink: Bool

    /// The song to offer first: the one playing or last played, else the newest.
    private var resume: Track? {
        model.player.current ?? model.recentlyPlayed.first ?? model.recentlyAdded.first
    }

    var body: some View {
        ScrollView {
            if model.tracks.isEmpty {
                EmptyLibraryView(showingAddLink: $showingAddLink)
                    .padding(.top, 60)
            } else {
                VStack(alignment: .leading, spacing: 30) {
                    if let resume {
                        ResumeCard(track: resume)
                            .padding(.horizontal)
                    }
                    shelf("Recently added", tracks: model.recentlyAdded)
                    shelf("Played lately", tracks: model.recentlyPlayed)
                    shelf("On repeat", tracks: model.mostPlayed)
                    if let stats = model.stats {
                        SavingsCard(stats: stats)
                            .padding(.horizontal)
                    }
                }
                .padding(.vertical)
            }
        }
        .navigationTitle("Listen")
        #if os(iOS)
        .refreshable { _ = await model.syncInBackground() }
        #endif
    }

    @ViewBuilder
    private func shelf(_ title: String, tracks: [Track]) -> some View {
        if !tracks.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title)
                        .font(Theme.display(.title3))
                    Spacer()
                    Button {
                        model.player.playShuffled(tracks)
                    } label: {
                        Label("Shuffle", systemImage: "shuffle")
                            .labelStyle(.iconOnly)
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.borderless)
                    .help("Shuffle these")
                    .accessibilityLabel("Shuffle \(title)")
                }
                .padding(.horizontal)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                            Button {
                                model.player.shuffle = false
                                model.player.play(tracks, startingAt: index)
                            } label: {
                                TrackTile(track: track)
                            }
                            .buttonStyle(PressableStyle())
                            .contextMenu { TrackMenu(track: track) }
                        }
                    }
                    .padding(.horizontal)
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned)
            }
        }
    }
}

/// The wide card at the top: one song in its own colours, ready to play,
/// with the two ways to play everything next to it.
private struct ResumeCard: View {
    @Environment(AppModel.self) private var model
    let track: Track

    private var isCurrent: Bool { model.player.current?.id == track.id }

    var body: some View {
        let player = model.player
        HStack(spacing: 16) {
            ArtworkView(track: track, model: model, cornerRadius: 14)
                .frame(width: 112, height: 112)
                .shadow(color: .black.opacity(0.3), radius: 12, y: 6)
            VStack(alignment: .leading, spacing: 4) {
                Text(isCurrent ? (player.isPlaying ? "Playing now" : "Paused") : "Pick up where you left off")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white.opacity(0.75))
                Text(track.title)
                    .font(Theme.display(.title3))
                    .lineLimit(2)
                Text(track.artist)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
                Spacer(minLength: 6)
                // As many of the buttons as fit, the important one first.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        playButton
                        shuffleButton(titled: true)
                        favouritesButton
                    }
                    HStack(spacing: 10) {
                        playButton
                        shuffleButton(titled: true)
                    }
                    HStack(spacing: 10) {
                        playButton
                        shuffleButton(titled: false)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: 720, alignment: .leading)
        .foregroundStyle(.white)
        .background {
            ArtBackdrop(track: track, model: model, depth: 0.5)
        }
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .environment(\.colorScheme, .dark)
        .contextMenu { TrackMenu(track: track) }
        .sensoryFeedback(.impact, trigger: player.isPlaying)
    }

    private var playButton: some View {
        let player = model.player
        let playing = isCurrent && player.isPlaying
        return Button {
            if isCurrent {
                player.togglePlayPause()
            } else {
                player.shuffle = false
                player.play([track] + model.recentlyPlayed.filter { $0.id != track.id })
            }
        } label: {
            Label(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill")
                .contentTransition(.symbolEffect(.replace))
                .fixedSize()
        }
        .onArtButtonStyle(prominent: true)
    }

    @ViewBuilder
    private func shuffleButton(titled: Bool) -> some View {
        let button = Button {
            model.player.playShuffled(model.tracks)
        } label: {
            if titled {
                Label("Shuffle all", systemImage: "shuffle").fixedSize()
            } else {
                Image(systemName: "shuffle")
            }
        }
        .onArtButtonStyle()
        if titled {
            button
        } else {
            button.accessibilityLabel("Shuffle all").help("Shuffle all")
        }
    }

    @ViewBuilder private var favouritesButton: some View {
        if !model.favourites.isEmpty {
            Button {
                model.player.playShuffled(model.favourites)
            } label: {
                Label("Favourites", systemImage: "heart.fill").fixedSize()
            }
            .onArtButtonStyle()
            .help("Shuffle your favourites")
        }
    }
}

private struct TrackTile: View {
    @Environment(AppModel.self) private var model
    let track: Track
    @State private var hovering = false

    private var isCurrent: Bool { model.player.current?.id == track.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ArtworkView(track: track, model: model, cornerRadius: 12)
                .frame(width: Theme.tileSize, height: Theme.tileSize)
                .overlay(alignment: .bottomTrailing) {
                    if isCurrent {
                        PlayingBars(isPlaying: model.player.isPlaying)
                            .frame(width: 18, height: 16)
                            .padding(9)
                            .background(.black.opacity(0.55), in: Circle())
                            .padding(8)
                    } else if hovering {
                        Image(systemName: "play.fill")
                            .font(.subheadline)
                            .foregroundStyle(.white)
                            .padding(10)
                            .background(.black.opacity(0.55), in: Circle())
                            .padding(8)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .shadow(color: .black.opacity(0.14), radius: 6, y: 3)
            Text(track.title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(isCurrent ? Theme.accent : .primary)
                .lineLimit(1)
            Text(track.artist)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: Theme.tileSize, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { over in
            withAnimation(.easeOut(duration: 0.15)) { hovering = over }
        }
    }
}

/// How much internet data the library has saved compared with streaming
/// every listen as video.
struct SavingsCard: View {
    let stats: LibraryStats

    /// Rough cost of streaming one hour of music as video, in bytes. A
    /// deliberately conservative figure for HD; 4K is several times more.
    static let streamedBytesPerHour: Double = 1.5 * 1_073_741_824

    private var savedBytes: Int64 {
        let hours = Double(stats.totalMsPlayed) / 3_600_000
        let streamed = hours * Self.streamedBytesPerHour
        return Int64(max(0, streamed - Double(stats.totalBytes)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(savedBytes > 0 ? "\(Format.bytes(savedBytes)) kept off your data plan" : "Your data plan is about to get a rest")
                .font(Theme.display(.title3))
                .fixedSize(horizontal: false, vertical: true)
            Text(
                "You have listened for \(Format.longDuration(ms: stats.totalMsPlayed)). "
                    + "The whole library took \(Format.bytes(stats.totalBytes)) to download, once. "
                    + "Streaming the same listening as video would have used about "
                    + "\(Format.bytes(Int64(Double(stats.totalMsPlayed) / 3_600_000 * Self.streamedBytesPerHour)))."
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 720, alignment: .leading)
        .padding(18)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
    }
}

struct EmptyLibraryView: View {
    @Environment(AppModel.self) private var model
    @Binding var showingAddLink: Bool

    var body: some View {
        VStack(spacing: 18) {
            CadenceMark()
                .fill(Theme.brandGradient)
                .frame(width: 96, height: 72)
            Text("Nothing here yet")
                .font(Theme.display(.title2))
            #if os(macOS)
            Text("Paste a link to a YouTube song or playlist, or add music you already have. Cadence keeps the audio, so you never stream it again.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 360)
            HStack(spacing: 12) {
                Button("Add YouTube Link", systemImage: "link") { showingAddLink = true }
                    .buttonStyle(.glassProminent)
                Button("Add Files and Folders", systemImage: "folder") { model.showingImporter = true }
                    .buttonStyle(.glass)
            }
            .controlSize(.large)
            #else
            Text("Songs on your Mac arrive here when the two sync. Tap the sync button at the top to connect them.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 320)
            #endif
        }
        .padding()
        .frame(maxWidth: .infinity)
    }
}
