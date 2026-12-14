// ∅ 2026 lil org

import SwiftUI
import UIKit

@main
struct nft_player_tvosApp: App {

    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            TvCollectionsView()
        }
    }
}

class AppDelegate: NSObject, UIApplicationDelegate {

    private let backgroundSync = PlayerBackgroundSyncCoordinator()

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        PlayerICloudSync.shared.start()
        return true
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        backgroundSync.flush(in: application)
    }

    func applicationWillTerminate(_ application: UIApplication) {
        backgroundSync.flush(in: application)
    }
}
