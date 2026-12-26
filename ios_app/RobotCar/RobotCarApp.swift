import SwiftUI

@main
struct RobotCarApp: App {
    @State private var link = CarLink()
    @State private var runs = RunStore()
    @State private var camera = CameraLink()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(AppearancePreference.storageKey) private var appearance = AppearancePreference.dark

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(link)
                .environment(runs)
                .environment(camera)
                .preferredColorScheme(appearance.colorScheme)
                .tint(Theme.accent)
                .onAppear {
                    link.onEvent = { line in runs.add(event: line) }
                    runs.link = link
                    camera.excludedHost = {
                        if case .connected(let host) = link.status { return host }
                        return link.savedHost
                    }
                    link.start()
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        link.start()
                        camera.setAppActive(true)
                    case .background:
                        // The car also stops by itself once the heartbeat goes quiet.
                        // Ask for a moment of background time, so the final S and the
                        // run save actually finish before iOS suspends the app.
                        let app = UIApplication.shared
                        var task = UIBackgroundTaskIdentifier.invalid
                        var pending = 2
                        let done = {
                            pending -= 1
                            guard pending == 0, task != .invalid else { return }
                            app.endBackgroundTask(task)
                            task = .invalid
                        }
                        task = app.beginBackgroundTask(withName: "Stop car") {
                            app.endBackgroundTask(task)
                            task = .invalid
                        }
                        runs.stop()
                        runs.flush { done() }
                        link.stop { done() }
                        camera.setAppActive(false)
                    default: break
                    }
                }
                .onChange(of: link.isConnected) { _, connected in
                    // Don't let the screen lock in the middle of a drive.
                    UIApplication.shared.isIdleTimerDisabled = connected
                }
        }
    }
}
