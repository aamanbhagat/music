import CadenceShared
import ObjectiveC
import SwiftUI
import UIKit

/// The iPhone share extension. Saves the link where the app finds it (the
/// shared inbox); if that is not available, hands it to the app directly.
@objc(ShareViewController)
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        let root = ShareView(
            load: { await ShareInput.findLink(in: items) },
            add: { [weak self] link, wholePlaylist in
                self?.add(link, wholePlaylist: wholePlaylist) ?? .failed("Cadence could not keep this link.")
            },
            close: { [weak self] in self?.close() },
            openApp: ShareInbox.shared() == nil ? nil : { [weak self] in
                self?.openApp(CadenceURL.inbox)
                self?.close()
            }
        )
        let host = UIHostingController(rootView: root)
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }

    private func add(_ link: String, wholePlaylist: Bool) -> ShareOutcome {
        if let inbox = ShareInbox.shared() {
            do {
                try inbox.save(SharedLink(url: link, wholePlaylist: wholePlaylist))
                return .saved("Saved. Cadence sends it to your Mac the next time it syncs.")
            } catch {
                // Fall through and try handing it over directly.
            }
        }
        // Keep a copy on the clipboard in case the app does not open.
        UIPasteboard.general.string = link
        if openApp(CadenceURL.add(link, wholePlaylist: wholePlaylist)) {
            return .saved("Opening Cadence… (the link is also copied, in case it does not open).")
        }
        return .failed("Cadence could not be opened from here. The link is copied: open Cadence, tap Add Music and paste it.")
    }

    /// Share extensions cannot open apps through public API; the application
    /// object is reachable through the responder chain. Best effort only.
    @discardableResult
    private func openApp(_ url: URL) -> Bool {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                // `open(_:options:completionHandler:)` is marked unavailable
                // to extensions at compile time, so call it by name.
                let selector = NSSelectorFromString("openURL:options:completionHandler:")
                guard let method = class_getInstanceMethod(type(of: application), selector) else { return false }
                typealias Open = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
                let open = unsafeBitCast(method_getImplementation(method), to: Open.self)
                open(application, selector, url as NSURL, NSDictionary(), nil)
                return true
            }
            responder = current.next
        }
        return false
    }

    private func close() {
        extensionContext?.completeRequest(returningItems: nil)
    }
}
