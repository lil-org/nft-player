// ∅ 2026 lil org

import Observation
import SwiftUI
import PlayerCatalog
import PlayerSync

enum PlayerPresentationTransition {
    case animated
    case instant

    var animatesNavigationTransition: Bool {
        switch self {
        case .animated:
            true
        case .instant:
            false
        }
    }
}

@MainActor
@Observable
final class MobileCollectionsSessionCoordinator {
    struct Dependencies {
        let id = UUID()
        let opening: CollectionOpeningCoordinator.Dependencies
        let canOpenCollection: (String) -> Bool
        let preparePlayerConfig: (CollectionOpeningCoordinator.Destination) -> MobilePlayerConfig
        let schedulePlayerPrewarm: (MobileViewingProgress?, [String]) -> Void
        let emitSelectionHaptic: () -> Void

        static let live = Dependencies(
            opening: .live,
            canOpenCollection: MobileCollectionCatalog.canOpenCollection,
            preparePlayerConfig: { $0.preparedConfig() },
            schedulePlayerPrewarm: { continueViewingProgress, collectionIds in
                MobilePlayerPrewarmer.scheduleAfterLaunch(
                    continueViewingProgress: continueViewingProgress,
                    initialCollectionIds: collectionIds
                )
            },
            emitSelectionHaptic: {
                Haptic.selectionChanged()
            }
        )
    }

    private struct WidgetPlayerHandoff {
        let playerConfigID: UUID
        let request: WidgetLaunchPresentationState.Request
    }

    private var visibleCollectionIds: Set<String>
    private var widgetLaunchPresentationState: WidgetLaunchPresentationState
    private var dependencies: Dependencies
    private var initialCollectionIdsForPrewarm: () -> [String]
    private let playerPresentationGate = PlayerPresentationRequestGate()

    let collectionPreparation = CollectionPreparationState()

    private(set) var openingDestination: CollectionOpeningDestination?
    private(set) var playerConfig: MobilePlayerConfig?
    private(set) var playerPresentationTransition:
        PlayerPresentationTransition = .animated
    private(set) var continueViewingScrollResetID = 0

    private var progressRefresh = PlayerViewingProgressRefresh()
    private var shouldResetScrollAfterViewingProgressRefresh = true
    private var pendingWidgetHandoffRequest:
        WidgetLaunchPresentationState.Request?
    private var widgetPlayerHandoff: WidgetPlayerHandoff?

    init(
        collectionItems: [MobileCollectionItem],
        widgetLaunchPresentationState: WidgetLaunchPresentationState,
        dependencies: Dependencies = .live,
        initialCollectionIdsForPrewarm: @escaping () -> [String]
    ) {
        self.visibleCollectionIds = Set(collectionItems.map(\.id))
        self.widgetLaunchPresentationState = widgetLaunchPresentationState
        self.dependencies = dependencies
        self.initialCollectionIdsForPrewarm =
            initialCollectionIdsForPrewarm
    }

    var viewingProgressRefreshID: Int {
        progressRefresh.requestID
    }

    var viewingProgressSnapshot: PlayerViewingProgressSnapshot {
        progressRefresh.snapshot
    }

    var hasLoadedViewingProgress: Bool {
        progressRefresh.hasLoaded
    }

    var viewingProgressByCollectionId: [String: Int] {
        viewingProgressSnapshot.percentagesByCollectionId
    }

    var viewedToEndCollectionIds: Set<String> {
        viewingProgressSnapshot.viewedToEndCollectionIds
    }

    var recentContinueViewingProgresses: [MobileViewingProgress] {
        viewingProgressSnapshot.recentContinueViewingProgresses.filter {
            progress in
            visibleCollectionIds.contains(progress.collectionId)
                && dependencies.canOpenCollection(progress.collectionId)
        }
    }

    var isPreparingWidgetPlayerPresentation: Bool {
        widgetLaunchPresentationState.isPreparingWidgetPlayerPresentation
    }

    var shouldAnimateInitialCollectionsAppearance: Bool {
        widgetLaunchPresentationState
            .shouldAnimateInitialCollectionsAppearance
    }

    var isReadyToRevealNavigation: Bool {
        openingDestination != nil || (hasLoadedViewingProgress || playerConfig != nil)
            && !isPreparingWidgetPlayerPresentation
    }

    func update(
        collectionItems: [MobileCollectionItem],
        widgetLaunchPresentationState: WidgetLaunchPresentationState,
        dependencies: Dependencies,
        initialCollectionIdsForPrewarm: @escaping () -> [String]
    ) {
        let visibleCollectionIds = Set(collectionItems.map(\.id))
        let refreshesProgress = self.visibleCollectionIds
            != visibleCollectionIds
            || self.dependencies.id != dependencies.id
        let changesWidgetState = self.widgetLaunchPresentationState
            !== widgetLaunchPresentationState
        if refreshesProgress || changesWidgetState {
            cancelPendingOpening()
        }
        if changesWidgetState {
            self.widgetLaunchPresentationState
                .cancelAllWidgetPlayerHandoffs()
            widgetPlayerHandoff = nil
        }
        self.visibleCollectionIds = visibleCollectionIds
        self.widgetLaunchPresentationState = widgetLaunchPresentationState
        self.dependencies = dependencies
        self.initialCollectionIdsForPrewarm =
            initialCollectionIdsForPrewarm
        if refreshesProgress {
            requestViewingProgressRefresh(
                resetScroll: true,
                prewarm: true
            )
        }
    }

    @discardableResult
    func requestCollectionOpen(
        collectionId: String,
        transition: PlayerPresentationTransition = .animated,
        fallback: MobileViewingProgress? = nil
    ) -> Task<Bool, Never> {
        guard visibleCollectionIds.contains(collectionId),
              dependencies.canOpenCollection(collectionId) else {
            return Task { false }
        }
        cancel()
        stageOpeningDestination(
            collectionId: collectionId,
            transition: transition,
            initialTokenIndex: fallback?.tokenIndex
        )
        let opening = CollectionOpeningCoordinator(gate: playerPresentationGate, dependencies: dependencies.opening)
        return Task { @MainActor in
            return await self.openCollection(
                collectionId: collectionId,
                intent: .resume(fallback: fallback),
                transition: transition,
                opening: opening
            )
        }
    }

    @discardableResult
    func requestResumeViewing(
        _ progress: MobileViewingProgress
    ) -> Task<Bool, Never> {
        requestCollectionOpen(collectionId: progress.collectionId, fallback: progress)
    }

    @discardableResult
    func handleOpenURL(_ url: URL) -> Task<Void, Never>? {
        guard let deepLink = WidgetDeepLink(url: url),
              case let .collection(collectionId, tokenId) = deepLink,
              visibleCollectionIds.contains(collectionId),
              dependencies.canOpenCollection(collectionId) else {
            widgetLaunchPresentationState.finishWidgetPlayerHandoff(for: url)
            return nil
        }

        collectionPreparation.cancel()
        stageOpeningDestination(
            collectionId: collectionId,
            transition: .instant,
            opensToken: tokenId != nil
        )
        let opening = CollectionOpeningCoordinator(gate: playerPresentationGate, dependencies: dependencies.opening)
        widgetPlayerHandoff = nil
        let handoffRequest = widgetLaunchPresentationState
            .beginWidgetPlayerHandoff(for: url)
        pendingWidgetHandoffRequest = handoffRequest
        return Task { @MainActor in
            let didAcceptPresentation = await self.openCollection(
                collectionId: collectionId,
                intent: tokenId.map { .widget(tokenId: $0) } ?? .resume(),
                transition: .instant,
                opening: opening,
                widgetHandoffRequest: handoffRequest
            )
            if !didAcceptPresentation {
                self.finishPendingWidgetHandoff(handoffRequest)
            }
        }
    }

    func applicationDidBecomeActive() {
        requestViewingProgressRefresh(resetScroll: true, prewarm: true)
    }

    func viewingProgressDidChange() {
        guard playerConfig == nil else { return }
        requestViewingProgressRefresh()
    }

    func refreshViewingProgress(id refreshID: Int) async {
        let previousLeadingCollectionId =
            recentContinueViewingProgresses.first?.collectionId
        let snapshot = await dependencies.opening.progressStore.progressSnapshot()
        guard let update = progressRefresh.apply(snapshot, id: refreshID) else { return }

        if shouldResetScrollAfterViewingProgressRefresh
            || (playerConfig == nil
                && previousLeadingCollectionId
                    != recentContinueViewingProgresses.first?.collectionId) {
            continueViewingScrollResetID += 1
        }
        shouldResetScrollAfterViewingProgressRefresh = false
        if update.shouldPrewarm {
            dependencies.schedulePlayerPrewarm(
                recentContinueViewingProgresses.first,
                initialCollectionIdsForPrewarm()
            )
        }
    }

    func resolutionForPendingPresentationRequest()
        -> (@MainActor (Bool) -> Void)? {
        playerPresentationGate.resolutionForPendingRequest { [weak self] in
            guard let self else { return }
            collectionPreparation.cancel()
            openingDestination = nil
            finishPendingWidgetHandoff(pendingWidgetHandoffRequest)
        }
    }

    func didPresentPlayer(_ config: MobilePlayerConfig) {
        guard playerConfig?.id == config.id, openingDestination != nil else { return }
        config.presentation?.didPresent()
        Task { @MainActor [weak self, id = config.id] in
            guard let self, playerConfig?.id == id else { return }
            openingDestination = nil
            guard let widgetPlayerHandoff, widgetPlayerHandoff.playerConfigID == id else { return }
            self.widgetPlayerHandoff = nil
            widgetLaunchPresentationState.finishWidgetPlayerHandoff(widgetPlayerHandoff.request)
        }
    }

    func dismissPlayer(_ config: MobilePlayerConfig) {
        guard playerConfig?.id == config.id else { return }
        if openingDestination != nil { cancelPendingOpening() }
        playerPresentationTransition = .animated
        withAnimation(playerCrossfadeAnimation) {
            playerConfig = nil
        }
        requestViewingProgressRefresh(resetScroll: true)
    }

    func dismissOpeningDestination(_ destination: CollectionOpeningDestination) {
        guard openingDestination?.id == destination.id else { return }
        cancel()
    }

    private func cancelPendingOpening() {
        if playerConfig?.presentation?.isPresented == false { playerConfig = nil }
        openingDestination = nil
        collectionPreparation.cancel()
        playerPresentationGate.cancel()
        finishPendingWidgetHandoff(pendingWidgetHandoffRequest)
        widgetLaunchPresentationState.finishWidgetPlayerHandoff(widgetPlayerHandoff?.request)
        widgetPlayerHandoff = nil
    }

    func cancel() {
        cancelPendingOpening()
        widgetLaunchPresentationState.cancelAllWidgetPlayerHandoffs()
    }

    private func stageOpeningDestination(
        collectionId: String,
        transition: PlayerPresentationTransition,
        opensToken: Bool = false,
        initialTokenIndex: Int? = nil
    ) {
        playerPresentationTransition = transition
        playerConfig = nil
        openingDestination = CollectionOpeningDestination(
            collectionId: collectionId,
            opensToken: opensToken,
            initialTokenIndex: initialTokenIndex
                ?? viewingProgressSnapshot.progress(collectionId: collectionId)?.tokenIndex
        )
    }

    private func requestViewingProgressRefresh(
        resetScroll: Bool = false,
        prewarm: Bool = false
    ) {
        shouldResetScrollAfterViewingProgressRefresh =
            shouldResetScrollAfterViewingProgressRefresh || resetScroll
        progressRefresh.request(prewarm: prewarm)
    }

    private func openCollection(
        collectionId: String,
        intent: CollectionOpeningCoordinator.Intent,
        transition: PlayerPresentationTransition,
        opening: CollectionOpeningCoordinator,
        widgetHandoffRequest: WidgetLaunchPresentationState.Request? = nil
    ) async -> Bool {
        let widgetLaunchPresentationState = widgetLaunchPresentationState
        return await opening.open(
            collectionId: collectionId,
            intent: intent,
            preparation: collectionPreparation,
            present: { [weak self] destination in
                guard let self else { return }
                let config = dependencies.preparePlayerConfig(destination)
                if let widgetHandoffRequest {
                    if pendingWidgetHandoffRequest
                        == widgetHandoffRequest {
                        pendingWidgetHandoffRequest = nil
                    }
                    widgetPlayerHandoff = WidgetPlayerHandoff(
                        playerConfigID: config.id,
                        request: widgetHandoffRequest
                    )
                }
                switch transition {
                case .animated:
                    withAnimation(playerCrossfadeAnimation) {
                        playerPresentationTransition = transition
                        playerConfig = config
                    }
                case .instant:
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        playerPresentationTransition = transition
                        playerConfig = config
                    }
                }
                dependencies.emitSelectionHaptic()
            },
            discard: { [weak self] in
                guard let self else {
                    widgetLaunchPresentationState
                        .finishWidgetPlayerHandoff(
                            widgetHandoffRequest
                        )
                    return
                }
                finishPendingWidgetHandoff(widgetHandoffRequest)
            }
        )
    }

    private func finishPendingWidgetHandoff(
        _ request: WidgetLaunchPresentationState.Request?
    ) {
        guard let request,
              pendingWidgetHandoffRequest == request else {
            return
        }
        pendingWidgetHandoffRequest = nil
        widgetLaunchPresentationState.finishWidgetPlayerHandoff(
            request
        )
    }
}

private let playerCrossfadeAnimation =
    Animation.easeInOut(duration: 0.18)
