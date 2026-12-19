import CoreBindings
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// The actions every song offers, for menus and context menus.
struct TrackMenu: View {
    @Environment(AppModel.self) private var model
    let track: Track
    var onEdit: (() -> Void)?
    var onTrim: (() -> Void)?
    var onStartSelection: (() -> Void)?
    var onRemoveFromPlaylist: (() -> Void)?
    var onDelete: (() -> Void)?

    var body: some View {
        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
            model.playNext(track)
        }
        Button("Play Later", systemImage: "text.line.last.and.arrowtriangle.forward") {
            model.playLater(track)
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
        if let onEdit {
            Button("Edit Details", systemImage: "pencil", action: onEdit)
        }
        if let onTrim {
            Button(track.isTrimmed ? "Change Trim" : "Trim Start or End", systemImage: "scissors", action: onTrim)
        }
        #if os(macOS)
        Button("Export Song…", systemImage: "square.and.arrow.up") {
            model.chooseExport(of: [track], kind: .files)
        }
        if let onStartSelection {
            Button("Select to Export…", systemImage: "checkmark.circle", action: onStartSelection)
        }
        #endif
        if let onRemoveFromPlaylist {
            Button("Remove from Playlist", systemImage: "minus.circle", action: onRemoveFromPlaylist)
        }
        if let onDelete {
            Divider()
            Button("Delete from Library", systemImage: "trash", role: .destructive, action: onDelete)
        }
    }
}

/// One song in a list. The heart is a button; the row's menu and context
/// menu carry everything else.
struct TrackRow: View {
    @Environment(AppModel.self) private var model
    let track: Track
    /// Shown instead of artwork when set, e.g. a position in an album.
    var number: Int?
    /// Multi-select mode for exporting several songs at once.
    var isSelecting = false
    var isSelected = false
    var onStartSelection: (() -> Void)?
    /// Extra actions for the context this row appears in.
    var onRemoveFromPlaylist: (() -> Void)?

    @State private var editing = false
    @State private var trimming = false
    @State private var confirmingDelete = false
    @State private var hovering = false

    private var isCurrent: Bool { model.player.current?.id == track.id }

    var body: some View {
        HStack(spacing: 12) {
            if isSelecting {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Theme.accent : .secondary)
                    .frame(width: 24)
                    .contentTransition(.symbolEffect(.replace))
                    .accessibilityLabel(isSelected ? "Selected" : "Not selected")
            }
            leading
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.body.weight(isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? Theme.accent : .primary)
                    .lineLimit(1)
                Text(track.artist)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if !isSelecting && (track.favourite || hovering) {
                Button {
                    model.toggleFavourite(track)
                } label: {
                    Image(systemName: track.favourite ? "heart.fill" : "heart")
                        .font(.footnote)
                        .foregroundStyle(track.favourite ? Theme.pulse : .secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                        .symbolEffect(.bounce, value: track.favourite)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(track.favourite ? "Remove favourite" : "Favourite")
            }
            if track.isTrimmed {
                Image(systemName: "scissors")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel("Trimmed")
            }
            Text(Format.duration(ms: track.playableMs))
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
            if !isSelecting {
                Menu {
                    menu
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
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu {
            if !isSelecting { menu }
        }
        .sheet(isPresented: $editing) { EditTrackSheet(track: track) }
        .sheet(isPresented: $trimming) { TrimSheet(track: track).environment(model) }
        .confirmationDialog(
            "Delete “\(track.title)”?", isPresented: $confirmingDelete, titleVisibility: .visible
        ) {
            Button("Delete from Library", role: .destructive) { model.delete(track) }
        } message: {
            Text("The downloaded file is removed too.")
        }
    }

    private var menu: some View {
        TrackMenu(
            track: track,
            onEdit: { editing = true },
            onTrim: { trimming = true },
            onStartSelection: onStartSelection,
            onRemoveFromPlaylist: onRemoveFromPlaylist,
            onDelete: { confirmingDelete = true }
        )
    }

    @ViewBuilder private var leading: some View {
        if let number {
            ZStack {
                if isCurrent {
                    PlayingBars(isPlaying: model.player.isPlaying, color: Theme.accent)
                        .frame(width: 16, height: 14)
                } else {
                    Text("\(number)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 28)
        } else {
            ArtworkView(track: track, model: model, cornerRadius: 7)
                .frame(width: Theme.rowArtSize, height: Theme.rowArtSize)
                .overlay {
                    if isCurrent {
                        RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.black.opacity(0.45))
                        PlayingBars(isPlaying: model.player.isPlaying)
                            .frame(width: 18, height: 16)
                    }
                }
        }
    }
}

/// A plain list of songs where tapping one plays the list from there, or
/// toggles selection when multi-select mode is active.
/// Swipe right to queue a song next, left to favourite it.
struct TrackList: View {
    @Environment(AppModel.self) private var model
    let tracks: [Track]
    var numbered = false
    var selection: Binding<TrackSelection>?
    var onTrackActivated: ((Track) -> Void)?

    private var trackIDs: [String] { tracks.map(\.id) }
    private var isSelecting: Bool { selection?.wrappedValue.isActive ?? false }

    var body: some View {
        ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
            let isSelected = isSelecting && (selection?.wrappedValue.contains(track.id) ?? false)
            Button {
                if let selection, selection.wrappedValue.isActive {
                    handleSelect(track.id, selection: selection)
                } else {
                    onTrackActivated?(track)
                    model.player.play(tracks, startingAt: index)
                }
            } label: {
                TrackRow(
                    track: track,
                    number: numbered ? index + 1 : nil,
                    isSelecting: isSelecting,
                    isSelected: isSelected,
                    onStartSelection: selection.map { binding in
                        { binding.wrappedValue.begin(selecting: track.id) }
                    }
                )
            }
            .buttonStyle(.plain)
            .listRowBackground(isSelected ? Theme.accent.opacity(0.1) : nil)
            .trackSwipes(track, model: model)
            #if os(macOS)
            .draggable(track.id)
            #endif
        }
    }

    private func handleSelect(_ trackID: String, selection: Binding<TrackSelection>) {
        #if os(macOS)
        if NSEvent.modifierFlags.contains(.shift) {
            selection.wrappedValue.selectRange(to: trackID, in: trackIDs)
            return
        }
        #endif
        selection.wrappedValue.toggle(trackID)
    }
}

extension View {
    /// Swipe right to play a song next, left to favourite it or queue it last.
    func trackSwipes(_ track: Track, model: AppModel) -> some View {
        swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                model.playNext(track)
            } label: {
                Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            .tint(Theme.accent)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button {
                model.toggleFavourite(track)
            } label: {
                Label(track.favourite ? "Unfavourite" : "Favourite", systemImage: track.favourite ? "heart.slash" : "heart.fill")
            }
            .tint(Theme.pulse)
            Button {
                model.playLater(track)
            } label: {
                Label("Play Later", systemImage: "text.line.last.and.arrowtriangle.forward")
            }
            .tint(Theme.indigo)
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
