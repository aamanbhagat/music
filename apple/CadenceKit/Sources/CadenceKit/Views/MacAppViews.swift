#if os(macOS)
import CoreBindings
import ServiceManagement
import SwiftUI

/// The Cadence menu in the menu bar. While it is there, closing the window
/// leaves Cadence running, so downloads continue and paired iPhones can
/// still sync.
public struct MenuBarContent: View {
    @Environment(\.openWindow) private var openWindow
    @State private var model: AppModel?

    public init() {}

    public var body: some View {
        Group {
            if let model {
                MenuBarItems(model: model)
            } else {
                Text("Opening library…")
            }
            Divider()
            Button("Open Cadence") {
                openWindow(id: "main")
                NSApp.activate()
            }
            .keyboardShortcut("o")
            Button("Quit Cadence") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        }
        .task {
            if SharedModel.current == nil {
                SharedModel.current = try? AppModel(libraryDirectory: AppModel.defaultLibraryDirectory())
            }
            model = SharedModel.current
        }
    }
}

private struct MenuBarItems: View {
    let model: AppModel

    var body: some View {
        if let track = model.player.current {
            Text(track.title)
            Text(track.artist)
            Button(model.player.isPlaying ? "Pause" : "Play") { model.player.togglePlayPause() }
            Button("Next") { model.player.next() }
            Divider()
        }
        let downloading = model.activeJobCount
        Text(downloading == 0 ? "No downloads waiting" : "Downloading \(downloading) \(downloading == 1 ? "song" : "songs")")
        Text(model.hubInfo == nil ? "Not sharing with iPhone" : "Sharing with iPhone")
    }
}

/// Mac preferences for how Cadence stays around.
struct MacAppSection: View {
    @AppStorage(AppSettings.menuBarKey) private var showInMenuBar = true
    @State private var openAtLogin = SMAppService.mainApp.status == .enabled
    @State private var problem: String?

    var body: some View {
        Section {
            Toggle("Show in Menu Bar", isOn: $showInMenuBar)
            Toggle("Open at Login", isOn: $openAtLogin)
                .onChange(of: openAtLogin) { _, wanted in setOpenAtLogin(wanted) }
            if let problem {
                Text(problem).font(.footnote).foregroundStyle(.red)
            }
        } header: {
            Text("Mac")
        } footer: {
            Text("With Cadence in the menu bar, closing the window keeps it running: downloads continue and your iPhone can sync. Quit from the menu bar.")
        }
    }

    private func setOpenAtLogin(_ wanted: Bool) {
        let service = SMAppService.mainApp
        let enabled = service.status == .enabled
        guard wanted != enabled else { return }
        do {
            if wanted { try service.register() } else { try service.unregister() }
            problem = nil
        } catch {
            problem = "Could not change this: \(error.localizedDescription)"
        }
        if service.status == .requiresApproval {
            problem = "Allow Cadence in System Settings → General → Login Items."
            SMAppService.openSystemSettingsLoginItems()
        }
        openAtLogin = service.status == .enabled || service.status == .requiresApproval
    }
}
#endif
