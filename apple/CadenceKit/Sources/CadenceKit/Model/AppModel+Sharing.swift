import CadenceShared
import CoreBindings
import Foundation

// Links that arrive from other apps: the share extension, a `cadence://`
// URL, or a link dropped on the window.

extension AppModel {
    /// Act on a URL the app was opened with.
    public func open(_ url: URL) {
        if url.scheme?.lowercased() == "cadence", url.host?.lowercased() == "inbox" {
            importSharedLinks()
        } else if let (link, wholePlaylist) = CadenceURL.parse(url) {
            addLink(link, wholePlaylist: wholePlaylist)
        }
    }

    /// iPhone: pick up links the share extension left in the shared inbox
    /// and keep them for the Mac. Each one is removed once it is safely kept.
    public func importSharedLinks() {
        guard let inbox = ShareInbox.shared() else { return }
        let waiting = inbox.pending()
        guard !waiting.isEmpty else { return }
        run({ core -> Int in
            var kept = 0
            for shared in waiting {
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
        }, then: { [weak self] kept in
            guard let self, kept > 0 else { return }
            let what = kept == 1 ? "1 shared link" : "\(kept) shared links"
            if self.syncPeer == nil {
                self.notice = "\(what) saved. Pair with your Mac (Settings → Mac) to download."
            } else {
                self.notice = "\(what) saved for your Mac."
                self.syncNow(quietly: true)
            }
            self.reloadSyncState()
        })
    }
}
