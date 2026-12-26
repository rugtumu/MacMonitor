import SwiftUI

@main
struct MacMonitorApp: App {
    @State private var link = MetricsLink()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            DashboardScreen(link: link)
                .onChange(of: phase, initial: true) { _, now in
                    // Like the Android app: connect while visible, disconnect in the background.
                    if now == .active { link.start() } else { link.stop() }
                }
        }
    }
}
