import AppKit
import CadenceShared
import SwiftUI

/// The Mac share extension: hands the link to the Cadence app, which
/// downloads it.
@objc(ShareViewController)
final class ShareViewController: NSViewController {
    override func loadView() {
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        let root = ShareView(
            load: { await ShareInput.findLink(in: items) },
            add: { link, wholePlaylist in
                if NSWorkspace.shared.open(CadenceURL.add(link, wholePlaylist: wholePlaylist)) {
                    return .saved("Added. Cadence is downloading it.")
                }
                return .failed("Cadence could not be opened. Open it and add the link with ⌘N.")
            },
            close: { [weak self] in self?.close() }
        )
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 280)
        view = host
        preferredContentSize = NSSize(width: 420, height: 280)
    }

    private func close() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}
