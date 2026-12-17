import CadenceKit
import SwiftUI

@main
struct CadenceApp: App {
    #if os(macOS)
    @AppStorage(AppSettings.menuBarKey) private var showInMenuBar = true
    #else
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // iOS only runs background work registered before launch finishes.
        BackgroundSync.register()
    }
    #endif

    var body: some Scene {
        #if os(macOS)
        Window("Cadence", id: "main") {
            RootView()
        }
        .defaultSize(width: 1100, height: 740)
        .commands { PlaybackCommands() }

        Settings {
            SettingsScene()
        }

        // While this is in the menu bar, closing the window keeps Cadence
        // running, so downloads and iPhone syncing carry on.
        MenuBarExtra("Cadence", systemImage: "music.note", isInserted: $showInMenuBar) {
            MenuBarContent()
        }
        .menuBarExtraStyle(.menu)
        #else
        WindowGroup {
            RootView()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { BackgroundSync.schedule() }
        }
        #endif
    }
}
