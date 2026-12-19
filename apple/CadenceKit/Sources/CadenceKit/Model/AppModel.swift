import CoreBindings
import Foundation
import Observation

/// Progress of a running download, as last reported by the core.
public struct JobProgress: Equatable, Sendable {
    public var bytesDone: Int64
    public var bytesTotal: Int64?

    public var fraction: Double? {
        guard let total = bytesTotal, total > 0 else { return nil }
        return min(1, Double(bytesDone) / Double(total))
    }
}

/// A short confirmation that shows briefly and goes away by itself.
public struct Toast: Equatable, Identifiable, Sendable {
    public let id = UUID()
    public var text: String
    public var symbol: String

    public init(_ text: String, symbol: String = "checkmark") {
        self.text = text
        self.symbol = symbol
    }
}

/// Everything the demo mode puts on screen (see `DemoMode`).
struct DemoContent {
    var tracks: [Track]
    var recentlyPlayed: [Track]
    var mostPlayed: [Track]
    var favourites: [Track]
    var albums: [AlbumSummary]
    var artists: [ArtistSummary]
    var playlists: [Playlist]
    var stats: LibraryStats
    var jobs: [Job]
    var progress: [String: JobProgress]
    var lyrics: LyricsInfo
}

/// The app's view of the library. Owns the core, keeps the lists the
/// interface shows up to date, and carries out what the user asks for.
@MainActor
@Observable
public final class AppModel {
    public private(set) var tracks: [Track] = []
    public private(set) var recentlyAdded: [Track] = []
    public private(set) var recentlyPlayed: [Track] = []
    public private(set) var mostPlayed: [Track] = []
    public private(set) var favourites: [Track] = []
    public private(set) var albums: [AlbumSummary] = []
    public private(set) var artists: [ArtistSummary] = []
    public private(set) var playlists: [Playlist] = []
    public private(set) var jobs: [Job] = []
    public private(set) var progress: [String: JobProgress] = [:]
    public private(set) var stats: LibraryStats?
    public private(set) var downloaderVersion: String?

    // Helper programs (Mac): what is installed, and what is happening now.
    public internal(set) var toolStatus: ToolStatus?
    public internal(set) var toolsActivity: String?
    public internal(set) var toolsProblem: String?

    // Sharing with iPhones (Mac).
    public internal(set) var hubInfo: HubInfo?
    public internal(set) var pairingCode: PairingCode?
    public internal(set) var pairedDevices: [PairedDevice] = []

    // Syncing with the Mac (iPhone).
    public internal(set) var syncPeer: SyncPeer?
    public internal(set) var syncScope: SyncScope = .all
    /// iPhone: the most space synced songs may take, in bytes. Nil = no limit.
    public internal(set) var syncStorageLimit: Int64?
    public internal(set) var lastSync: SyncSummary?
    public internal(set) var queuedLinkCount = 0
    public internal(set) var isSyncing = false
    public internal(set) var syncProgress: SyncProgress?
    public internal(set) var syncProblem: String?

    /// Bumped on every library change, so detail screens can reload.
    public private(set) var libraryRevision = 0

    /// A message worth stopping for (something went wrong); cleared when dismissed.
    public var notice: String?
    /// A confirmation of what just happened; goes away by itself.
    public private(set) var toast: Toast?
    /// The full-screen player is open.
    public var showingNowPlaying = false
    /// Mac: the window for choosing music files and folders is open.
    public var showingImporter = false
    /// Music being copied in from files and folders, or the result of the last time.
    public internal(set) var importProgress: ImportProgress?
    @ObservationIgnored var importTask: Task<Void, Never>?
    /// Files and folders chosen while an import was already running.
    @ObservationIgnored var importQueue: [URL] = []
    /// Songs being copied out for a backup, or the result of the last time.
    public internal(set) var exportProgress: ExportProgress?
    @ObservationIgnored var exportTask: Task<Void, Never>?
    /// Showing made-up songs for screenshots; the library is left alone.
    public private(set) var isDemo = false
    @ObservationIgnored var demoLyrics: LyricsInfo?

    public var songSort: TrackSort = .title {
        didSet { if songSort != oldValue { reloadLibrary() } }
    }

    public let core: CadenceCore
    public let player: PlayerEngine
    public let settings: AppSettings

    private let observer: ObserverBridge
    private var libraryReloadPending = false
    private var jobsReloadPending = false
    var lastAutoSync: Date?
    var bonjour: AnyObject?
    @ObservationIgnored let enrichment = EnrichmentState()
    @ObservationIgnored let waveforms: WaveformStore
    @ObservationIgnored private var toastTask: Task<Void, Never>?

    /// Jobs that are waiting, running or failed.
    public var openJobs: [Job] { jobs.filter { $0.state != .done } }

    public var activeJobCount: Int {
        jobs.filter { $0.state == .queued || $0.state == .running }.count
    }

    public init(libraryDirectory: URL, demo: Bool = false) throws {
        let core = try CadenceCore.open(libraryDir: libraryDirectory.path)
        self.core = core
        self.player = PlayerEngine(core: core)
        self.settings = AppSettings()
        self.observer = ObserverBridge()
        self.waveforms = WaveformStore(core: core)
        self.isDemo = demo
        observer.model = self
        core.setObserver(observer: observer)
        player.levelVolume = settings.normaliseVolume
        player.equaliser = settings.equaliser
        player.concert = settings.concert
        player.vocalIsolation = settings.vocalIsolation
        player.volume = settings.volume
        guard !demo else { return }
        reloadLibrary()
        reloadJobs()
        reloadSyncState()
        enrichLibrary()
        #if os(macOS)
        prepareHelperTools()
        if settings.shareWithPhone { startSharing() }
        #endif
    }

    /// The default library location for this platform.
    public static func defaultLibraryDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("Cadence", isDirectory: true)
    }

    // MARK: - Loading

    func run<T: Sendable>(_ work: @escaping @Sendable (CadenceCore) throws -> T, then apply: @escaping @MainActor (T) -> Void) {
        let core = self.core
        Task.detached(priority: .userInitiated) {
            do {
                let value = try work(core)
                await MainActor.run { apply(value) }
            } catch {
                await MainActor.run { [weak self] in self?.notice = error.localizedDescription }
            }
        }
    }

    private struct LibrarySnapshot: Sendable {
        var tracks: [Track]
        var recentlyAdded: [Track]
        var recentlyPlayed: [Track]
        var mostPlayed: [Track]
        var favourites: [Track]
        var albums: [AlbumSummary]
        var artists: [ArtistSummary]
        var playlists: [Playlist]
        var stats: LibraryStats
    }

    /// Show a short confirmation.
    public func say(_ text: String, symbol: String = "checkmark") {
        let toast = Toast(text, symbol: symbol)
        self.toast = toast
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled, self?.toast?.id == toast.id else { return }
            self?.toast = nil
        }
    }

    public func dismissToast() {
        toastTask?.cancel()
        toast = nil
    }

    /// Fill the screens with made-up content (demo mode).
    func install(demo content: DemoContent) {
        tracks = content.tracks
        recentlyAdded = content.tracks
        recentlyPlayed = content.recentlyPlayed
        mostPlayed = content.mostPlayed
        favourites = content.favourites
        albums = content.albums
        artists = content.artists
        playlists = content.playlists
        stats = content.stats
        jobs = content.jobs
        progress = content.progress
        demoLyrics = content.lyrics
        downloaderVersion = "demo"
        libraryRevision += 1
    }

    public func reloadLibrary() {
        guard !isDemo else { return }
        let sort = songSort
        run({ core -> LibrarySnapshot in
            let recentlyPlayed = try core.tracks(sort: .recentlyPlayed, limit: 30, offset: 0)
            let mostPlayed = try core.tracks(sort: .mostPlayed, limit: 30, offset: 0)
            return try LibrarySnapshot(
                tracks: core.tracks(sort: sort, limit: 100_000, offset: 0),
                recentlyAdded: core.tracks(sort: .recentlyAdded, limit: 30, offset: 0),
                recentlyPlayed: recentlyPlayed.filter { $0.lastPlayedAt != nil },
                mostPlayed: mostPlayed.filter { $0.playCount > 0 },
                favourites: core.favourites(),
                albums: core.albums(),
                artists: core.artists(),
                playlists: core.playlists(),
                stats: core.stats()
            )
        }, then: { [weak self] snapshot in
            guard let self else { return }
            self.tracks = snapshot.tracks
            self.recentlyAdded = snapshot.recentlyAdded
            self.recentlyPlayed = snapshot.recentlyPlayed
            self.mostPlayed = snapshot.mostPlayed
            self.favourites = snapshot.favourites
            self.albums = snapshot.albums
            self.artists = snapshot.artists
            self.playlists = snapshot.playlists
            self.stats = snapshot.stats
            self.libraryRevision += 1
            self.player.libraryDidChange(snapshot.tracks)
        })
    }

    public func reloadJobs() {
        guard !isDemo else { return }
        run({ try $0.jobs(onlyOpen: false, limit: 500) }, then: { [weak self] jobs in
            guard let self else { return }
            self.jobs = jobs
            let running = Set(jobs.filter { $0.state == .running }.map(\.id))
            self.progress = self.progress.filter { running.contains($0.key) }
        })
    }

    // Change notifications can arrive in bursts (a playlist of 200 songs);
    // coalesce them into at most a few reloads a second.
    func libraryChanged() {
        guard !libraryReloadPending else { return }
        libraryReloadPending = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            self?.libraryReloadPending = false
            self?.reloadLibrary()
            self?.enrichLibrary()
        }
    }

    func jobsChanged() {
        guard !jobsReloadPending else { return }
        jobsReloadPending = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            self?.jobsReloadPending = false
            self?.reloadJobs()
        }
    }

    func jobProgress(id: String, done: Int64, total: Int64?) {
        progress[id] = JobProgress(bytesDone: done, bytesTotal: total)
    }

    // MARK: - Detail queries

    public func tracks(inPlaylist id: String) async -> [Track] {
        await query { try $0.playlistTracks(playlistId: id) }
    }

    public func tracks(inAlbum album: AlbumSummary) async -> [Track] {
        await query { try $0.albumTracks(album: album.album, artist: album.artist) }
    }

    public func tracks(byArtist artist: String) async -> [Track] {
        await query { try $0.artistTracks(artist: artist) }
    }

    public func search(_ text: String) async -> [Track] {
        await query { try $0.search(query: text, limit: 100) }
    }

    public func recordSearch(_ query: String) {
        let updated = SearchHistory.record(query, in: settings.searchHistory)
        if updated != settings.searchHistory {
            settings.searchHistory = updated
        }
    }

    public func removeSearchHistoryItem(_ query: String) {
        settings.searchHistory = SearchHistory.remove(query, from: settings.searchHistory)
    }

    public func clearSearchHistory() {
        settings.searchHistory = []
    }

    private func query(_ work: @escaping @Sendable (CadenceCore) throws -> [Track]) async -> [Track] {
        let core = self.core
        return await Task.detached(priority: .userInitiated) {
            (try? work(core)) ?? []
        }.value
    }

    // MARK: - Adding music

    /// Queue a shared link and say what happened.
    public func addLink(_ text: String, wholePlaylist: Bool) {
        let link = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !link.isEmpty else { return }
        #if os(iOS)
        queueForComputer(link, wholePlaylist: wholePlaylist)
        return
        #else
        run({ try $0.addLink(link: link, wholePlaylist: wholePlaylist) }, then: { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .queued:
                self.say("Added to downloads", symbol: "arrow.down.circle")
                self.core.startDownloads()
            case .alreadyQueued:
                self.say("Already downloading", symbol: "arrow.down.circle")
            case .alreadyInLibrary(let track):
                self.say("“\(track.title)” is already in your library", symbol: "checkmark.circle")
            }
        })
        #endif
    }

    public func retryFailedDownloads() {
        run({ try $0.retryFailedJobs() }, then: { [weak self] _ in self?.core.startDownloads() })
    }

    /// Try one failed download again.
    public func retry(_ job: Job) {
        let id = job.id
        run({ try $0.retryJob(jobId: id) }, then: { [weak self] _ in self?.core.startDownloads() })
    }

    /// Take one download off the list.
    public func remove(_ job: Job) {
        let id = job.id
        run({ try $0.removeJob(jobId: id) }, then: { [weak self] removed in
            if !removed { self?.say("Still downloading", symbol: "arrow.down.circle") }
        })
    }

    public func clearFinishedDownloads() {
        run({ try $0.clearFinishedJobs() }, then: { _ in })
    }

    public func refreshFollowedPlaylists() {
        run({ try $0.refreshFollowedPlaylists() }, then: { [weak self] count in
            self?.say(
                count == 0 ? "No followed playlists to check" : "Checking \(count) \(count == 1 ? "playlist" : "playlists") for new songs",
                symbol: "arrow.triangle.2.circlepath"
            )
            self?.core.startDownloads()
        })
    }

    // MARK: - Editing

    public func toggleFavourite(_ track: Track) {
        let id = track.id, value = !track.favourite
        run({ try $0.setFavourite(trackId: id, favourite: value) }, then: { _ in })
    }

    /// Queue a song right after the current one, and say so.
    public func playNext(_ track: Track) {
        player.playNext(track)
        say("Plays next", symbol: "text.line.first.and.arrowtriangle.forward")
    }

    /// Queue a song at the end, and say so.
    public func playLater(_ track: Track) {
        player.playLater(track)
        say("Added to the queue", symbol: "text.line.last.and.arrowtriangle.forward")
    }

    public func delete(_ track: Track) {
        player.remove(trackID: track.id)
        let id = track.id
        run({ try $0.deleteTrack(trackId: id) }, then: { _ in })
    }

    public func update(_ track: Track, meta: TrackMeta) {
        let id = track.id
        run({ try $0.updateTrackMeta(trackId: id, meta: meta) }, then: { _ in })
    }

    public func createPlaylist(named name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        run({ _ = try $0.createPlaylist(name: name) }, then: { _ in })
    }

    public func rename(_ playlist: Playlist, to name: String) {
        let id = playlist.id
        run({ try $0.renamePlaylist(playlistId: id, name: name) }, then: { _ in })
    }

    public func delete(_ playlist: Playlist) {
        let id = playlist.id
        run({ try $0.deletePlaylist(playlistId: id) }, then: { _ in })
    }

    public func setFollowed(_ playlist: Playlist, _ followed: Bool) {
        let id = playlist.id
        run({ try $0.setPlaylistFollowed(playlistId: id, followed: followed) }, then: { _ in })
    }

    public func add(_ track: Track, to playlist: Playlist) {
        let playlistID = playlist.id, trackID = track.id
        run({ try $0.addToPlaylist(playlistId: playlistID, trackId: trackID) }, then: { [weak self] _ in
            self?.say("Added to \(playlist.name)", symbol: "text.badge.plus")
        })
    }

    public func setTracks(_ trackIDs: [String], in playlist: Playlist) {
        let id = playlist.id
        run({ try $0.setPlaylistTracks(playlistId: id, trackIds: trackIDs) }, then: { _ in })
    }

    // MARK: - Downloader

    /// Push the current downloader settings to the core and start the queue
    /// if a downloader is available. The downloader is, in order: the one the
    /// user pointed to, the copy Cadence installed itself, one found on the Mac.
    public func applyDownloaderSettings() {
        #if os(macOS)
        run({ $0.toolStatus() }, then: { [weak self] status in
            guard let self else { return }
            self.toolStatus = status
            let config = DownloaderConfig(
                ytDlpPath: self.settings.resolvedDownloaderPath(managed: status.ytdlpPath) ?? "yt-dlp",
                jsRuntime: self.settings.resolvedJSRuntime(managed: status.denoPath),
                cookiesFromBrowser: self.settings.cookiesBrowser.isEmpty ? nil : self.settings.cookiesBrowser
            )
            self.core.setDownloader(config: config)
            self.run({ core -> String? in try? core.downloaderVersion() }, then: { [weak self] version in
                guard let self else { return }
                self.downloaderVersion = version
                if version != nil {
                    self.core.startDownloads()
                    self.fillMissingArtwork()
                }
            })
        })
        #endif
    }
}

/// Receives the core's callbacks (on background threads) and hands them to
/// the model on the main actor.
private final class ObserverBridge: CoreObserver, @unchecked Sendable {
    weak var model: AppModel?

    func libraryChanged() {
        Task { @MainActor [weak self] in self?.model?.libraryChanged() }
    }

    func jobsChanged() {
        Task { @MainActor [weak self] in self?.model?.jobsChanged() }
    }

    func jobProgress(jobId: String, bytesDone: Int64, bytesTotal: Int64?) {
        Task { @MainActor [weak self] in
            self?.model?.jobProgress(id: jobId, done: bytesDone, total: bytesTotal)
        }
    }

    func toolsProgress(tool: String, step: String, bytesDone: Int64) {
        Task { @MainActor [weak self] in
            self?.model?.toolsProgress(tool: tool, step: step, bytesDone: bytesDone)
        }
    }

    func syncProgress(progress: SyncProgress) {
        Task { @MainActor [weak self] in self?.model?.syncProgressChanged(progress) }
    }
}
