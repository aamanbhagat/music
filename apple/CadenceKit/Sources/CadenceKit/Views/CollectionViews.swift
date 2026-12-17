import CoreBindings
import SwiftUI

/// Header shared by album, artist and playlist pages: artwork, title and
/// the two ways to start playing.
private struct CollectionHeader<Art: View>: View {
    @Environment(AppModel.self) private var model
    let title: String
    let subtitle: String
    let tracks: [Track]
    @ViewBuilder var art: Art

    private var totalMs: Int64 { tracks.reduce(0) { $0 + $1.durationMs } }

    var body: some View {
        VStack(spacing: 14) {
            art
                .frame(width: 200, height: 200)
                .shadow(color: .black.opacity(0.2), radius: 12, y: 6)
            VStack(spacing: 4) {
                Text(title)
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if !tracks.isEmpty {
                    Text("\(Format.songCount(Int64(tracks.count))) · \(Format.longDuration(ms: totalMs))")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            HStack(spacing: 12) {
                Button {
                    model.player.shuffle = false
                    model.player.play(tracks)
                } label: {
                    Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)

                Button {
                    model.player.playShuffled(tracks)
                } label: {
                    Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
            }
            .controlSize(.large)
            .disabled(tracks.isEmpty)
            .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .listRowSeparator(.hidden)
    }
}

struct AlbumDetailView: View {
    @Environment(AppModel.self) private var model
    let album: AlbumSummary
    @State private var tracks: [Track] = []

    var body: some View {
        List {
            CollectionHeader(
                title: album.album,
                subtitle: [album.artist, album.year.map { String($0) }].compactMap { $0 }.joined(separator: " · "),
                tracks: tracks
            ) {
                ArtworkView(
                    seed: "\(album.artist)|\(album.album)".lowercased(),
                    imagePath: album.artRelPath.map { model.core.absolutePath(relPath: $0) }
                )
            }
            TrackList(tracks: tracks, numbered: true)
        }
        .listStyle(.plain)
        .navigationTitle(album.album)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: model.libraryRevision) { tracks = await model.tracks(inAlbum: album) }
    }
}

struct ArtistDetailView: View {
    @Environment(AppModel.self) private var model
    let artist: String
    @State private var tracks: [Track] = []

    var body: some View {
        List {
            CollectionHeader(title: artist, subtitle: "Artist", tracks: tracks) {
                ArtworkView(seed: "artist|\(artist.lowercased())", cornerRadius: 100)
            }
            TrackList(tracks: tracks)
        }
        .listStyle(.plain)
        .navigationTitle(artist)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: model.libraryRevision) { tracks = await model.tracks(byArtist: artist) }
    }
}

struct PlaylistDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let playlistID: String

    @State private var tracks: [Track] = []
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmingDelete = false

    /// The live playlist, so counts and name stay current.
    private var playlist: Playlist? { model.playlists.first { $0.id == playlistID } }

    var body: some View {
        List {
            if let playlist {
                CollectionHeader(title: playlist.name, subtitle: subtitle(for: playlist), tracks: tracks) {
                    ArtworkView(seed: "playlist|\(playlist.id)")
                }
                ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                    Button {
                        model.player.shuffle = false
                        model.player.play(tracks, startingAt: index)
                    } label: {
                        TrackRow(track: track, onRemoveFromPlaylist: { remove(at: IndexSet(integer: index)) })
                    }
                    .buttonStyle(.plain)
                }
                .onMove(perform: move)
                .onDelete(perform: remove)
            }
        }
        .listStyle(.plain)
        .navigationTitle(playlist?.name ?? "Playlist")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if let playlist {
                ToolbarItem {
                    Menu("Playlist Options", systemImage: "ellipsis.circle") {
                        Button("Rename", systemImage: "pencil") {
                            newName = playlist.name
                            renaming = true
                        }
                        if playlist.sourceUrl != nil {
                            Toggle(
                                "Follow for New Songs",
                                systemImage: "arrow.triangle.2.circlepath",
                                isOn: Binding(get: { playlist.followed }, set: { model.setFollowed(playlist, $0) })
                            )
                        }
                        Divider()
                        Button("Delete Playlist", systemImage: "trash", role: .destructive) {
                            confirmingDelete = true
                        }
                    }
                }
            }
        }
        .alert("Rename Playlist", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                if let playlist, !newName.trimmingCharacters(in: .whitespaces).isEmpty {
                    model.rename(playlist, to: newName)
                }
            }
        }
        .confirmationDialog("Delete this playlist?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete Playlist", role: .destructive) {
                if let playlist { model.delete(playlist) }
                dismiss()
            }
        } message: {
            Text("The songs stay in your library.")
        }
        .task(id: model.libraryRevision) { tracks = await model.tracks(inPlaylist: playlistID) }
    }

    private func subtitle(for playlist: Playlist) -> String {
        var parts = [playlist.followed ? "Followed playlist" : "Playlist"]
        if playlist.pendingCount > 0 { parts.append("\(playlist.pendingCount) still downloading") }
        return parts.joined(separator: " · ")
    }

    private func move(from source: IndexSet, to destination: Int) {
        guard let playlist else { return }
        tracks.move(fromOffsets: source, toOffset: destination)
        model.setTracks(tracks.map(\.id), in: playlist)
    }

    private func remove(at offsets: IndexSet) {
        guard let playlist else { return }
        tracks.remove(atOffsets: offsets)
        model.setTracks(tracks.map(\.id), in: playlist)
    }
}
