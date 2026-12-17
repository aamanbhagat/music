import Foundation

/// A link shared to Cadence from another app.
public struct SharedLink: Codable, Equatable, Sendable {
    public var id: String
    public var url: String
    public var wholePlaylist: Bool
    public var sharedAt: Date

    public init(url: String, wholePlaylist: Bool, id: String = UUID().uuidString, sharedAt: Date = Date()) {
        self.id = id
        self.url = url
        self.wholePlaylist = wholePlaylist
        self.sharedAt = sharedAt
    }
}

/// Finding the YouTube link in whatever another app shares.
public enum LinkFinder {
    private static let hosts = ["youtube.com", "youtu.be", "youtube-nocookie.com"]

    /// Whether `url` points at YouTube or YouTube Music.
    public static func isYouTube(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased()
        else { return false }
        return hosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// The first YouTube link in `text`, which may be a bare link or a
    /// sentence with a link in it ("Check this out: https://youtu.be/…").
    public static func firstYouTubeLink(in text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), isYouTube(url) { return url }
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        for match in detector.matches(in: trimmed, range: range) {
            if let url = match.url, isYouTube(url) { return url }
        }
        return nil
    }

    /// A song opened inside a playlist (`watch?v=…&list=…`): the user can
    /// choose between the one song and the whole playlist.
    public static func isSongInPlaylist(_ url: URL) -> Bool {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let hasList = items.contains { $0.name == "list" && !($0.value ?? "").isEmpty }
        let hasVideo = items.contains { $0.name == "v" } || url.host?.lowercased().hasSuffix("youtu.be") == true
        return hasList && hasVideo
    }
}

/// `cadence://add?url=…&playlist=1`, the way a share hands a link to the app.
public enum CadenceURL {
    /// Opens the app to pick up what waits in the shared inbox.
    public static let inbox = URL(string: "cadence://inbox")!

    public static func add(_ link: String, wholePlaylist: Bool) -> URL {
        var components = URLComponents()
        components.scheme = "cadence"
        components.host = "add"
        components.queryItems = [
            URLQueryItem(name: "url", value: link),
            URLQueryItem(name: "playlist", value: wholePlaylist ? "1" : "0"),
        ]
        return components.url!
    }

    /// The link and choice in a `cadence://add` URL. Any other URL (a link
    /// dropped on the window) is taken as the link itself.
    public static func parse(_ url: URL) -> (link: String, wholePlaylist: Bool)? {
        guard url.scheme?.lowercased() == "cadence" else {
            return (url.absoluteString, true)
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let link = items.first(where: { $0.name == "url" })?.value, !link.isEmpty else { return nil }
        let playlist = items.first(where: { $0.name == "playlist" })?.value
        return (link, playlist != "0")
    }
}
