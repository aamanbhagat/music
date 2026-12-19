import CoreBindings
import SwiftUI

/// Where a navigation link in the library leads.
enum LibraryRoute: Hashable {
    case songs
    case albums
    case artists
    case favourites
    case album(AlbumSummary)
    case artist(String)
    case playlist(Playlist)
}

/// The library's front page on iPhone: sections plus playlists.
struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @State private var newPlaylist = false
    @State private var newPlaylistName = ""

    var body: some View {
        List {
            Section {
                NavigationLink(value: LibraryRoute.songs) {
                    Label("Songs", systemImage: "music.note")
                }
                NavigationLink(value: LibraryRoute.albums) {
                    Label("Albums", systemImage: "square.stack")
                }
                NavigationLink(value: LibraryRoute.artists) {
                    Label("Artists", systemImage: "music.microphone")
                }
                NavigationLink(value: LibraryRoute.favourites) {
                    Label("Favourites", systemImage: "heart")
                }
            }
            Section("Playlists") {
                ForEach(model.playlists) { playlist in
                    NavigationLink(value: LibraryRoute.playlist(playlist)) {
                        PlaylistRow(playlist: playlist)
                    }
                }
                Button("New Playlist", systemImage: "plus") { newPlaylist = true }
            }
        }
        .navigationTitle("Library")
        .alert("New Playlist", isPresented: $newPlaylist) {
            TextField("Name", text: $newPlaylistName)
            Button("Cancel", role: .cancel) { newPlaylistName = "" }
            Button("Create") {
                model.createPlaylist(named: newPlaylistName)
                newPlaylistName = ""
            }
        }
    }
}

struct PlaylistRow: View {
    let playlist: Playlist

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(seed: "playlist|\(playlist.id)", cornerRadius: 6)
                .frame(width: Theme.rowArtSize, height: Theme.rowArtSize)
            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.name).lineLimit(1)
                HStack(spacing: 4) {
                    Text(Format.songCount(playlist.trackCount))
                    if playlist.pendingCount > 0 {
                        Text("and \(playlist.pendingCount) downloading")
                    }
                    if playlist.followed {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .accessibilityLabel("Followed")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }
}

extension View {
    /// Destinations for every `LibraryRoute`, for use on a `NavigationStack`.
    func libraryDestinations() -> some View {
        navigationDestination(for: LibraryRoute.self) { route in
            switch route {
            case .songs: SongsView()
            case .albums: AlbumsView()
            case .artists: ArtistsView()
            case .favourites: FavouritesView()
            case .album(let album): AlbumDetailView(album: album)
            case .artist(let name): ArtistDetailView(artist: name)
            case .playlist(let playlist): PlaylistDetailView(playlistID: playlist.id)
            }
        }
    }
}

struct SongsView: View {
    @Environment(AppModel.self) private var model
    @State private var selection = TrackSelection()

    var body: some View {
        @Bindable var model = model
        List {
            TrackList(tracks: model.tracks, selection: $selection)
        }
        .listStyle(.plain)
        .navigationTitle("Songs")
        .overlay {
            if model.tracks.isEmpty {
                ContentUnavailableView("No Songs", systemImage: "music.note")
            }
        }
        .trackSelectionControls(tracks: model.tracks, selection: $selection)
        .toolbar {
            ToolbarItem {
                Menu("Sort", systemImage: "arrow.up.arrow.down") {
                    Picker("Sort", selection: $model.songSort) {
                        Text("Title").tag(TrackSort.title)
                        Text("Artist").tag(TrackSort.artist)
                        Text("Album").tag(TrackSort.album)
                        Text("Recently Added").tag(TrackSort.recentlyAdded)
                        Text("Recently Played").tag(TrackSort.recentlyPlayed)
                        Text("Most Played").tag(TrackSort.mostPlayed)
                    }
                }
            }
        }
    }
}

struct FavouritesView: View {
    @Environment(AppModel.self) private var model
    @State private var selection = TrackSelection()

    var body: some View {
        List {
            TrackList(tracks: model.favourites, selection: $selection)
        }
        .listStyle(.plain)
        .navigationTitle("Favourites")
        .trackSelectionControls(tracks: model.favourites, selection: $selection, exportName: "Favourites")
        .overlay {
            if model.favourites.isEmpty {
                ContentUnavailableView(
                    "No Favourites", systemImage: "heart",
                    description: Text("Mark songs you love and they collect here.")
                )
            }
        }
    }
}

struct AlbumsView: View {
    @Environment(AppModel.self) fileprivate var model
    fileprivate let columns = [GridItem(.adaptive(minimum: 150, maximum: 200), spacing: 16)]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
                ForEach(model.albums) { album in
                    NavigationLink(value: LibraryRoute.album(album)) {
                        VStack(alignment: .leading, spacing: 6) {
                            ArtworkView(
                                seed: "\(album.artist)|\(album.album)".lowercased(),
                                imagePath: album.artRelPath.map { model.core.absolutePath(relPath: $0) },
                                cornerRadius: 12
                            )
                            .shadow(color: .black.opacity(0.14), radius: 6, y: 3)
                            Text(album.album)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            Text(album.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(PressableStyle())
                    .contextMenu {
                        Button("Play", systemImage: "play.fill") { play(album, shuffled: false) }
                        Button("Shuffle", systemImage: "shuffle") { play(album, shuffled: true) }
                    }
                }
            }
            .padding()
        }
        .navigationTitle("Albums")
        .overlay {
            if model.albums.isEmpty {
                ContentUnavailableView(
                    "No Albums", systemImage: "square.stack",
                    description: Text("Songs that carry album details are grouped here.")
                )
            }
        }
    }
}

extension AlbumsView {
    fileprivate func play(_ album: AlbumSummary, shuffled: Bool) {
        Task {
            let tracks = await model.tracks(inAlbum: album)
            if shuffled {
                model.player.playShuffled(tracks)
            } else {
                model.player.shuffle = false
                model.player.play(tracks)
            }
        }
    }
}

struct ArtistsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List(model.artists) { artist in
            NavigationLink(value: LibraryRoute.artist(artist.artist)) {
                HStack(spacing: 12) {
                    ArtworkView(seed: "artist|\(artist.artist.lowercased())", cornerRadius: Theme.rowArtSize / 2)
                        .frame(width: Theme.rowArtSize, height: Theme.rowArtSize)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(artist.artist).lineLimit(1)
                        Text(Format.songCount(artist.trackCount))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle("Artists")
        .overlay {
            if model.artists.isEmpty {
                ContentUnavailableView("No Artists", systemImage: "music.microphone")
            }
        }
    }
}
