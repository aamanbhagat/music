import Foundation
import Observation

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

    private enum Keys {
        static let downloaderPath = "downloaderPath"
        static let jsRuntime = "jsRuntime"
        static let cookiesBrowser = "cookiesBrowser"
        static let normaliseVolume = "normaliseVolume"
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        downloaderPath = defaults.string(forKey: Keys.downloaderPath) ?? ""
        jsRuntime = defaults.string(forKey: Keys.jsRuntime) ?? ""
        cookiesBrowser = defaults.string(forKey: Keys.cookiesBrowser) ?? ""
        normaliseVolume = defaults.bool(forKey: Keys.normaliseVolume)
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

    /// The yt-dlp to use: the user's choice if it exists, else the first one found.
    public func resolvedDownloaderPath() -> String? {
        if !downloaderPath.isEmpty, FileManager.default.isExecutableFile(atPath: downloaderPath) {
            return downloaderPath
        }
        return AppSettings.findTool("yt-dlp")
    }

    /// The JavaScript runtime argument for yt-dlp, if one can be found.
    public func resolvedJSRuntime() -> String? {
        if !jsRuntime.isEmpty { return jsRuntime }
        if let deno = AppSettings.findTool("deno") { return "deno:\(deno)" }
        if let node = AppSettings.findTool("node") { return "node:\(node)" }
        return nil
    }
}
