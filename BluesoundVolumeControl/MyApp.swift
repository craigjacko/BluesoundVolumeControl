import SwiftUI
import UIKit

@main struct MyApp: App {
    @UIApplicationDelegateAdaptor(AppLaunch.self) private var appLaunch
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                Task { await VolumeSync.schedule() }
                VolumeSync.refreshAfterLeaving()
            }
        }
    }
}

final class AppLaunch: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        VolumeSync.register()
        Task { await VolumeSync.schedule() }
        return true
    }
}
