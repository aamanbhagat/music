import CoreBindings
import Foundation

// Helper programs on the Mac: Cadence installs yt-dlp and a JavaScript
// runtime itself, checks them against the published checksums, and keeps them
// up to date, so nothing has to be installed by hand.

extension AppModel {
    /// How long to wait between automatic update checks.
    private static let toolCheckInterval: TimeInterval = 12 * 3600

    /// Called when the app opens: install what is missing, update what is old,
    /// then point the downloader at the result.
    func prepareHelperTools() {
        #if os(macOS)
        let customPath = !settings.downloaderPath.isEmpty
        let due = settings.lastToolCheck.map { Date().timeIntervalSince($0) > Self.toolCheckInterval } ?? true
        run({ $0.toolStatus() }, then: { [weak self] status in
            guard let self else { return }
            self.toolStatus = status
            let missing = status.supported && (status.ytdlpPath == nil || status.denoPath == nil)
            if missing && !customPath {
                self.installHelperTools(update: false)
            } else if due && status.supported && !customPath {
                self.installHelperTools(update: true)
            } else {
                self.applyDownloaderSettings()
            }
        })
        #endif
    }

    /// Install or update the helper programs, with progress shown in the
    /// interface. `update` also fetches newer releases of what is installed.
    public func installHelperTools(update: Bool) {
        #if os(macOS)
        guard toolsActivity == nil else { return }
        toolsActivity = "Checking the downloader…"
        toolsProblem = nil
        let core = self.core
        Task.detached(priority: .utility) {
            do {
                var changed = try core.installTools()
                if update { changed += try core.updateTools() }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.toolsActivity = nil
                    self.settings.lastToolCheck = Date()
                    if !changed.isEmpty {
                        self.notice = "Downloader ready: " + changed.joined(separator: ", ") + "."
                    }
                    self.applyDownloaderSettings()
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.toolsActivity = nil
                    self.toolsProblem = error.localizedDescription
                    // Use whatever is already there, so a failed update does no harm.
                    self.applyDownloaderSettings()
                }
            }
        }
        #endif
    }

    func toolsProgress(tool: String, step: String, bytesDone: Int64) {
        guard toolsActivity != nil else { return }
        let name = tool == "deno" ? "JavaScript runtime" : tool
        switch step {
        case "downloading":
            toolsActivity = "Downloading \(name)… \(Format.bytes(bytesDone))"
        case "verifying":
            toolsActivity = "Checking \(name)…"
        case "installing":
            toolsActivity = "Installing \(name)…"
        case "checking":
            toolsActivity = "Looking for a newer \(name)…"
        default:
            break
        }
    }
}
