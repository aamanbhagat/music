import Foundation
import Observation

/// Rules for keeping recent search queries tidy and bounded.
public enum SearchHistory {
    public static let maxCount = 20

    /// Returns `history` with `query` placed first, deduplicated
    /// case-insensitively and capped at `maxCount`. Empty queries are ignored.
    public static func record(_ query: String, in history: [String], maxCount: Int = maxCount) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxCount > 0 else { return history }
        var updated = [trimmed]
        for existing in history where existing.caseInsensitiveCompare(trimmed) != .orderedSame {
            updated.append(existing)
            if updated.count == maxCount { break }
        }
        return updated
    }

    /// Returns `history` without any entry matching `query` case-insensitively.
    public static func remove(_ query: String, from history: [String]) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return history.filter { $0.caseInsensitiveCompare(trimmed) != .orderedSame }
    }
}

/// User preferences, stored in `UserDefaults`.
@MainActor
@Observable
public final class AppSettings {
    private let defaults: UserDefaults

    /// Path to yt-dlp chosen by the user. Empty means "find it for me".
    public var downloaderPath: String { didSet { defaults.set(downloaderPath, forKey: Keys.downloaderPath) } }
    /// JavaScript runtime for yt-dlp (`deno`, or `deno:/path`). Empty means auto.
    public var jsRuntime: String { didSet { defaults.set(jsRuntime, forKey: Keys.jsRuntime) } }
    /// Browser to borrow a signed-in session from. Empty means none.
    public var cookiesBrowser: String { didSet { defaults.set(cookiesBrowser, forKey: Keys.cookiesBrowser) } }
    /// Even out loudness differences between songs.
    public var normaliseVolume: Bool { didSet { defaults.set(normaliseVolume, forKey: Keys.normaliseVolume) } }
    /// Tone controls.
    public var equaliser: Equaliser {
        didSet {
            if let data = try? JSONEncoder().encode(equaliser) { defaults.set(data, forKey: Keys.equaliser) }
        }
    }
    /// Concert mode and the venue it plays in.
    public var concert: Concert {
        didSet {
            if let data = try? JSONEncoder().encode(concert) { defaults.set(data, forKey: Keys.concert) }
        }
    }
    /// Real-time vocal isolation settings.
    public var vocalIsolation: VocalIsolation {
        didSet {
            if let data = try? JSONEncoder().encode(vocalIsolation) {
                defaults.set(data, forKey: Keys.vocalIsolation)
            }
        }
    }
    /// Mac: output volume, 0 to 1.
    public var volume: Float { didSet { defaults.set(volume, forKey: Keys.volume) } }
    /// Mac: let paired iPhones sync with this library.
    public var shareWithPhone: Bool { didSet { defaults.set(shareWithPhone, forKey: Keys.shareWithPhone) } }
    /// iPhone: sync by itself when the app opens.
    public var syncWhenOpened: Bool { didSet { defaults.set(syncWhenOpened, forKey: Keys.syncWhenOpened) } }
    /// When the helper programs were last checked for updates.
    public var lastToolCheck: Date? {
        didSet { defaults.set(lastToolCheck?.timeIntervalSince1970, forKey: Keys.lastToolCheck) }
    }
    /// Recent library searches, newest first.
    public var searchHistory: [String] {
        didSet { defaults.set(searchHistory, forKey: Keys.searchHistory) }
    }

    /// Mac: whether Cadence keeps an item in the menu bar (and so keeps
    /// running with its window closed). Read by the app's scenes directly.
    public nonisolated static let menuBarKey = "showInMenuBar"

    private enum Keys {
        static let downloaderPath = "downloaderPath"
        static let jsRuntime = "jsRuntime"
        static let cookiesBrowser = "cookiesBrowser"
        static let normaliseVolume = "normaliseVolume"
        static let equaliser = "equaliser"
        static let concert = "concert"
        static let vocalIsolation = "vocalIsolation"
        static let volume = "volume"
        static let shareWithPhone = "shareWithPhone"
        static let syncWhenOpened = "syncWhenOpened"
        static let lastToolCheck = "lastToolCheck"
        static let searchHistory = "searchHistory"
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        downloaderPath = defaults.string(forKey: Keys.downloaderPath) ?? ""
        jsRuntime = defaults.string(forKey: Keys.jsRuntime) ?? ""
        cookiesBrowser = defaults.string(forKey: Keys.cookiesBrowser) ?? ""
        normaliseVolume = defaults.object(forKey: Keys.normaliseVolume) as? Bool ?? true
        equaliser = defaults.data(forKey: Keys.equaliser)
            .flatMap { try? JSONDecoder().decode(Equaliser.self, from: $0) }
            .map { Equaliser(isOn: $0.isOn, gains: $0.gains) } ?? Equaliser()
        concert = defaults.data(forKey: Keys.concert)
            .flatMap { try? JSONDecoder().decode(Concert.self, from: $0) } ?? Concert()
        vocalIsolation = defaults.data(forKey: Keys.vocalIsolation)
            .flatMap { try? JSONDecoder().decode(VocalIsolation.self, from: $0) } ?? VocalIsolation()
        volume = defaults.object(forKey: Keys.volume) as? Float ?? 1
        shareWithPhone = defaults.bool(forKey: Keys.shareWithPhone)
        syncWhenOpened = defaults.object(forKey: Keys.syncWhenOpened) as? Bool ?? true
        lastToolCheck = (defaults.object(forKey: Keys.lastToolCheck) as? Double).map(Date.init(timeIntervalSince1970:))
        searchHistory = defaults.stringArray(forKey: Keys.searchHistory) ?? []
    }

    /// Places a command-line tool is commonly installed on a Mac.
    nonisolated static let toolDirectories = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/opt/local/bin",
        "\(NSHomeDirectory())/.local/bin",
        "\(NSHomeDirectory())/.deno/bin",
    ]

    nonisolated static func findTool(_ name: String, in directories: [String] = toolDirectories) -> String? {
        directories
            .map { "\($0)/\(name)" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The yt-dlp to use: the user's choice if it exists, then the copy
    /// Cadence installed itself, then one found on the system.
    public func resolvedDownloaderPath(managed: String? = nil) -> String? {
        if !downloaderPath.isEmpty, FileManager.default.isExecutableFile(atPath: downloaderPath) {
            return downloaderPath
        }
        if let managed, FileManager.default.isExecutableFile(atPath: managed) {
            return managed
        }
        return AppSettings.findTool("yt-dlp")
    }

    /// The JavaScript runtime argument for yt-dlp, if one can be found.
    public func resolvedJSRuntime(managed: String? = nil) -> String? {
        if !jsRuntime.isEmpty { return jsRuntime }
        if let managed, FileManager.default.isExecutableFile(atPath: managed) { return "deno:\(managed)" }
        if let deno = AppSettings.findTool("deno") { return "deno:\(deno)" }
        if let node = AppSettings.findTool("node") { return "node:\(node)" }
        return nil
    }
}
