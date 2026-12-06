import SwiftUI

@main
struct CM170MonitorApp: App {
    @StateObject private var store = SPLDataStore()

    var body: some Scene {
        MenuBarExtra("CM170 Monitor", systemImage: "waveform") {
            MenuContentView()
                .environmentObject(store)
        }
        .menuBarExtraStyle(.window)
    }
}
