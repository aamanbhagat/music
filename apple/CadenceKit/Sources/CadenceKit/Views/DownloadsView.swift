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

extension Pasteboard {
    static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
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

/// The downloads screen, grouped by what needs you: what is coming in now,
/// what went wrong, what is waiting, what is done.
struct DownloadsView: View {
    @Environment(AppModel.self) private var model
    @Binding var showingAddLink: Bool
    @State private var link = ""

    private var running: [Job] { model.jobs.filter { $0.state == .running } }
    private var waiting: [Job] { model.jobs.filter { $0.state == .queued } }
    private var failed: [Job] { model.jobs.filter { $0.state == .failed } }
    private var finished: [Job] { model.jobs.filter { $0.state == .done } }
    private var trimmedLink: String { link.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        List {
            Section {
                quickAdd
                if model.downloaderVersion == nil {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("The downloader is not ready")
                            Text("Links are kept and start once it is. Open Settings to see what is missing.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
            }
            if model.jobs.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Nothing is downloading")
                            .font(Theme.display(.title3))
                        Text("Paste a link to a song or a playlist above, or use Share in YouTube and choose Cadence. Only the audio is fetched, once.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 10)
                }
            } else {
                Section {
                    DownloadSummary(running: running.count, waiting: waiting.count, failed: failed.count, finished: finished.count)
                }
            }
            group("Downloading now", jobs: running)
            group("Needs attention", jobs: failed) {
                Button("Try all again") { model.retryFailedDownloads() }
            }
            group("Waiting", jobs: waiting)
            group("Finished", jobs: finished) {
                Button("Clear") { model.clearFinishedDownloads() }
            }
        }
        .animation(.default, value: model.jobs.map(\.state))
        .navigationTitle("Downloads")
        .toolbar {
            ToolbarItem {
                Button("Add Music", systemImage: "plus") { showingAddLink = true }
            }
            ToolbarItem {
                Button("Check Followed Playlists", systemImage: "arrow.triangle.2.circlepath") {
                    model.refreshFollowedPlaylists()
                }
                .help("Look for new songs in the playlists you follow")
            }
        }
    }

    /// Paste a link right here, without opening a sheet.
    private var quickAdd: some View {
        HStack(spacing: 10) {
            Image(systemName: "link")
                .foregroundStyle(.secondary)
            TextField("Paste a YouTube link", text: $link)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
                .onSubmit(add)
            if trimmedLink.isEmpty {
                Button("Paste") {
                    link = Pasteboard.string ?? ""
                }
                .buttonStyle(.glass)
            } else {
                Button("Add", action: add)
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.vertical, 4)
    }

    private func add() {
        guard !trimmedLink.isEmpty else { return }
        model.addLink(trimmedLink, wholePlaylist: true)
        link = ""
    }

    @ViewBuilder
    private func group(_ title: String, jobs: [Job]) -> some View {
        group(title, jobs: jobs) { EmptyView() }
    }

    @ViewBuilder
    private func group<Action: View>(_ title: String, jobs: [Job], @ViewBuilder action: () -> Action) -> some View {
        if !jobs.isEmpty {
            Section {
                ForEach(jobs) { job in
                    JobRow(job: job, progress: model.progress[job.id])
                }
            } header: {
                HStack(alignment: .firstTextBaseline) {
                    Text(title)
                    Text("\(jobs.count)")
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                    Spacer()
                    action()
                        .font(.subheadline)
                        .buttonStyle(.borderless)
                }
            }
        }
    }
}

/// Where the whole batch stands, as one bar: finished, coming in, waiting,
/// and stuck.
private struct DownloadSummary: View {
    let running: Int
    let waiting: Int
    let failed: Int
    let finished: Int

    private var total: Int { running + waiting + failed + finished }

    private var headline: String {
        if running + waiting > 0 {
            let left = running + waiting
            return "\(finished) of \(total) in, \(left) to go"
        }
        if failed > 0 {
            return failed == 1 ? "1 download needs attention" : "\(failed) downloads need attention"
        }
        return total == 1 ? "1 download finished" : "All \(total) downloads finished"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(headline)
                .font(Theme.display(.title3))
                .contentTransition(.numericText())
            GeometryReader { proxy in
                HStack(spacing: 2) {
                    segment(finished, .green, in: proxy.size.width)
                    segment(running, Theme.accent, in: proxy.size.width)
                    segment(waiting, Color.secondary.opacity(0.35), in: proxy.size.width)
                    segment(failed, .orange, in: proxy.size.width)
                }
            }
            .frame(height: 8)
            .clipShape(Capsule())
            .accessibilityHidden(true)
        }
        .padding(.vertical, 8)
        .animation(.spring(duration: 0.5), value: [running, waiting, failed, finished])
    }

    @ViewBuilder
    private func segment(_ count: Int, _ color: Color, in width: CGFloat) -> some View {
        if count > 0, total > 0 {
            Rectangle()
                .fill(color)
                .frame(width: max(4, width * CGFloat(count) / CGFloat(total) - 2))
        }
    }
}

private struct JobRow: View {
    @Environment(AppModel.self) private var model
    let job: Job
    let progress: JobProgress?

    private var fraction: Double? {
        guard job.state == .running, job.kind == .track else { return nil }
        return progress?.fraction
    }

    var body: some View {
        HStack(spacing: 12) {
            badge
                .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text(job.title ?? Self.short(job.url))
                    .lineLimit(1)
                    .truncationMode(.middle)
                detail
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.vertical, 3)
        .contextMenu { actions }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if job.state != .running {
                Button("Remove", systemImage: "trash", role: .destructive) { model.remove(job) }
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if job.state == .failed {
                Button("Try Again", systemImage: "arrow.clockwise") { model.retry(job) }
                    .tint(Theme.accent)
            }
        }
    }

    /// A ring that fills as the song comes in, with the state inside it.
    private var badge: some View {
        ZStack {
            switch job.state {
            case .running:
                Circle().stroke(Theme.accent.opacity(0.2), lineWidth: 3)
                if let fraction {
                    Circle()
                        .trim(from: 0, to: max(0.02, fraction))
                        .stroke(Theme.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.easeOut(duration: 0.3), value: fraction)
                } else {
                    ProgressView().controlSize(.small)
                }
                if fraction != nil {
                    Image(systemName: job.kind == .playlist ? "music.note.list" : "arrow.down")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.accent)
                }
            case .queued:
                Circle().stroke(Color.secondary.opacity(0.35), style: StrokeStyle(lineWidth: 2, dash: [3, 4]))
                Image(systemName: job.kind == .playlist ? "music.note.list" : "music.note")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .done:
                Circle().fill(Color.green.opacity(0.16))
                Image(systemName: "checkmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.green)
            case .failed:
                Circle().fill(Color.orange.opacity(0.16))
                Image(systemName: "exclamationmark")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.orange)
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder private var trailing: some View {
        switch job.state {
        case .running:
            if let fraction {
                Text("\(Int((fraction * 100).rounded()))%")
                    .font(.subheadline.monospacedDigit().weight(.medium))
                    .contentTransition(.numericText())
                    .animation(.default, value: fraction)
            }
        case .failed:
            Button("Try again") { model.retry(job) }
                .buttonStyle(.glass)
                .controlSize(.small)
        case .done:
            if let bytes = job.bytesTotal, job.kind == .track {
                Text(Format.bytes(bytes))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        case .queued:
            EmptyView()
        }
    }

    @ViewBuilder private var actions: some View {
        if job.state == .failed {
            Button("Try Again", systemImage: "arrow.clockwise") { model.retry(job) }
        }
        Button("Copy Link", systemImage: "doc.on.doc") { Pasteboard.copy(job.url) }
        if job.state != .running {
            Divider()
            Button("Remove", systemImage: "trash", role: .destructive) { model.remove(job) }
        }
    }

    @ViewBuilder private var detail: some View {
        switch job.state {
        case .queued:
            if let error = job.error {
                Text("Trying again soon. \(error)").lineLimit(2)
            } else {
                Text(job.kind == .playlist ? "Playlist, waiting its turn" : "Waiting its turn")
            }
        case .running:
            if job.kind == .playlist {
                Text("Reading the playlist")
            } else if let progress {
                Text(progress.bytesTotal.map { "\(Format.bytes(progress.bytesDone)) of \(Format.bytes($0))" }
                    ?? Format.bytes(progress.bytesDone))
            } else {
                Text("Starting")
            }
        case .done:
            Text(job.kind == .playlist ? "Playlist added" : "In your library")
        case .failed:
            Text(job.error ?? "This download failed.").lineLimit(3)
        }
    }

    /// A link without its scheme, for downloads that have no title yet.
    static func short(_ url: String) -> String {
        url.replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .replacingOccurrences(of: "www.", with: "")
    }
}

/// Search the library as you type.
struct SearchView: View {
    @Environment(AppModel.self) private var model
    var focusTrigger: Int = 0

    @State private var text = ""
    @State private var results: [Track] = []
    @State private var isSearchActive = false
    @State private var selection = TrackSelection()

    private var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        List {
            if trimmedText.isEmpty {
                historySection
            } else {
                TrackList(
                    tracks: results,
                    selection: $selection,
                    onTrackActivated: { _ in model.recordSearch(trimmedText) }
                )
            }
        }
        .listStyle(.plain)
        .navigationTitle("Search")
        .searchable(text: $text, isPresented: $isSearchActive, prompt: "Songs, artists, albums")
        .onSubmit(of: .search) {
            model.recordSearch(trimmedText)
        }
        .trackSelectionControls(
            tracks: trimmedText.isEmpty ? [] : results,
            selection: $selection,
            exportName: "Cadence Search",
            allowSelectAllShortcut: false
        )
        .overlay {
            if trimmedText.isEmpty && model.settings.searchHistory.isEmpty {
                ContentUnavailableView(
                    "Search Your Library", systemImage: "magnifyingglass",
                    description: Text("Find songs by title, artist or album.")
                )
            } else if !trimmedText.isEmpty && results.isEmpty {
                ContentUnavailableView.search(text: text)
            }
        }
        .task(id: focusTrigger) {
            // Wait until the navigation stack and toolbar have mounted so
            // SwiftUI reliably activates and focuses the search input.
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            isSearchActive = true
        }
        .onChange(of: trimmedText) { _, newValue in
            if newValue.isEmpty { selection.end() }
        }
        .task(id: SearchKey(text: trimmedText, revision: model.libraryRevision)) {
            guard !trimmedText.isEmpty else {
                results = []
                return
            }
            // Let typing settle before searching.
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            results = await model.search(trimmedText)
        }
    }

    @ViewBuilder
    private var historySection: some View {
        let history = model.settings.searchHistory
        if !history.isEmpty {
            Section {
                ForEach(history, id: \.self) { query in
                    HStack(spacing: 12) {
                        Button {
                            text = query
                            model.recordSearch(query)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .foregroundStyle(.secondary)
                                Text(query)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            model.removeSearchHistoryItem(query)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(query) from history")
                    }
                    .contextMenu {
                        Button("Search", systemImage: "magnifyingglass") {
                            text = query
                            model.recordSearch(query)
                        }
                        Button("Remove", systemImage: "trash", role: .destructive) {
                            model.removeSearchHistoryItem(query)
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button("Remove", systemImage: "trash", role: .destructive) {
                            model.removeSearchHistoryItem(query)
                        }
                    }
                }
            } header: {
                HStack(alignment: .firstTextBaseline) {
                    Text("Recent Searches")
                    Spacer()
                    Button("Clear") {
                        model.clearSearchHistory()
                    }
                    .font(.subheadline)
                    .buttonStyle(.borderless)
                }
            }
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
            BackupSection()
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

#if os(macOS)
/// Mac: copy the whole library out, to keep a backup.
private struct BackupSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Section {
            if let progress = model.exportProgress, !progress.isFinished {
                HStack(spacing: 12) {
                    ProgressView(value: progress.fraction)
                        .tint(Theme.accent)
                    Text("\(progress.done) of \(progress.total)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Button("Stop") { model.cancelExport() }
                }
            } else {
                Button("Export Library as Zip…", systemImage: "doc.zipper") {
                    model.chooseExport(of: model.tracks, kind: .zip)
                }
                Button("Export Library to Folder…", systemImage: "folder") {
                    model.chooseExport(of: model.tracks, kind: .files)
                }
            }
        } header: {
            Text("Backup")
        } footer: {
            Text("Every song is copied exactly as Cadence keeps it, with no conversion, so nothing is lost. To restore, add the files back with File → Add Files and Folders.")
        }
        .disabled(model.tracks.isEmpty && model.exportProgress == nil)
    }
}
#endif

private struct PlaybackSection: View {
    @Environment(AppModel.self) private var model
    @State private var showingEqualiser = false
    @State private var showingConcert = false
    @State private var showingVocalIsolation = false

    var body: some View {
        Section {
            Button {
                showingEqualiser = true
            } label: {
                LabeledContent("Equaliser") {
                    Text(model.player.equaliser.isOn ? (model.player.equaliser.preset?.name ?? "Your own curve") : "Off")
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $showingEqualiser) {
                EqualiserView().environment(model)
            }
            Button {
                showingConcert = true
            } label: {
                LabeledContent("Concert Mode") {
                    Text(model.player.concert.isOn ? model.player.concert.venue.name : "Off")
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $showingConcert) {
                ConcertView().environment(model)
            }
            Button {
                showingVocalIsolation = true
            } label: {
                LabeledContent("Vocals Only") {
                    Text(model.player.vocalIsolation.isOn ? model.player.vocalIsolation.preset.name : "Off")
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $showingVocalIsolation) {
                VocalIsolationView().environment(model)
            }
            Toggle("Even Out Volume", isOn: Binding(
                get: { model.settings.normaliseVolume },
                set: { model.setLevelVolume($0) }
            ))
        } header: {
            Text("Playback")
        } footer: {
            Text("Songs follow each other without a gap. Even Out Volume plays every song at about the same loudness, measured once per song on this device.")
        }
    }
}
