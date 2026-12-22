// ∅ 2026 lil org

import SwiftUI
import UIKit
import PlayerSync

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
        backgroundSync.observeBackgrounding(in: application)
        return true
    }

    func applicationWillTerminate(_ application: UIApplication) {
        backgroundSync.flush(in: application)
    }
}
