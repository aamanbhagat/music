import CoreBindings
import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Paste a link to a song or playlist.
struct AddLinkSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var link = ""
    @State private var wholePlaylist = true
    @FocusState private var focused: Bool

    private var trimmed: String { link.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// The choice only matters for a link to a song opened inside a playlist.
    private var isSongInPlaylist: Bool { trimmed.contains("list=") && (trimmed.contains("v=") || trimmed.contains("youtu.be/")) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("YouTube link", text: $link, axis: .vertical)
                        .lineLimit(1...3)
                        .focused($focused)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                } footer: {
                    Text("A song or a whole playlist. Only the audio is downloaded, once, at the best quality offered.")
                }
                if isSongInPlaylist {
                    Section {
                        Toggle("Add the whole playlist", isOn: $wholePlaylist)
                    } footer: {
                        Text("This link is a song inside a playlist.")
                    }
                }
                #if os(macOS)
                if model.downloaderVersion == nil {
                    Section {
                        Label("The downloader is not set up yet. Links are kept and will download once it is. See Settings.", systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                #else
                Section {
                    Label("Your Mac downloads it the next time this iPhone syncs.", systemImage: "laptopcomputer.and.arrow.down")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                #endif
            }
            .formStyle(.grouped)
            .navigationTitle("Add Music")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        model.addLink(trimmed, wholePlaylist: wholePlaylist)
                        dismiss()
                    }
                    .disabled(trimmed.isEmpty)
                }
            }
        }
        .frame(minWidth: 420, minHeight: 280)
        .onAppear {
            focused = true
            if link.isEmpty, let pasted = Pasteboard.string, pasted.contains("youtu") {
                link = pasted
            }
        }
    }
}

enum Pasteboard {
    static var string: String? {
        #if os(macOS)
        NSPasteboard.general.string(forType: .string)
        #else
        // Only peek when the clipboard holds a link, to avoid the paste prompt.
        UIPasteboard.general.hasURLs ? UIPasteboard.general.string : nil
        #endif
    }
}

/// The download queue.
struct DownloadsView: View {
    @Environment(AppModel.self) private var model
    @Binding var showingAddLink: Bool

    private var hasFailures: Bool { model.jobs.contains { $0.state == .failed } }
    private var hasFinished: Bool { model.jobs.contains { $0.state == .done } }

    var body: some View {
        List {
            if model.downloaderVersion == nil {
                Section {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Downloader not found")
                            Text("Install yt-dlp, or choose its location in Settings.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
            }
            ForEach(model.jobs) { job in
                JobRow(job: job, progress: model.progress[job.id])
            }
        }
        .navigationTitle("Downloads")
        .overlay {
            if model.jobs.isEmpty {
                ContentUnavailableView(
                    "No Downloads", systemImage: "arrow.down.circle",
                    description: Text("Songs and playlists you add show up here while they download.")
                )
            }
        }
        .toolbar {
            ToolbarItem {
                Button("Add Music", systemImage: "plus") { showingAddLink = true }
            }
            ToolbarItem {
                Menu("Download Options", systemImage: "ellipsis.circle") {
                    Button("Retry Failed", systemImage: "arrow.clockwise") { model.retryFailedDownloads() }
                        .disabled(!hasFailures)
                    Button("Check Followed Playlists", systemImage: "arrow.triangle.2.circlepath") {
                        model.refreshFollowedPlaylists()
                    }
                    Button("Clear Finished", systemImage: "checkmark.circle") { model.clearFinishedDownloads() }
                        .disabled(!hasFinished)
                }
            }
        }
    }
}

private struct JobRow: View {
    let job: Job
    let progress: JobProgress?

    var body: some View {
        HStack(spacing: 12) {
            icon.frame(width: 26)
            VStack(alignment: .leading, spacing: 3) {
                Text(job.title ?? job.url)
                    .lineLimit(1)
                    .truncationMode(.middle)
                detail
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if job.state == .running, job.kind == .track {
                    if let fraction = progress?.fraction {
                        ProgressView(value: fraction)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private var icon: some View {
        switch job.state {
        case .queued: Image(systemName: "clock").foregroundStyle(.secondary)
        case .running: Image(systemName: "arrow.down.circle.fill").foregroundStyle(Theme.accent)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        }
    }

    @ViewBuilder private var detail: some View {
        switch job.state {
        case .queued:
            if let error = job.error {
                Text("Will retry · \(error)").lineLimit(2)
            } else {
                Text(job.kind == .playlist ? "Playlist · waiting" : "Waiting")
            }
        case .running:
            if job.kind == .playlist {
                Text("Reading playlist…")
            } else if let progress {
                Text(progress.bytesTotal.map { "\(Format.bytes(progress.bytesDone)) of \(Format.bytes($0))" }
                    ?? Format.bytes(progress.bytesDone))
            } else {
                Text("Starting…")
            }
        case .done:
            Text(job.kind == .playlist ? "Playlist added" : (job.bytesTotal.map(Format.bytes) ?? "Done"))
        case .failed:
            Text(job.error ?? "Failed").lineLimit(3)
        }
    }
}

/// Search the library as you type.
struct SearchView: View {
    @Environment(AppModel.self) private var model
    @State private var text = ""
    @State private var results: [Track] = []

    var body: some View {
        List {
            TrackList(tracks: results)
        }
        .listStyle(.plain)
        .navigationTitle("Search")
        .searchable(text: $text, prompt: "Songs, artists, albums")
        .overlay {
            if text.trimmingCharacters(in: .whitespaces).isEmpty {
                ContentUnavailableView(
                    "Search Your Library", systemImage: "magnifyingglass",
                    description: Text("Find songs by title, artist or album.")
                )
            } else if results.isEmpty {
                ContentUnavailableView.search(text: text)
            }
        }
        .task(id: SearchKey(text: text, revision: model.libraryRevision)) {
            // Let typing settle before searching.
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            results = await model.search(text)
        }
    }

    private struct SearchKey: Equatable {
        var text: String
        var revision: Int
    }
}

/// Downloader setup and library facts.
struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            #if os(macOS)
            DownloaderSection()
            PhoneSharingSection()
            MacAppSection()
            #else
            Section {
                NavigationLink {
                    SyncView()
                } label: {
                    Label(model.syncPeer.map { "Synced with \($0.name)" } ?? "Connect to Your Mac",
                          systemImage: "laptopcomputer.and.iphone")
                }
            } header: {
                Text("Mac")
            } footer: {
                Text("Share a YouTube link on this iPhone and your Mac downloads it. New songs then arrive here over Wi-Fi without using internet data.")
            }
            #endif
            PlaybackSection()
            if let stats = model.stats {
                Section("Library") {
                    LabeledContent("Songs", value: "\(stats.trackCount)")
                    LabeledContent("Playlists", value: "\(stats.playlistCount)")
                    LabeledContent("Size on disk", value: Format.bytes(stats.totalBytes))
                    LabeledContent("Total length", value: Format.longDuration(ms: stats.totalDurationMs))
                    LabeledContent("Listened", value: Format.longDuration(ms: stats.totalMsPlayed))
                }
            }
            Section {
                Text("Cadence is for music you are entitled to keep. Saving audio from YouTube is against its Terms of Service, and what is permitted depends on the recording and on your local law.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
    }
}

private struct PlaybackSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Section {
            Toggle("Even Out Volume", isOn: Binding(
                get: { model.settings.normaliseVolume },
                set: { model.setLevelVolume($0) }
            ))
        } header: {
            Text("Playback")
        } footer: {
            Text("Plays every song at about the same loudness, measured once per song on this device. Quiet songs are only raised as far as they can go without clipping.")
        }
    }
}
