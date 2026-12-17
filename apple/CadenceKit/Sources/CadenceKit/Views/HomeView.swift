import CoreBindings
import SwiftUI

/// The "Listen" screen: quick ways back into the library.
struct HomeView: View {
    @Environment(AppModel.self) private var model
    @Binding var showingAddLink: Bool

    var body: some View {
        ScrollView {
            if model.tracks.isEmpty {
                EmptyLibraryView(showingAddLink: $showingAddLink)
                    .padding(.top, 60)
            } else {
                VStack(alignment: .leading, spacing: 28) {
                    quickActions
                    shelf("Recently Added", tracks: model.recentlyAdded)
                    shelf("Jump Back In", tracks: model.recentlyPlayed)
                    shelf("On Repeat", tracks: model.mostPlayed)
                    if let stats = model.stats {
                        SavingsCard(stats: stats)
                            .padding(.horizontal)
                    }
                }
                .padding(.vertical)
            }
        }
        .navigationTitle("Listen")
    }

    private var quickActions: some View {
        HStack(spacing: 12) {
            Button {
                model.player.playShuffled(model.tracks)
            } label: {
                Label("Shuffle All", systemImage: "shuffle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)

            Button {
                model.player.playShuffled(model.favourites)
            } label: {
                Label("Favourites", systemImage: "heart.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .disabled(model.favourites.isEmpty)
        }
        .controlSize(.large)
        .padding(.horizontal)
    }

    @ViewBuilder
    private func shelf(_ title: String, tracks: [Track]) -> some View {
        if !tracks.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .font(.title2.bold())
                    .padding(.horizontal)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                            Button {
                                model.player.play(tracks, startingAt: index)
                            } label: {
                                TrackTile(track: track)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }
            }
        }
    }
}

private struct TrackTile: View {
    @Environment(AppModel.self) private var model
    let track: Track

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ArtworkView(track: track, model: model)
                .frame(width: Theme.tileSize, height: Theme.tileSize)
                .shadow(color: .black.opacity(0.15), radius: 6, y: 3)
            Text(track.title)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
            Text(track.artist)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: Theme.tileSize, alignment: .leading)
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
        VStack(alignment: .leading, spacing: 8) {
            Label("Data Saved", systemImage: "arrow.down.circle")
                .font(.headline)
            Text(savedBytes > 0 ? Format.bytes(savedBytes) : "Just getting started")
                .font(.system(.largeTitle, design: .rounded).bold())
                .foregroundStyle(Theme.brandGradient)
            Text(
                "You have listened for \(Format.longDuration(ms: stats.totalMsPlayed)). "
                    + "Your whole library took \(Format.bytes(stats.totalBytes)) to download, once."
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }
}

struct EmptyLibraryView: View {
    @Binding var showingAddLink: Bool

    var body: some View {
        VStack(spacing: 18) {
            CadenceMark()
                .fill(Theme.brandGradient)
                .frame(width: 96, height: 72)
            Text("Your library is empty")
                .font(.title2.bold())
            #if os(macOS)
            Text("Paste a YouTube song or playlist link and Cadence saves the audio for offline listening.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 360)
            Button("Add Music", systemImage: "plus") { showingAddLink = true }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
            #else
            Text("Music you add on your Mac will appear here once the two are synced.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 320)
            #endif
        }
        .padding()
        .frame(maxWidth: .infinity)
    }
}
