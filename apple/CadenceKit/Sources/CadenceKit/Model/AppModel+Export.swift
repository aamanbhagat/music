import CoreBindings
import Foundation
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#endif

/// How far copying songs out of the library has got.
public struct ExportProgress: Equatable, Sendable {
    public var total: Int
    public var done = 0
    public var written = 0
    public var problems: [ImportProgress.Problem] = []
    /// The song being copied now.
    public var current = ""
    /// What the songs are going into: the zip's name, or the folder's.
    public var destination: String
    public var asZip: Bool
    /// The finished zip, or the folder the songs went into.
    public var result: URL?
    public var isFinished = false
    public var wasCancelled = false

    public init(total: Int, destination: String, asZip: Bool) {
        self.total = total
        self.destination = destination
        self.asZip = asZip
    }

    public var fraction: Double? {
        total > 0 ? Double(done) / Double(total) : nil
    }

    /// One line saying how it went.
    public var summary: String {
        var parts = [written == 1 ? "1 song" : "\(written) songs"]
        if !problems.isEmpty { parts.append(problems.count == 1 ? "1 skipped" : "\(problems.count) skipped") }
        return parts.joined(separator: ", ")
    }
}

// Copying songs out for a backup. A song leaves exactly as the library
// keeps it, with no conversion: the audio is the same bytes. Songs kept as
// Opus also carry their title, artist and album, so the files still say
// what they are, and adding them to Cadence again gives the names back.

extension AppModel {
    /// Copy `tracks` out, into a zip at `destination` or into the folder
    /// `destination`. Mac only: the iPhone holds copies of what the Mac has.
    public func exportMusic(_ tracks: [Track], to destination: URL, asZip: Bool) {
        #if os(iOS)
        notice = "Songs are exported from the Mac. This iPhone only holds copies of what the Mac has."
        #else
        guard !tracks.isEmpty else { return }
        if let running = exportProgress, !running.isFinished {
            notice = "Cadence is already exporting music. Wait for it to finish."
            return
        }
        exportProgress = ExportProgress(total: tracks.count, destination: destination.lastPathComponent, asZip: asZip)
        exportTask = Task { [weak self] in
            await self?.runExport(tracks, to: destination, asZip: asZip)
        }
        #endif
    }

    /// Stop after the song being copied. A zip that was not finished is removed.
    public func cancelExport() {
        exportTask?.cancel()
    }

    /// Close the export window once it is finished.
    public func dismissExport() {
        guard exportProgress?.isFinished != false else { return }
        exportProgress = nil
    }

    private func runExport(_ tracks: [Track], to destination: URL, asZip: Bool) async {
        let core = self.core
        let reached = destination.startAccessingSecurityScopedResource()
        defer { if reached { destination.stopAccessingSecurityScopedResource() } }

        let zip: ZipExporter?
        if asZip {
            do {
                zip = try await Task.detached(priority: .userInitiated) {
                    try core.beginZipExport(path: destination.path)
                }.value
            } catch {
                finishExport(failure: error.localizedDescription)
                return
            }
        } else {
            zip = nil
        }

        for track in tracks {
            if Task.isCancelled { break }
            exportProgress?.current = track.title
            let outcome = await Task.detached(priority: .userInitiated) { () -> Result<String, Error> in
                Result { () throws -> String in
                    if let zip { return try zip.add(trackId: track.id) }
                    return try core.exportTrack(trackId: track.id, folder: destination.path)
                }
            }.value
            switch outcome {
            case .success:
                exportProgress?.written += 1
            case .failure(let error):
                exportProgress?.problems.append(.init(name: "\(track.artist) – \(track.title)", reason: error.localizedDescription))
            }
            exportProgress?.done += 1
        }

        var cancelled = Task.isCancelled
        if let zip {
            if cancelled || (exportProgress?.written ?? 0) == 0 {
                zip.cancel()
                cancelled = true
            } else {
                do {
                    _ = try await Task.detached(priority: .userInitiated) { try zip.finish() }.value
                    exportProgress?.result = destination
                } catch {
                    zip.cancel()
                    finishExport(failure: error.localizedDescription)
                    return
                }
            }
        } else if (exportProgress?.written ?? 0) > 0 {
            exportProgress?.result = destination
        }
        exportProgress?.wasCancelled = cancelled
        exportProgress?.current = ""
        exportProgress?.isFinished = true
        exportTask = nil
        if let done = exportProgress, done.written > 0, !cancelled {
            say(done.written == 1 ? "1 song exported" : "\(done.written) songs exported", symbol: "square.and.arrow.up")
        }
    }

    private func finishExport(failure: String) {
        exportProgress = nil
        exportTask = nil
        notice = "The export could not be made: \(failure)"
    }
}

#if os(macOS)
extension AppModel {
    public enum ExportKind: Sendable { case zip, files }

    /// Ask where to put `tracks`, then copy them out. Calls `onStarted` once
    /// the user confirms a destination and the export begins.
    public func chooseExport(
        of tracks: [Track],
        kind: ExportKind,
        name: String = "Cadence Music",
        onStarted: (@MainActor () -> Void)? = nil
    ) {
        guard !tracks.isEmpty else {
            notice = "There are no songs to export yet."
            return
        }
        switch kind {
        case .zip:
            let panel = NSSavePanel()
            panel.title = "Export as Zip"
            panel.prompt = "Export"
            panel.allowedContentTypes = [.zip]
            panel.nameFieldStringValue = "\(name).zip"
            panel.canCreateDirectories = true
            panel.begin { [weak self] response in
                guard response == .OK, let url = panel.url else { return }
                Task { @MainActor in
                    self?.exportMusic(tracks, to: url, asZip: true)
                    onStarted?()
                }
            }
        case .files:
            let panel = NSOpenPanel()
            panel.title = tracks.count == 1 ? "Export Song" : "Export Songs"
            panel.message = "Choose a folder for the songs. Each is copied in the format it is kept in."
            panel.prompt = "Export Here"
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            panel.begin { [weak self] response in
                guard response == .OK, let url = panel.url else { return }
                Task { @MainActor in
                    self?.exportMusic(tracks, to: url, asZip: false)
                    onStarted?()
                }
            }
        }
    }

    /// Show the zip, or the folder of songs, in Finder.
    public func revealExport() {
        guard let url = exportProgress?.result else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
#endif
