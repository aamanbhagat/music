import CadenceShared
import CoreBindings
import Foundation

// Links that arrive from other apps: the share extension, a `cadence://`
// URL, or a link dropped on the window.

extension AppModel {
    /// Act on a URL the app was opened with.
    public func open(_ url: URL) {
        if url.isFileURL {
            importMusic(from: [url])
        } else if url.scheme?.lowercased() == "cadence", url.host?.lowercased() == "inbox" {
            importSharedLinks()
        } else if let (link, wholePlaylist) = CadenceURL.parse(url) {
            addLink(link, wholePlaylist: wholePlaylist)
        }
    }

    /// iPhone: pick up links the share extension left in the shared inbox
    /// and keep them for the Mac. Each one is removed once it is safely kept.
    public func importSharedLinks() {
        run({ core in try AppModel.importInbox(core: core) }, then: { [weak self] kept in
            guard let self, kept > 0 else { return }
            let what = kept == 1 ? "1 shared link" : "\(kept) shared links"
            if self.syncPeer == nil {
                self.notice = "\(what) saved. Pair with your Mac (Settings → Mac) to download."
            } else {
                self.say("\(what) saved for your Mac", symbol: "tray.and.arrow.up")
                self.syncNow(quietly: true)
            }
            self.reloadSyncState()
        })
    }

    /// Move links from the shared inbox into the core's queue for the Mac.
    /// Returns how many were kept.
    nonisolated static func importInbox(core: CadenceCore) throws -> Int {
        guard let inbox = ShareInbox.shared() else { return 0 }
        var kept = 0
        for shared in inbox.pending() {
            do {
                try core.queueLinkForComputer(link: shared.url, wholePlaylist: shared.wholePlaylist)
                kept += 1
                inbox.remove(shared)
            } catch CoreError.InvalidLink(_) {
                // Not something Cadence can download; keeping it helps nobody.
                inbox.remove(shared)
            }
        }
        return kept
    }
}
