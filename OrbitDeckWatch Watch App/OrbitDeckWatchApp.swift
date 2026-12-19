import SwiftUI

@main
struct OrbitDeckWatchApp: App {
    @StateObject private var store = WatchStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .task { store.activate() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { store.requestRefresh() }
                }
        }
    }
}
