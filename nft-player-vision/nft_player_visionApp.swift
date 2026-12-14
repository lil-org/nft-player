// ∅ 2026 lil org

import SwiftUI
import UIKit

private let isHostingUnitTests = NSClassFromString("XCTestCase") != nil

@main
struct nft_player_visionApp: App {
    @UIApplicationDelegateAdaptor(VisionAppDelegate.self) var appDelegate
    @State private var immersiveMode = VisionImmersiveModeModel()

    var body: some Scene {
        WindowGroup(id: WindowId.collections) {
            if !isHostingUnitTests {
                VisionCollectionsSceneRoot()
                    .environment(immersiveMode)
            }
        }
        .windowResizability(.contentMinSize)

        ImmersiveSpace(id: WindowId.blackImmersiveBackdrop) {
            VisionBlackImmersiveBackdropView()
                .environment(immersiveMode)
        }
        .immersionStyle(selection: .constant(.mixed), in: .mixed)
    }
}

private struct VisionCollectionsSceneRoot: View {
    @EnvironmentObject private var sceneDelegate: VisionSceneDelegate

    var body: some View {
        VisionCollectionsView(
            widgetLaunchPresentationState: sceneDelegate.widgetLaunchPresentationState
        )
    }
}

final class VisionAppDelegate: NSObject, UIApplicationDelegate {

    private let backgroundSync = PlayerBackgroundSyncCoordinator()

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        if !isHostingUnitTests {
            PlayerICloudSync.shared.start()
        }
        return true
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        flushPendingPlayerSync(application)
    }

    func applicationWillTerminate(_ application: UIApplication) {
        flushPendingPlayerSync(application)
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let config = UISceneConfiguration(
            name: nil,
            sessionRole: connectingSceneSession.role
        )
        if connectingSceneSession.role == .windowApplication {
            config.delegateClass = VisionSceneDelegate.self
        }
        return config
    }

    private func flushPendingPlayerSync(_ application: UIApplication) {
        guard !isHostingUnitTests else { return }
        backgroundSync.flush(in: application)
    }
}

@MainActor
final class VisionSceneDelegate: UIResponder, UIWindowSceneDelegate, ObservableObject {

    let widgetLaunchPresentationState = WidgetLaunchPresentationState()

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard session.role == .windowApplication else { return }
        widgetLaunchPresentationState.prepareForIncomingURLs(
            connectionOptions.urlContexts.map(\.url),
            isApplicationLaunch: true,
            isSupportedCollection: { collectionId in
                CollectionCatalog.allItems.contains { $0.id == collectionId }
            }
        )
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        widgetLaunchPresentationState.cancelAllWidgetPlayerHandoffs()
    }

}
