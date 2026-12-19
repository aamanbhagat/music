import CoreBindings
import SwiftUI
import UniformTypeIdentifiers

/// The top of the interface. Opens the library, then shows the tab layout
/// on iPhone or the sidebar layout on Mac.
public struct RootView: View {
    @State private var model: AppModel?
    @State private var failure: String?
    @State private var pendingURLs: [URL] = []

    public init() {}

    public var body: some View {
        Group {
            if let model {
                MainView()
                    .environment(model)
            } else if let failure {
                ContentUnavailableView(
                    "Could Not Open Library", systemImage: "exclamationmark.triangle",
                    description: Text(failure)
                )
            } else {
                ProgressView()
            }
        }
        .tint(Theme.accent)
        .preferredColorScheme(DemoMode.screen != nil && DemoMode.prefersDark ? .dark : nil)
        // A share or a link may open the app before the library is ready;
        // keep it until then.
        .onOpenURL { url in
            if let model { model.open(url) } else { pendingURLs.append(url) }
        }
        .task {
            guard model == nil else { return }
            do {
                let opened = try SharedModel.opened()
                model = opened
                for url in pendingURLs { opened.open(url) }
                pendingURLs = []
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

private struct MainView: View {
    @Environment(AppModel.self) private var model
    @State private var showingAddLink = false
    @Environment(\.scenePhase) private var scenePhase
    @Namespace private var playerSpace

    var body: some View {
        @Bindable var model = model
        layout
            .safeAreaInset(edge: .top, spacing: 0) {
                ToolsBanner().frame(maxWidth: .infinity)
            }
            .animation(.smooth, value: model.toolsActivity)
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    model.importSharedLinks()
                    model.syncIfDue()
                }
            }
            .task {
                model.importSharedLinks()
                model.syncIfDue()
            }
            .sheet(isPresented: $showingAddLink) {
                AddLinkSheet().environment(model)
            }
            #if os(iOS)
            .fullScreenCover(isPresented: $model.showingNowPlaying) {
                NowPlayingView(
                    pane: DemoMode.pane, showingEqualiser: DemoMode.screen == "equaliser",
                    showingConcert: DemoMode.screen == "concert"
                )
                    .environment(model)
                    .navigationTransition(.zoom(sourceID: "now-playing", in: playerSpace))
            }
            #else
            // The Mac player takes over the whole window.
            .overlay {
                if model.showingNowPlaying {
                    NowPlayingView(
                    pane: DemoMode.pane, showingEqualiser: DemoMode.screen == "equaliser",
                    showingConcert: DemoMode.screen == "concert"
                )
                        .environment(model)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.spring(duration: 0.45, bounce: 0.12), value: model.showingNowPlaying)
            #endif
            .toasts(model)
            .noticeAlert($model.notice)
            .sheet(isPresented: Binding(
                get: { model.importProgress != nil },
                set: { if !$0 { model.dismissImport() } }
            )) {
                ImportSheet().environment(model)
            }
            .sheet(isPresented: Binding(
                get: { model.exportProgress != nil },
                set: { if !$0 { model.dismissExport() } }
            )) {
                ExportSheet().environment(model)
            }
            #if os(macOS)
            .fileImporter(
                isPresented: $model.showingImporter,
                allowedContentTypes: MainView.musicTypes,
                allowsMultipleSelection: true
            ) { result in
                if case .success(let urls) = result { model.importMusic(from: urls) }
            }
            #endif
            // A link, or music files and folders, dropped on the window.
            .dropDestination(for: URL.self) { urls, _ in
                let files = urls.filter(\.isFileURL)
                if !files.isEmpty { model.importMusic(from: files) }
                for url in urls where !url.isFileURL { model.addLink(url.absoluteString, wholePlaylist: true) }
                return !urls.isEmpty
            }
    }

    /// What the file chooser offers: audio, folders, and the formats the
    /// system may not know as audio.
    static let musicTypes: [UTType] = {
        let extras = ["opus", "ogg", "oga", "mka", "weba", "flac", "m4a", "aiff"].compactMap {
            UTType(filenameExtension: $0)
        }
        return [.audio, .folder] + extras
    }()

    #if os(iOS)
    @State private var tab: AppTab = DemoMode.screen == "library" ? .library : .listen
    @State private var searchFocusTrigger = 0

    private var layout: some View {
        TabView(selection: $tab) {
            Tab("Listen", systemImage: "waveform", value: AppTab.listen) {
                NavigationStack {
                    HomeView(showingAddLink: $showingAddLink)
                        .libraryDestinations()
                        .toolbar {
                            syncLink
                            settingsLink
                        }
                }
            }
            Tab("Library", systemImage: "square.stack.fill", value: AppTab.library) {
                NavigationStack {
                    LibraryView().libraryDestinations()
                }
            }
            Tab(value: AppTab.search, role: .search) {
                NavigationStack {
                    SearchView(focusTrigger: searchFocusTrigger)
                }
            }
        }
        .onChange(of: tab) { _, newTab in
            if newTab == .search { searchFocusTrigger += 1 }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .tabViewBottomAccessory {
            MiniPlayerView(namespace: playerSpace)
        }
    }

    private var syncLink: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            NavigationLink {
                SyncView()
            } label: {
                Label("Mac", systemImage: model.isSyncing ? "arrow.triangle.2.circlepath.circle.fill" : "arrow.triangle.2.circlepath")
                    .symbolEffect(.pulse, isActive: model.isSyncing)
            }
        }
    }

    private var settingsLink: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            NavigationLink {
                SettingsView()
            } label: {
                Label("Settings", systemImage: "gearshape")
            }
        }
    }
    #else
    @State private var selection: SidebarItem? = SidebarItem.first
    @State private var searchFocusTrigger = 0

    private var layout: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section {
                    Label("Listen", systemImage: "waveform").tag(SidebarItem.listen)
                    Label("Search", systemImage: "magnifyingglass").tag(SidebarItem.search)
                }
                Section("Library") {
                    Label("Songs", systemImage: "music.note").tag(SidebarItem.songs)
                    Label("Albums", systemImage: "square.stack").tag(SidebarItem.albums)
                    Label("Artists", systemImage: "music.microphone").tag(SidebarItem.artists)
                    Label("Favourites", systemImage: "heart").tag(SidebarItem.favourites)
                    Label("Downloads", systemImage: "arrow.down.circle")
                        .badge(model.activeJobCount)
                        .tag(SidebarItem.downloads)
                }
                Section("Playlists") {
                    ForEach(model.playlists) { playlist in
                        Label(playlist.name, systemImage: playlist.followed ? "arrow.triangle.2.circlepath" : "music.note.list")
                            .tag(SidebarItem.playlist(playlist.id))
                            // Drop songs here to add them.
                            .dropDestination(for: String.self) { ids, _ in
                                let dropped = model.tracks.filter { ids.contains($0.id) }
                                for track in dropped { model.add(track, to: playlist) }
                                return !dropped.isEmpty
                            }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 220)
            .toolbar {
                ToolbarItem {
                    Menu("Add Music", systemImage: "plus") {
                        Button("Add YouTube Link…", systemImage: "link") { showingAddLink = true }
                            .keyboardShortcut("n")
                        Button("Add Files and Folders…", systemImage: "folder") { model.showingImporter = true }
                    }
                }
            }
        } detail: {
            NavigationStack {
                detail.libraryDestinations()
            }
            .id(selection)
            .safeAreaInset(edge: .bottom) {
                DeckView()
                    .frame(maxWidth: 860)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.horizontal)
                    .padding(.bottom, 10)
            }
        }
        .onChange(of: selection) { _, newSelection in
            if newSelection == .search { searchFocusTrigger += 1 }
        }
        .toolbar(model.showingNowPlaying ? .hidden : .automatic, for: .windowToolbar)
        .frame(minWidth: 860, minHeight: 560)
    }

    @ViewBuilder private var detail: some View {
        switch selection ?? .listen {
        case .listen: HomeView(showingAddLink: $showingAddLink)
        case .search: SearchView(focusTrigger: searchFocusTrigger)
        case .songs: SongsView()
        case .albums: AlbumsView()
        case .artists: ArtistsView()
        case .favourites: FavouritesView()
        case .downloads: DownloadsView(showingAddLink: $showingAddLink)
        case .playlist(let id): PlaylistDetailView(playlistID: id)
        }
    }
    #endif
}

#if os(iOS)
private enum AppTab: Hashable {
    case listen, library, search
}
#endif

#if os(macOS)
private enum SidebarItem: Hashable {
    case listen, search, songs, albums, artists, favourites, downloads
    case playlist(String)

    /// The page the window opens on (the demo can ask for another).
    static var first: SidebarItem {
        switch DemoMode.screen {
        case "downloads": .downloads
        case "songs": .songs
        case "search": .search
        default: .listen
        }
    }
}

/// The Mac settings window.
public struct SettingsScene: View {
    @State private var model: AppModel?

    public init() {}

    public var body: some View {
        Group {
            if let model {
                SettingsView().environment(model)
            } else {
                ProgressView()
            }
        }
        .frame(width: 520, height: 680)
        .task {
            // The main window normally opens the library first.
            if SharedModel.current == nil {
                SharedModel.current = try? AppModel(libraryDirectory: AppModel.defaultLibraryDirectory())
            }
            model = SharedModel.current
        }
    }
}
#endif

/// The one model instance, so secondary windows (Mac settings) see the same
/// library and player as the main window.
@MainActor
enum SharedModel {
    static var current: AppModel?

    /// The model, opening the library if nothing has yet: the main window
    /// usually does, but Siri can ask for music with no window open.
    static func opened() throws -> AppModel {
        if let current { return current }
        let model = try DemoMode.model() ?? AppModel(libraryDirectory: AppModel.defaultLibraryDirectory())
        current = model
        return model
    }
}
