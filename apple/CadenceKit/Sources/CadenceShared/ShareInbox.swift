import Foundation

/// Links shared on the iPhone wait here, in the folder the app and its share
/// extension both see (an App Group), until the app picks them up.
///
/// Each link is its own small file, so the extension and the app never write
/// the same file.
public struct ShareInbox: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// The shared inbox, or `nil` when there is no App Group to put it in
    /// (the Mac, or a build signed without the App Groups capability).
    public static func shared(bundle: Bundle = .main) -> ShareInbox? {
        #if os(iOS)
        guard let group = bundle.object(forInfoDictionaryKey: "CadenceAppGroup") as? String,
              !group.isEmpty, !group.contains("$("),
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { return nil }
        return ShareInbox(directory: container.appendingPathComponent("Inbox", isDirectory: true))
        #else
        return nil
        #endif
    }

    public func save(_ link: SharedLink) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(link)
        // Write under a temporary name first, so the app never reads half a file.
        let temporary = directory.appendingPathComponent(".\(link.id).tmp")
        try data.write(to: temporary, options: .atomic)
        try FileManager.default.moveItem(at: temporary, to: file(for: link))
    }

    /// Waiting links, oldest first. Unreadable files are skipped.
    public func pending() -> [SharedLink] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(SharedLink.self, from: Data(contentsOf: $0)) }
            .sorted { $0.sharedAt < $1.sharedAt }
    }

    public func remove(_ link: SharedLink) {
        try? FileManager.default.removeItem(at: file(for: link))
    }

    private func file(for link: SharedLink) -> URL {
        directory.appendingPathComponent("\(link.id).json")
    }
}
