// ∅ 2026 lil org

import Cocoa
import SwiftUI
import PlayerSync

extension NSWindow {
    var isVisibleForPlayerPresentation: Bool {
        isVisible && !isMiniaturized && !NSApp.isHidden
    }
}

@MainActor
final class Navigator: NSObject, NSWindowDelegate {

    static let shared = Navigator(navigation: .shared, openingDependencies: .live)

    private let navigation: MacNavigationModel
    private let openingDependencies: CollectionOpeningCoordinator.Dependencies
    private var mainWindow: NSWindow?

    init(navigation: MacNavigationModel, openingDependencies: CollectionOpeningCoordinator.Dependencies) {
        self.navigation = navigation
        self.openingDependencies = openingDependencies
        super.init()
    }

    func showCollections() {
        navigation.resetToCollections()
        showMainWindow()
    }

    private func beginPlayerOpening() -> CollectionOpeningCoordinator {
        navigation.collectionPreparation.cancel()
        let opening = CollectionOpeningCoordinator(gate: navigation.playerPresentationGate, dependencies: openingDependencies)
        showMainWindow()
        return opening
    }

    func requestPlayer(
        collectionId: String,
        initialProgress: PlayerViewingProgress? = nil,
        ensureFrontAfterOpening: Bool = false,
        transition: MacRouteTransition = .slide
    ) {
        guard CollectionCatalog.allItems.contains(where: { $0.id == collectionId }) else { return }
        let opening = beginPlayerOpening()
        presentOpening(
            collectionId: collectionId,
            initialTokenIndex: initialProgress?.tokenIndex,
            transition: transition
        )
        Task {
            await openPlayer(
                collectionId: collectionId,
                intent: .resume(fallback: initialProgress),
                ensureFrontAfterOpening: ensureFrontAfterOpening,
                transition: transition,
                opening: opening
            )
        }
    }

    func requestShuffledPlayer() {
        let opening = beginPlayerOpening()
        Task {
            guard let selection = await opening.shuffledCollection(in: CollectionCatalog.allItems) else {
                return
            }
            presentOpening(
                collectionId: selection.id,
                initialTokenIndex: selection.initialTokenIndex,
                transition: .slide
            )
            await openPlayer(
                collectionId: selection.id,
                intent: .shuffle,
                ensureFrontAfterOpening: false,
                transition: .slide,
                opening: opening
            )
        }
    }

    private func presentOpening(
        collectionId: String,
        opensToken: Bool = false,
        initialTokenIndex: Int? = nil,
        transition: MacRouteTransition
    ) {
        navigation.presentOpening(
            CollectionOpeningDestination(
                collectionId: collectionId,
                opensToken: opensToken,
                initialTokenIndex: initialTokenIndex
            ),
            transition: transition
        )
    }

    func requestWidgetPlayer(
        collectionId: String,
        tokenId: String?,
        ensureFrontAfterOpening: Bool = false,
        completion: @escaping @MainActor () -> Void
    ) {
        guard CollectionCatalog.allItems.contains(where: { $0.id == collectionId }) else {
            completion()
            return
        }
        let opening = beginPlayerOpening()
        presentOpening(
            collectionId: collectionId,
            opensToken: tokenId != nil,
            transition: .none
        )
        Task {
            defer { completion() }
            await Task.yield()
            await openPlayer(
                collectionId: collectionId,
                intent: tokenId.map { .widget(tokenId: $0) } ?? .resume(),
                ensureFrontAfterOpening: ensureFrontAfterOpening,
                transition: .none,
                opening: opening
            )
        }
    }

    private func openPlayer(
        collectionId: String,
        intent: CollectionOpeningCoordinator.Intent,
        ensureFrontAfterOpening: Bool,
        transition: MacRouteTransition,
        opening: CollectionOpeningCoordinator
    ) async {
        if case .resume = intent {
            Task {
                guard let progress = try? await openingDependencies.progressStore.readProgress(collectionId: collectionId),
                      navigation.playerPresentationGate.isPending(opening.request) else { return }
                navigation.updateOpeningInitialTokenIndex(
                    progress.tokenIndex,
                    collectionId: collectionId
                )
            }
        }
        await opening.open(
            collectionId: collectionId,
            intent: intent,
            preparation: navigation.collectionPreparation,
            present: { [weak self] playback in
                self?.showPlayer(
                    model: PlayerModel(playback: playback),
                    ensureFrontAfterOpening: ensureFrontAfterOpening,
                    transition: transition
                )
            }
        )
    }

    private func showPlayer(
        model: PlayerModel,
        ensureFrontAfterOpening: Bool = false,
        transition: MacRouteTransition = .slide
    ) {
        navigation.present(playerModel: model, transition: transition)
        guard ensureFrontAfterOpening,
              let presentedWindow = mainWindow, presentedWindow.isVisibleForPlayerPresentation,
              let presentedSessionId = navigation.session?.id else { return }

        let bringPresentedWindowToFront = { @MainActor [weak self, weak presentedWindow] in
            guard let self,
                  let presentedWindow,
                  presentedWindow === self.mainWindow,
                  presentedWindow.isVisibleForPlayerPresentation,
                  self.navigation.session?.id == presentedSessionId else {
                return
            }
            self.orderMainWindowToFront(regardless: true)
        }
        Task { @MainActor in
            await Task.yield()
            bringPresentedWindowToFront()
            try? await Task.sleep(for: .milliseconds(150))
            bringPresentedWindowToFront()
        }
    }

    @discardableResult
    func showMainWindow() -> NSWindow {
        if let mainWindow {
            orderMainWindowToFront()
            return mainWindow
        }

        let window = RightClickActivatingWindow(
            contentRect: .zero,
            styleMask: [.closable, .fullSizeContentView, .titled, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.backgroundColor = .windowBackgroundColor
        window.isOpaque = false
        window.hasShadow = true
        window.isRestorable = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentViewController = NSHostingController(
            rootView: MacRootView(model: navigation)
        )
        window.contentMinSize = CGSize(width: 320, height: 240)

        let defaults = UserDefaults.standard
        let migrationKey = "didMigrateCollapsedMainWindowFrame"
        var legacyMinimumSize: CGSize?
        if !defaults.bool(forKey: migrationKey) {
            window.toolbarStyle = .unified
            window.layoutIfNeeded()
            legacyMinimumSize = window.minSize
        }

        window.toolbarStyle = .unifiedCompact
        window.setContentSize(CGSize(width: 777, height: 593))
        window.center()
        let defaultFrame = window.frame
        let autosaveEnabled = window.setFrameAutosaveName(Consts.mainWindowFrameAutosaveName)

        if autosaveEnabled, let legacyMinimumSize {
            window.layoutIfNeeded()
            if window.frame.size == legacyMinimumSize || window.frame.size == window.minSize {
                window.setFrame(defaultFrame, display: false)
            }
            defaults.set(true, forKey: migrationKey)
        }

        mainWindow = window

        orderMainWindowToFront()
        return window
    }

    func window(
        _ window: NSWindow,
        willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions
    ) -> NSApplication.PresentationOptions {
        proposedOptions.union(.autoHideToolbar)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window === mainWindow else {
            return
        }
        navigation.handleMainWindowWillClose()
    }

    private func orderMainWindowToFront(regardless: Bool = false) {
        guard let mainWindow else { return }
        NSApp.activate(ignoringOtherApps: true)
        mainWindow.makeKeyAndOrderFront(nil)
        mainWindow.makeMain()
        if regardless {
            mainWindow.orderFrontRegardless()
        }
    }

}
