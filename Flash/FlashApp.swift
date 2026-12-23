import SwiftUI

@main
struct FlashApp: App {
    @State private var store: Store

    init() {
        let store = Store()
        store.startWatching()
        _store = State(initialValue: store)
    }

    var body: some Scene {
        MenuBarExtra {
            PanelView(store: store)
        } label: {
            let running = store.totalRunning
            Image(systemName: "arrow.triangle.branch")
                .accessibilityLabel("Flash, \(running) running")
            if running > 0 { Text("\(running)") }
        }
        .menuBarExtraStyle(.window)
    }
}
