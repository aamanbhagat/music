import CoreBindings
import SwiftUI

// MARK: - Mac: helper programs

/// Shown while Cadence sets up or updates its helper programs.
struct ToolsBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let activity = model.toolsActivity {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(activity).font(.callout)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
            .padding(.top, 6)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

#if os(macOS)
/// The Mac's downloader: installed and kept up to date by the app.
struct DownloaderSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Section {
            LabeledContent("Status") {
                if let activity = model.toolsActivity {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(activity)
                    }
                } else if let version = model.downloaderVersion {
                    Label("Ready · yt-dlp \(version)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Label("Not installed", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
            if let deno = model.toolStatus?.denoVersion {
                LabeledContent("JavaScript runtime", value: "Deno \(deno)")
            }
            if let problem = model.toolsProblem {
                Text(problem).font(.footnote).foregroundStyle(.red)
            }
            Button(model.downloaderVersion == nil ? "Install Downloader" : "Check for Updates") {
                model.installHelperTools(update: true)
            }
            .disabled(model.toolsActivity != nil)
            DisclosureGroup("Advanced") {
                TextField("yt-dlp location", text: $settings.downloaderPath, prompt: Text("Installed by Cadence"))
                TextField("JavaScript runtime", text: $settings.jsRuntime, prompt: Text("Installed by Cadence"))
                TextField("Use sign-in from browser", text: $settings.cookiesBrowser, prompt: Text("None (e.g. safari, chrome)"))
                Button("Apply") { model.applyDownloaderSettings() }
            }
        } header: {
            Text("Downloader")
        } footer: {
            Text("Cadence installs yt-dlp and a JavaScript runtime by itself, checks them against the publishers' checksums and keeps them up to date. You do not need Homebrew. A browser sign-in is only needed for higher bitrates on a paid account.")
        }
    }
}

/// Share the library with paired iPhones.
struct PhoneSharingSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let sharing = Binding(
            get: { model.settings.shareWithPhone },
            set: { on in
                model.settings.shareWithPhone = on
                if on { model.startSharing() } else { model.stopSharing() }
            }
        )
        Section {
            Toggle("Share with iPhone", isOn: sharing)
            if model.settings.shareWithPhone, let hub = model.hubInfo {
                LabeledContent("Address") {
                    Text(hub.address.map { "\($0):\(hub.port)" } ?? "Port \(hub.port)")
                        .textSelection(.enabled)
                        .monospacedDigit()
                }
            }
            if let code = model.pairingCode {
                VStack(spacing: 6) {
                    Text("Type this code on your iPhone")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text(code.code.map(String.init).joined(separator: " "))
                        .font(.system(size: 34, weight: .semibold, design: .monospaced))
                        .textSelection(.enabled)
                    Text("Valid for \(max(0, Int(code.expiresInSecs) / 60 + 1)) min")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Cancel") { model.cancelPairing() }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            } else {
                Button("Pair a New iPhone…") { model.beginPairing() }
            }
            ForEach(model.pairedDevices, id: \.id) { device in
                LabeledContent {
                    Button("Remove", role: .destructive) { model.removePairedDevice(device) }
                        .buttonStyle(.borderless)
                } label: {
                    VStack(alignment: .leading) {
                        Text(device.name)
                        Text(device.lastSeenAt.map { "Last synced \(SyncText.ago(ms: $0))" } ?? "Not synced yet")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("iPhone")
        } footer: {
            Text("Your iPhone gets songs from this Mac over your home Wi-Fi, so syncing uses no internet data. Anyone on the same network cannot sync without the pairing code, but the music travels unencrypted, so only use this on a network you trust. macOS asks to allow incoming connections the first time.")
        }
    }
}
#endif

// MARK: - iPhone: syncing with the Mac

#if os(iOS)
/// Connect to the Mac, sync, and choose what to keep.
struct SyncView: View {
    @Environment(AppModel.self) private var model
    @State private var finder = ComputerFinder()

    var body: some View {
        List {
            if let peer = model.syncPeer {
                PairedSections(peer: peer)
            } else {
                PairingSections(finder: finder)
            }
        }
        .navigationTitle("Mac")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            model.reloadSyncState()
            finder.start()
        }
        .onDisappear { finder.stop() }
    }
}

private struct PairTarget: Identifiable {
    var name: String
    var host: String
    var port: UInt16
    var id: String { "\(host):\(port)" }
}

private struct PairingSections: View {
    @Environment(AppModel.self) private var model
    let finder: ComputerFinder
    @State private var target: PairTarget?
    @State private var address = ""

    var body: some View {
        Group { sections }
            .sheet(item: $target) { target in
                PairCodeSheet(target: target).environment(model)
            }
    }

    @ViewBuilder private var sections: some View {
        Section {
            ForEach(finder.computers) { computer in
                Button {
                    target = PairTarget(name: computer.name, host: computer.host, port: computer.port)
                } label: {
                    HStack {
                        Label(computer.name, systemImage: "laptopcomputer")
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.tertiary)
                    }
                }
                .tint(.primary)
            }
            if finder.computers.isEmpty {
                if finder.blocked {
                    Label("Allow Local Network access for Cadence in Settings → Privacy & Security → Local Network.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                } else {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Looking for your Mac…").foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("Your Mac")
        } footer: {
            Text("On the Mac, open Cadence, go to Settings and turn on Share with iPhone. Both devices need to be on the same Wi-Fi.")
        }
        Section {
            TextField("192.168.1.20:51423", text: $address)
                .keyboardType(.numbersAndPunctuation)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Continue") { continueWithAddress() }
                .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
        } header: {
            Text("Or type its address")
        } footer: {
            Text("The address is shown under Share with iPhone in the Mac's Settings.")
        }
    }

    private func continueWithAddress() {
        let text = address.trimmingCharacters(in: .whitespaces)
        guard let colon = text.lastIndex(of: ":"),
              let port = UInt16(text[text.index(after: colon)...]),
              colon != text.startIndex
        else {
            model.notice = "Type the address the way the Mac shows it, like 192.168.1.20:51423."
            return
        }
        target = PairTarget(name: "your Mac", host: String(text[..<colon]), port: port)
    }
}

private struct PairCodeSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let target: PairTarget
    @State private var code = ""
    @State private var working = false
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("000000", text: $code)
                        .keyboardType(.numberPad)
                        .font(.system(size: 30, weight: .semibold, design: .monospaced))
                        .multilineTextAlignment(.center)
                        .focused($focused)
                        .onChange(of: code) { _, value in
                            code = String(value.filter(\.isNumber).prefix(6))
                        }
                } footer: {
                    Text("On the Mac, open Cadence → Settings → iPhone and choose Pair a New iPhone. Type the six digits it shows.")
                }
            }
            .navigationTitle("Pair with \(target.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if working {
                        ProgressView()
                    } else {
                        Button("Pair") { pair() }.disabled(code.count != 6)
                    }
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium])
    }

    private func pair() {
        working = true
        Task {
            let ok = await model.pair(host: target.host, port: target.port, code: code)
            working = false
            if ok { dismiss() } else { code = "" }
        }
    }
}

private struct PairedSections: View {
    @Environment(AppModel.self) private var model
    let peer: SyncPeer
    @State private var confirmForget = false
    @State private var editingAddress = false
    @State private var address = ""

    var body: some View {
        Group { sections }
            .confirmationDialog("Forget \(peer.name)?", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Forget", role: .destructive) { model.forgetComputer() }
            }
            .alert("Mac Address", isPresented: $editingAddress) {
                TextField("192.168.1.20:51423", text: $address)
                Button("Save") { saveAddress() }
                Button("Cancel", role: .cancel) {}
            }
    }

    @ViewBuilder private var sections: some View {
        @Bindable var settings = model.settings
        Section {
            LabeledContent("Mac", value: peer.name)
            LabeledContent("Address") {
                Text("\(peer.host):\(peer.port)").monospacedDigit().foregroundStyle(.secondary)
            }
        }
        Section {
            if model.isSyncing {
                VStack(alignment: .leading, spacing: 8) {
                    Text(progressText)
                    if let fraction = progressFraction {
                        ProgressView(value: fraction)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                    Button("Stop", role: .cancel) { model.cancelSync() }
                        .font(.footnote)
                }
            } else {
                Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") { model.syncNow() }
            }
            if let last = model.lastSync, !model.isSyncing {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Last synced \(SyncText.ago(ms: last.at))")
                    Text(SyncText.summary(last)).foregroundStyle(.secondary)
                }
                .font(.footnote)
            }
            if let problem = model.syncProblem, !model.isSyncing {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            if model.queuedLinkCount > 0 {
                Label("\(model.queuedLinkCount) link(s) waiting to be sent to your Mac", systemImage: "tray.and.arrow.up")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } footer: {
            Text("Syncing sends your shared links, favourites and plays to the Mac and brings new songs here. It only works on the same Wi-Fi.")
        }
        Section {
            Picker("Songs", selection: scopeIsAll) {
                Text("Everything").tag(true)
                Text("Chosen playlists").tag(false)
            }
            Picker("Up to", selection: storageLimit) {
                Text("No limit").tag(Int64?.none)
                ForEach([2, 5, 10, 20, 50, 100], id: \.self) { gb in
                    Text("\(gb) GB").tag(Int64?.some(Int64(gb) * 1_000_000_000))
                }
            }
            if !scopeIsAllValue {
                if model.playlists.isEmpty {
                    Text("Sync once to see your playlists here, then choose which to keep.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(model.playlists) { playlist in
                    Button {
                        toggle(playlist.id)
                    } label: {
                        HStack {
                            Text(playlist.name)
                            Spacer()
                            if chosen.contains(playlist.id) {
                                Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                            }
                        }
                    }
                    .tint(.primary)
                }
            }
        } header: {
            Text("Keep on This iPhone")
        } footer: {
            if model.syncStorageLimit != nil {
                Text("When the songs do not all fit, favourites and songs you played recently are kept first. The rest stay on the Mac.")
            }
        }
        Section {
            Toggle("Sync when Cadence opens", isOn: $settings.syncWhenOpened)
        } footer: {
            Text("Cadence also syncs by itself now and then while it is closed, when iOS allows it and the Mac is reachable.")
        }
        Section {
            Button("Change Address…") {
                address = "\(peer.host):\(peer.port)"
                editingAddress = true
            }
            Button("Forget This Mac", role: .destructive) { confirmForget = true }
        } footer: {
            Text("Songs already on this iPhone stay after you forget the Mac.")
        }
    }

    private var chosen: [String] {
        if case .playlists(let ids) = model.syncScope { return ids }
        return []
    }

    private var scopeIsAllValue: Bool {
        if case .all = model.syncScope { return true }
        return false
    }

    private var storageLimit: Binding<Int64?> {
        Binding(get: { model.syncStorageLimit }, set: { model.setSyncStorageLimit($0) })
    }

    private var scopeIsAll: Binding<Bool> {
        Binding(
            get: { scopeIsAllValue },
            set: { all in model.setSyncScope(all ? .all : .playlists(ids: model.playlists.map(\.id))) }
        )
    }

    private func toggle(_ id: String) {
        var ids = chosen
        if let index = ids.firstIndex(of: id) { ids.remove(at: index) } else { ids.append(id) }
        model.setSyncScope(.playlists(ids: ids))
    }

    private func saveAddress() {
        let text = address.trimmingCharacters(in: .whitespaces)
        guard let colon = text.lastIndex(of: ":"), let port = UInt16(text[text.index(after: colon)...]) else {
            model.notice = "Type the address like 192.168.1.20:51423."
            return
        }
        model.setComputerAddress(host: String(text[..<colon]), port: port)
    }

    private var progressFraction: Double? {
        guard let p = model.syncProgress, p.bytesTotal > 0 else { return nil }
        return min(1, Double(p.bytesDone) / Double(p.bytesTotal))
    }

    private var progressText: String {
        guard let p = model.syncProgress else { return "Connecting…" }
        switch p.phase {
        case .connecting: return "Connecting…"
        case .sending: return "Sending your changes…"
        case .reading: return "Reading the Mac's library…"
        case .downloading:
            let position = min(p.tracksDone + 1, max(p.tracksTotal, 1))
            return "Downloading song \(position) of \(p.tracksTotal) · \(Format.bytes(p.bytesDone)) of \(Format.bytes(p.bytesTotal))"
        case .finishing: return "Finishing…"
        case .done: return "Done"
        }
    }
}
#endif

/// Wording shared by the sync screens.
enum SyncText {
    static func ago(ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        if abs(date.timeIntervalSinceNow) < 45 { return "just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    static func summary(_ s: SyncSummary) -> String {
        if let problem = s.problem { return problem }
        var parts: [String] = []
        if s.added > 0 { parts.append("\(s.added) added") }
        if s.removed > 0 { parts.append("\(s.removed) removed") }
        if s.failed > 0 { parts.append("\(s.failed) could not be fetched") }
        if s.skipped > 0 { parts.append("\(s.skipped) left on the Mac for space") }
        return parts.isEmpty ? "Nothing new" : parts.joined(separator: " · ")
    }
}
