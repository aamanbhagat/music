import CadenceShared
import SwiftUI

/// What happened to a shared link.
enum ShareOutcome {
    /// Kept; the message says where it went.
    case saved(String)
    case failed(String)
}

/// The sheet shown in the share menu: the link, the song-or-playlist choice,
/// and Add.
struct ShareView: View {
    let load: () async -> URL?
    let add: (_ link: String, _ wholePlaylist: Bool) -> ShareOutcome
    let close: () -> Void
    /// Offered after saving, where the app can be opened.
    var openApp: (() -> Void)?

    private enum Phase {
        case loading
        case ready(URL)
        case noLink
        case done(ShareOutcome)
    }

    @State private var phase = Phase.loading
    @State private var wholePlaylist = true

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Add to Cadence")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar { toolbar }
        }
        .tint(Color(red: 0.13, green: 0.62, blue: 0.64))
        .task {
            if let url = await load() {
                phase = .ready(url)
            } else {
                phase = .noLink
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .loading:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .noLink:
            ContentUnavailableView(
                "No YouTube Link", systemImage: "link.badge.plus",
                description: Text("Share a song or playlist from YouTube or YouTube Music.")
            )
        case .ready(let url):
            Form {
                Section {
                    Label {
                        Text(url.absoluteString)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    } icon: {
                        Image(systemName: "music.note")
                    }
                } footer: {
                    Text(footer)
                }
                if LinkFinder.isSongInPlaylist(url) {
                    Section {
                        Toggle("Add the whole playlist", isOn: $wholePlaylist)
                    } footer: {
                        Text("This link is a song inside a playlist.")
                    }
                }
            }
            .formStyle(.grouped)
        case .done(let outcome):
            VStack(spacing: 14) {
                switch outcome {
                case .saved(let message):
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 48))
                        .foregroundStyle(.tint)
                    Text(message).multilineTextAlignment(.center)
                    if let openApp {
                        Button("Open Cadence", action: openApp).buttonStyle(.glass)
                    }
                case .failed(let message):
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(.orange)
                    Text(message).multilineTextAlignment(.center)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        switch phase {
        case .done:
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", action: close)
            }
        case .ready(let url):
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", action: close)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Add") {
                    let playlist = LinkFinder.isSongInPlaylist(url) ? wholePlaylist : true
                    phase = .done(add(url.absoluteString, playlist))
                }
            }
        case .loading, .noLink:
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", action: close)
            }
        }
    }

    private var footer: String {
        #if os(iOS)
        "Only the audio is downloaded, by your Mac, the next time this iPhone syncs with it."
        #else
        "Only the audio is downloaded, once, at the best quality offered."
        #endif
    }
}
