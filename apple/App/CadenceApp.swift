import CadenceKit
import SwiftUI

@main
struct CadenceApp: App {
    #if os(macOS)
    @AppStorage(AppSettings.menuBarKey) private var showInMenuBar = true
    #else
    @Environment(\.scenePhase) private var scenePhase
    #endif

    init() {
        #if os(iOS)
        // iOS only runs background work registered before launch finishes.
        BackgroundSync.register()
        #endif
        // Teach Siri the names of the playlists and songs as they are now.
        // Not for the made-up library the screenshots use.
        if ProcessInfo.processInfo.environment["CADENCE_DEMO"] == nil {
            CadenceShortcuts.updateAppShortcutParameters()
        }
    }

    var body: some Scene {
        #if os(macOS)
        Window("Cadence", id: "main") {
            RootView()
        }
        .defaultSize(width: 1100, height: 740)
        .commands {
            ImportCommands()
            ExportCommands()
            PlaybackCommands()
        }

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
            if phase == .background {
                BackgroundSync.schedule()
                // Playlists made or songs added while the app was open.
                CadenceShortcuts.updateAppShortcutParameters()
            }
        }
        #endif
    }
}
