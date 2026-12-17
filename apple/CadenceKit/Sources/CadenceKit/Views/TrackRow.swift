import CoreBindings
import SwiftUI

/// One song in a list, with its actions menu.
struct TrackRow: View {
    @Environment(AppModel.self) private var model
    let track: Track
    /// Shown instead of artwork when set, e.g. a position in an album.
    var number: Int?
    /// Extra actions for the context this row appears in.
    var onRemoveFromPlaylist: (() -> Void)?

    @State private var editing = false
    @State private var confirmingDelete = false

    private var isCurrent: Bool { model.player.current?.id == track.id }

    var body: some View {
        HStack(spacing: 12) {
            leading
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.body)
                    .foregroundStyle(isCurrent ? Theme.accent : .primary)
                    .lineLimit(1)
                Text(track.artist)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if track.favourite {
                Image(systemName: "heart.fill")
                    .font(.caption)
                    .foregroundStyle(Theme.accent)
                    .accessibilityLabel("Favourite")
            }
            Text(Format.duration(ms: track.durationMs))
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
            Menu {
                actions
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More")
        }
        .contentShape(Rectangle())
        .contextMenu { actions }
        .sheet(isPresented: $editing) { EditTrackSheet(track: track) }
        .confirmationDialog(
            "Delete “\(track.title)”?", isPresented: $confirmingDelete, titleVisibility: .visible
        ) {
            Button("Delete from Library", role: .destructive) { model.delete(track) }
        } message: {
            Text("The downloaded file is removed too.")
        }
    }

    @ViewBuilder private var leading: some View {
        if let number {
            Text("\(number)")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(isCurrent ? Theme.accent : .secondary)
                .frame(width: 28)
        } else {
            ArtworkView(track: track, model: model, cornerRadius: 6)
                .frame(width: Theme.rowArtSize, height: Theme.rowArtSize)
                .overlay {
                    if isCurrent {
                        RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.black.opacity(0.35))
                        Image(systemName: model.player.isPlaying ? "waveform" : "pause.fill")
                            .foregroundStyle(.white)
                            .symbolEffect(.variableColor.iterative, isActive: model.player.isPlaying)
                    }
                }
        }
    }

    @ViewBuilder private var actions: some View {
        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
            model.player.playNext(track)
        }
        Button("Play Later", systemImage: "text.line.last.and.arrowtriangle.forward") {
            model.player.playLater(track)
        }
        Divider()
        Button(
            track.favourite ? "Remove Favourite" : "Favourite",
            systemImage: track.favourite ? "heart.slash" : "heart"
        ) {
            model.toggleFavourite(track)
        }
        Menu("Add to Playlist", systemImage: "text.badge.plus") {
            ForEach(model.playlists) { playlist in
                Button(playlist.name) { model.add(track, to: playlist) }
            }
            if model.playlists.isEmpty {
                Text("No playlists yet")
            }
        }
        Button("Edit Details", systemImage: "pencil") { editing = true }
        if let onRemoveFromPlaylist {
            Button("Remove from Playlist", systemImage: "minus.circle", action: onRemoveFromPlaylist)
        }
        Divider()
        Button("Delete from Library", systemImage: "trash", role: .destructive) {
            confirmingDelete = true
        }
    }
}

/// A plain list of songs where tapping one plays the list from there.
struct TrackList: View {
    @Environment(AppModel.self) private var model
    let tracks: [Track]
    var numbered = false

    var body: some View {
        ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
            Button {
                model.player.play(tracks, startingAt: index)
            } label: {
                TrackRow(track: track, number: numbered ? index + 1 : nil)
            }
            .buttonStyle(.plain)
        }
    }
}

/// Edit a song's title, artist and album by hand.
struct EditTrackSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let track: Track

    @State private var title = ""
    @State private var artist = ""
    @State private var album = ""
    @State private var year = ""

    var body: some View {
        NavigationStack {
            Form {
                TextField("Title", text: $title)
                TextField("Artist", text: $artist)
                TextField("Album", text: $album)
                TextField("Year", text: $year)
                Section {
                    LabeledContent("Quality", value: Format.quality(of: track))
                    LabeledContent("Size", value: Format.bytes(track.fileBytes))
                    LabeledContent("Plays", value: "\(track.playCount)")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Song Details")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        save()
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .frame(minWidth: 360, minHeight: 380)
        .onAppear {
            title = track.title
            artist = track.artist
            album = track.album ?? ""
            year = track.year.map { String($0) } ?? ""
        }
    }

    private func save() {
        let trimmedAlbum = album.trimmingCharacters(in: .whitespaces)
        let trimmedArtist = artist.trimmingCharacters(in: .whitespaces)
        model.update(track, meta: TrackMeta(
            title: title.trimmingCharacters(in: .whitespaces),
            artist: trimmedArtist.isEmpty ? "Unknown Artist" : trimmedArtist,
            album: trimmedAlbum.isEmpty ? nil : trimmedAlbum,
            albumArtist: track.albumArtist,
            year: Int32(year.trimmingCharacters(in: .whitespaces)),
            trackNo: track.trackNo
        ))
    }
}
