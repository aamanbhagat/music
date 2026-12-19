import CoreBindings
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Header shared by album, artist and playlist pages: artwork, title and
/// the two ways to start playing.
private struct CollectionHeader<Art: View>: View {
    @Environment(AppModel.self) private var model
    let title: String
    let subtitle: String
    let tracks: [Track]
    @ViewBuilder var art: Art

    private var totalMs: Int64 { tracks.reduce(0) { $0 + $1.playableMs } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            art
                .frame(width: 210, height: 210)
                .shadow(color: .black.opacity(0.22), radius: 14, y: 7)
                .frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(Theme.display(.title2))
                    .fixedSize(horizontal: false, vertical: true)
                Text(subtitle)
                    .font(.body)
                    .foregroundStyle(.secondary)
                if !tracks.isEmpty {
                    Text("\(Format.songCount(Int64(tracks.count))), \(Format.longDuration(ms: totalMs))")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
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
            .sensoryFeedback(.impact, trigger: model.player.current?.id)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
        .listRowSeparator(.hidden)
    }
}

struct AlbumDetailView: View {
    @Environment(AppModel.self) private var model
    let album: AlbumSummary
    @State private var tracks: [Track] = []
    @State private var selection = TrackSelection()

    var body: some View {
        List {
            CollectionHeader(
                title: album.album,
                subtitle: [album.artist, album.year.map { String($0) }].compactMap { $0 }.joined(separator: ", "),
                tracks: tracks
            ) {
                ArtworkView(
                    seed: "\(album.artist)|\(album.album)".lowercased(),
                    imagePath: album.artRelPath.map { model.core.absolutePath(relPath: $0) }
                )
            }
            TrackList(tracks: tracks, numbered: true, selection: $selection)
        }
        .listStyle(.plain)
        .navigationTitle(album.album)
        .trackSelectionControls(tracks: tracks, selection: $selection, exportName: album.album)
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
    @State private var selection = TrackSelection()

    var body: some View {
        List {
            CollectionHeader(title: artist, subtitle: "Artist", tracks: tracks) {
                ArtworkView(seed: "artist|\(artist.lowercased())", cornerRadius: 100)
            }
            TrackList(tracks: tracks, selection: $selection)
        }
        .listStyle(.plain)
        .navigationTitle(artist)
        .trackSelectionControls(tracks: tracks, selection: $selection, exportName: artist)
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
    @State private var selection = TrackSelection()
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmingDelete = false

    /// The live playlist, so counts and name stay current.
    private var playlist: Playlist? { model.playlists.first { $0.id == playlistID } }
    private var trackIDs: [String] { tracks.map(\.id) }

    var body: some View {
        List {
            if let playlist {
                CollectionHeader(title: playlist.name, subtitle: subtitle(for: playlist), tracks: tracks) {
                    ArtworkView(seed: "playlist|\(playlist.id)")
                }
                ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                    let isSelected = selection.isActive && selection.contains(track.id)
                    Button {
                        if selection.isActive {
                            handleSelect(track.id)
                        } else {
                            model.player.shuffle = false
                            model.player.play(tracks, startingAt: index)
                        }
                    } label: {
                        TrackRow(
                            track: track,
                            isSelecting: selection.isActive,
                            isSelected: isSelected,
                            onStartSelection: { selection.begin(selecting: track.id) },
                            onRemoveFromPlaylist: { remove(at: IndexSet(integer: index)) }
                        )
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(isSelected ? Theme.accent.opacity(0.1) : nil)
                }
                .onMove(perform: move)
                .onDelete(perform: remove)
                .moveDisabled(selection.isActive)
                .deleteDisabled(selection.isActive)
            }
        }
        .listStyle(.plain)
        .navigationTitle(playlist?.name ?? "Playlist")
        .trackSelectionControls(tracks: tracks, selection: $selection, exportName: playlist?.name ?? "Cadence Playlist")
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
                        #if os(macOS)
                        if !tracks.isEmpty {
                            Button("Select Songs to Export…", systemImage: "checkmark.circle") {
                                selection.begin()
                            }
                            Button("Export Playlist as Zip…", systemImage: "doc.zipper") {
                                model.chooseExport(of: tracks, kind: .zip, name: playlist.name)
                            }
                            Button("Export Playlist to Folder…", systemImage: "folder") {
                                model.chooseExport(of: tracks, kind: .files, name: playlist.name)
                            }
                        }
                        #endif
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

    private func handleSelect(_ trackID: String) {
        #if os(macOS)
        if NSEvent.modifierFlags.contains(.shift) {
            selection.selectRange(to: trackID, in: trackIDs)
            return
        }
        #endif
        selection.toggle(trackID)
    }

    private func subtitle(for playlist: Playlist) -> String {
        var parts = [playlist.followed ? "Followed playlist" : "Playlist"]
        if playlist.pendingCount > 0 { parts.append("\(playlist.pendingCount) still downloading") }
        return parts.joined(separator: ", ")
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
