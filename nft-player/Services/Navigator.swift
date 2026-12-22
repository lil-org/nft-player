// ∅ 2026 lil org

import Cocoa
import SwiftUI
import PlayerSync

@MainActor
final class Navigator: NSObject, NSWindowDelegate {

    private override init() { super.init() }
    static let shared = Navigator()

    private var mainWindow: NSWindow?
    private let playerPresentationGate = PlayerPresentationRequestGate()

    func showCollections() {
        MacNavigationModel.shared.resetToCollections()
        showMainWindow()
    }

    func requestPlayer(
        collectionId: String,
        initialProgress: PlayerViewingProgress? = nil,
        ensureFrontAfterOpening: Bool = false,
        transition: MacRouteTransition = .slide
    ) {
        guard CollectionCatalog.allItems.contains(where: { $0.id == collectionId }) else { return }
        MacNavigationModel.shared.collectionPreparation.cancel()
        showMainWindow()
        let request = playerPresentationGate.begin()
        presentOpening(
            collectionId: collectionId,
            initialTokenIndex: initialProgress?.tokenIndex,
            transition: transition
        )
        Task {
            await showPlayerUsingProgress(
                collectionId: collectionId,
                ensureFrontAfterOpening: ensureFrontAfterOpening,
                transition: transition,
                request: request,
                initialProgress: initialProgress
            )
        }
    }

    func requestShuffledPlayer() {
        MacNavigationModel.shared.collectionPreparation.cancel()
        showMainWindow()
        let request = playerPresentationGate.begin()
        Task {
            guard let snapshot = await playerPresentationSnapshot(for: request),
                  playerPresentationGate.isPending(request), !Task.isCancelled else {
                return
            }

            let items = CollectionCatalog.allItems
            let unfinishedItems = items.filter {
                !snapshot.viewedToEndCollectionIds.contains($0.id)
            }
            guard let item = (unfinishedItems.isEmpty ? items : unfinishedItems).randomElement() else {
                return
            }

            let savedProgress = snapshot.progress(collectionId: item.id)
            let progress = savedProgress?.isComplete == false ? savedProgress : nil
            presentOpening(
                collectionId: item.id,
                initialTokenIndex: progress?.tokenIndex,
                transition: .slide
            )
            await showPlayer(
                collectionId: item.id,
                opening: .shuffle,
                ensureFrontAfterOpening: false,
                transition: .slide,
                request: request
            )
        }
    }

    func cancelPendingPlayerPresentation() {
        MacNavigationModel.shared.collectionPreparation.cancel()
        playerPresentationGate.cancel()
    }

    private func presentOpening(
        collectionId: String,
        opensToken: Bool = false,
        initialTokenIndex: Int? = nil,
        transition: MacRouteTransition
    ) {
        MacNavigationModel.shared.presentOpening(
            CollectionOpeningDestination(
                collectionId: collectionId,
                opensToken: opensToken,
                initialTokenIndex: initialTokenIndex
            ),
            transition: transition
        )
    }

    private func playerPresentationSnapshot(
        for request: PlayerPresentationRequestGate.Request
    ) async -> PlayerViewingProgressSnapshot? {
        await PlayerPersistenceUpdates.flush()
        guard playerPresentationGate.isPending(request), !Task.isCancelled else { return nil }
        let snapshot = await PlayerViewingProgressStore.shared.progressSnapshot()
        guard playerPresentationGate.isPending(request), !Task.isCancelled else { return nil }
        return snapshot
    }

    private func showPlayerUsingProgress(
        collectionId: String,
        ensureFrontAfterOpening: Bool,
        transition: MacRouteTransition,
        request: PlayerPresentationRequestGate.Request,
        initialProgress: PlayerViewingProgress? = nil
    ) async {
        let progress = await PlayerViewingProgressStore.shared.progress(collectionId: collectionId)
            ?? initialProgress
        guard playerPresentationGate.isPending(request), !Task.isCancelled else { return }
        if let progress {
            MacNavigationModel.shared.updateOpeningInitialTokenIndex(
                progress.tokenIndex,
                collectionId: collectionId
            )
        }
        await showPlayer(
            collectionId: collectionId,
            opening: .resume(fallback: progress),
            ensureFrontAfterOpening: ensureFrontAfterOpening,
            transition: transition,
            request: request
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
        MacNavigationModel.shared.collectionPreparation.cancel()
        showMainWindow()
        let request = playerPresentationGate.begin()
        presentOpening(
            collectionId: collectionId,
            opensToken: tokenId != nil,
            transition: .none
        )
        Task {
            defer { completion() }
            await Task.yield()
            guard playerPresentationGate.isPending(request), !Task.isCancelled else { return }
            if let tokenId {
                await showPlayer(
                    collectionId: collectionId,
                    widgetTokenId: tokenId,
                    ensureFrontAfterOpening: ensureFrontAfterOpening,
                    request: request
                )
            } else {
                await showPlayerUsingProgress(
                    collectionId: collectionId,
                    ensureFrontAfterOpening: ensureFrontAfterOpening,
                    transition: .none,
                    request: request
                )
            }
        }
    }

    private func showPlayer(
        collectionId: String,
        widgetTokenId: String,
        ensureFrontAfterOpening: Bool,
        request: PlayerPresentationRequestGate.Request
    ) async {
        guard await MacNavigationModel.shared.collectionPreparation.prepare(
            collectionId: collectionId,
            isCurrent: { self.playerPresentationGate.isPending(request) },
            retry: { [weak self] in
                guard let self else { return }
                Task {
                    await self.showPlayer(
                        collectionId: collectionId,
                        widgetTokenId: widgetTokenId,
                        ensureFrontAfterOpening: ensureFrontAfterOpening,
                        request: request
                    )
                }
            }
        ) else { return }
        await PlayerPersistenceUpdates.flush()
        guard playerPresentationGate.isPending(request), !Task.isCancelled else { return }
        let store = PlayerViewingProgressStore.shared
        guard let opening = await store.prepareWidgetOpening(collectionId: collectionId),
              playerPresentationGate.isPending(request), !Task.isCancelled else { return }
        guard let insertion = CollectionCatalog.widgetTokenInsertion(
            collectionId: collectionId,
            widgetTokenId: widgetTokenId,
            progress: opening.progress
        ) else {
            await showPlayer(
                collectionId: collectionId,
                opening: .resume(fallback: opening.progress),
                ensureFrontAfterOpening: ensureFrontAfterOpening,
                transition: .none,
                request: request
            )
            return
        }
        commitPlayerPresentation(
            model: PlayerModel(widgetTokenInsertion: insertion),
            persist: { await store.applyWidgetOpening(opening, anchor: insertion.automaticAnchorProgress) },
            ensureFrontAfterOpening: ensureFrontAfterOpening,
            transition: .none,
            request: request
        )
    }

    private func showPlayer(
        collectionId: String,
        opening: PlayerModel.Opening,
        ensureFrontAfterOpening: Bool,
        transition: MacRouteTransition,
        request: PlayerPresentationRequestGate.Request
    ) async {
        guard await MacNavigationModel.shared.collectionPreparation.prepare(
            collectionId: collectionId,
            isCurrent: { self.playerPresentationGate.isPending(request) },
            retry: { [weak self] in
                guard let self else { return }
                Task {
                    await self.showPlayer(
                        collectionId: collectionId,
                        opening: opening,
                        ensureFrontAfterOpening: ensureFrontAfterOpening,
                        transition: transition,
                        request: request
                    )
                }
            }
        ) else { return }
        guard let model = await PlayerModel.restore(
            collectionId: collectionId,
            opening: opening,
            isCurrent: { self.playerPresentationGate.isPending(request) }
        ) else { return }
        commitPlayerPresentation(
            model: model,
            persist: model.prepareOpeningUpdate(),
            ensureFrontAfterOpening: ensureFrontAfterOpening,
            transition: transition,
            request: request
        )
    }

    private func commitPlayerPresentation(
        model: PlayerModel,
        persist: @escaping PlayerPersistenceUpdates.Operation,
        ensureFrontAfterOpening: Bool,
        transition: MacRouteTransition,
        request: PlayerPresentationRequestGate.Request
    ) {
        playerPresentationGate.commit(
            request,
            present: {
                self.showPlayer(
                    model: model,
                    ensureFrontAfterOpening: ensureFrontAfterOpening,
                    transition: transition
                )
            },
            persist: persist
        )
    }

    private func showPlayer(
        model: PlayerModel,
        ensureFrontAfterOpening: Bool = false,
        transition: MacRouteTransition = .slide
    ) {
        MacNavigationModel.shared.present(playerModel: model, transition: transition)
        let presentedSessionId = MacNavigationModel.shared.session?.id
        let presentedWindow = showMainWindow(activating: true)

        guard ensureFrontAfterOpening else { return }

        let bringPresentedWindowToFront = { @MainActor [weak self, weak presentedWindow] in
            guard let self,
                  let presentedWindow,
                  presentedWindow === self.mainWindow,
                  presentedWindow.isVisible,
                  MacNavigationModel.shared.session?.id == presentedSessionId else {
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
    func showMainWindow(activating: Bool = true) -> NSWindow {
        if let mainWindow {
            if activating {
                orderMainWindowToFront()
            }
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
            rootView: MacRootView(model: MacNavigationModel.shared)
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

        if activating {
            orderMainWindowToFront()
        }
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
        MacNavigationModel.shared.handleMainWindowWillClose()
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
