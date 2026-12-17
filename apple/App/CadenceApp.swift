import CadenceKit
import SwiftUI

@main
struct CadenceApp: App {
    var body: some Scene {
        #if os(macOS)
        Window("Cadence", id: "main") {
            RootView()
        }
        .defaultSize(width: 1040, height: 700)

        Settings {
            SettingsScene()
        }
        #else
        WindowGroup {
            RootView()
        }
        #endif
    }
}
