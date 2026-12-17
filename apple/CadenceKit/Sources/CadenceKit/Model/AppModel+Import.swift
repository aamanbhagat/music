import CoreBindings
import Foundation

/// How far copying music in from files and folders has got.
public struct ImportProgress: Equatable, Sendable {
    public struct Problem: Equatable, Identifiable, Sendable {
        public let id = UUID()
        public var name: String
        public var reason: String
    }

    /// Music files found so far.
    public var total = 0
    /// Files dealt with, whatever happened to them.
    public var done = 0
    public var added = 0
    public var alreadyThere = 0
    public var problems: [Problem] = []
    /// The file being copied now.
    public var current = ""
    /// Still looking through folders for music.
    public var isLooking = true
    public var isFinished = false
    public var wasCancelled = false

    public var fraction: Double? {
        total > 0 ? Double(done) / Double(total) : nil
    }

    /// One line saying how it went.
    public var summary: String {
        if total == 0 { return isFinished ? "No music found" : "Looking for music" }
        var parts: [String] = []
        if added > 0 { parts.append(added == 1 ? "1 song added" : "\(added) songs added") }
        if alreadyThere > 0 { parts.append("\(alreadyThere) already in your library") }
        if !problems.isEmpty { parts.append(problems.count == 1 ? "1 skipped" : "\(problems.count) skipped") }
        return parts.isEmpty ? "Starting" : parts.joined(separator: ", ")
    }
}

// Music you already have: files and whole folders. Each file is copied
// into the library (the original is left alone) and named from its tags,
// or from its file name when it has none.

extension AppModel {
    /// Copy music from files and folders into the library. Mac only: the
    /// iPhone gets its songs from the Mac, and anything added on the phone
    /// would be removed again at the next sync.
    public func importMusic(from urls: [URL]) {
        #if os(iOS)
        notice = "Songs are added on the Mac. They reach this iPhone when the two sync."
        #else
        guard !urls.isEmpty else { return }
        if let running = importProgress, !running.isFinished {
            // Several files opened at once arrive one by one: join them to the same import.
            importQueue.append(contentsOf: urls)
            return
        }
        importProgress = ImportProgress()
        importQueue = urls
        importTask = Task { [weak self] in
            await self?.runImport()
        }
        #endif
    }

    /// Stop after the song being copied.
    public func cancelImport() {
        importTask?.cancel()
    }

    /// Close the import window once it is finished.
    public func dismissImport() {
        guard importProgress?.isFinished != false else { return }
        importProgress = nil
    }

    private func runImport() async {
        let core = self.core
        var reached: [URL] = []
        defer {
            for url in reached { url.stopAccessingSecurityScopedResource() }
        }

        while !importQueue.isEmpty, !Task.isCancelled {
            let batch = importQueue
            importQueue = []
            // Files picked in the open panel are only readable once access is asked for.
            for url in batch where url.startAccessingSecurityScopedResource() { reached.append(url) }

            importProgress?.isLooking = true
            let paths = batch.map(\.path)
            let files = await Task.detached(priority: .userInitiated) { core.findMusic(paths: paths) }.value
            importProgress?.total += files.count
            importProgress?.isLooking = false

            var sinceReload = 0
            for file in files {
                if Task.isCancelled { break }
                let name = URL(fileURLWithPath: file).lastPathComponent
                importProgress?.current = name
                let result = await Task.detached(priority: .userInitiated) {
                    Result { try core.importFile(path: file) }
                }.value
                switch result {
                case .success(.added):
                    importProgress?.added += 1
                    sinceReload += 1
                case .success(.alreadyInLibrary):
                    importProgress?.alreadyThere += 1
                case .success(.unsupported(let reason)), .success(.failed(let reason)):
                    importProgress?.problems.append(.init(name: name, reason: reason))
                case .failure(let error):
                    importProgress?.problems.append(.init(name: name, reason: error.localizedDescription))
                }
                importProgress?.done += 1
                // New songs appear while the rest are still being copied.
                if sinceReload >= 15 {
                    sinceReload = 0
                    reloadLibrary()
                }
            }
        }

        let cancelled = Task.isCancelled
        importQueue = []
        importProgress?.wasCancelled = cancelled
        importProgress?.current = ""
        importProgress?.isLooking = false
        importProgress?.isFinished = true
        importTask = nil
        reloadLibrary()
        guard let result = importProgress else { return }
        if result.added > 0, !isDemo { enrichLibrary() }
        if result.added > 0 {
            say(result.added == 1 ? "1 song added" : "\(result.added) songs added", symbol: "music.note.list")
        }
    }
}
