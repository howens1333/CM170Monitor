import SwiftUI

@main
struct CM170MonitorApp: App {
    @StateObject private var store = SPLDataStore()

    var body: some Scene {
        MenuBarExtra("CM170 Monitor", systemImage: "waveform") {
            MenuContentView()
                .environmentObject(store)
        }
        // Use the system menu presentation instead of a custom popover window.
        // This keeps the utility compact and consistent with native macOS menu extras.
        .menuBarExtraStyle(.menu)
    }
}
