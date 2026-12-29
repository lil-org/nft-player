// ∅ 2026 lil org

import UIKit
import PlayerMediaCache
import PlayerCatalog
import PlayerSync
import PlayerPlayback

@MainActor
protocol MobilePlaybackSessionDisplay: AnyObject {

    var canRestartCollection: Bool { get }
    func navigate(_ direction: PlaybackNavigationDirection)
    func getCurrentPagePosition() -> PlayerPagePosition
    func flushPendingViewingProgress()

}

struct MobilePlayerFileShareItem {
    let fileURL: URL
    let previewTitle: String
    let previewImage: () -> UIImage?
    private let fileLease: DownloadableMediaFileLease

    init(
        fileURL: URL,
        previewTitle: String,
        fileLease: DownloadableMediaFileLease,
        previewImage: @escaping () -> UIImage?
    ) {
        self.fileURL = fileURL
        self.previewTitle = previewTitle
        self.previewImage = previewImage
        self.fileLease = fileLease
    }
}

typealias MobilePlayerDisplayMode = PlayerDisplayMode

extension PlayerDisplayMode {
    static func initialMode(
        for config: MobilePlayerConfig,
        collectionBrowserAvailable: Bool
    ) -> PlayerDisplayMode {
        initialMode(
            hasWidgetTokenInsertion: config.widgetTokenInsertion != nil,
            collectionBrowserAvailable: collectionBrowserAvailable
        )
    }
}

extension PlayerCollectionBrowserSupport {
    static func isAvailable(for config: MobilePlayerConfig) -> Bool {
        isAvailable(forCollectionId: config.collectionId)
    }
}

extension MobilePlayerFileShareItem {
    static func previewTitle(for token: GeneratedToken, progressText: String) -> String {
        let trimmedCollectionName = token.collectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDisplayName = token.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseTitle: String
        if !trimmedCollectionName.isEmpty {
            baseTitle = trimmedCollectionName
        } else if !trimmedDisplayName.isEmpty {
            baseTitle = trimmedDisplayName
        } else {
            baseTitle = Strings.nftPlayer
        }
        let trimmedProgressText = progressText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedProgressText.isEmpty ? baseTitle : "\(baseTitle) \(trimmedProgressText)"
    }
}

@MainActor
enum MobileCollectionBrowseMediaResolver {

    static func collectionBrowseAspectRatioProfile(
        snapshot: PlayerCollectionBrowseSnapshot
    ) -> AspectRatioProfile? {
        guard snapshot.itemCount > 0,
              let profile = MobileCollectionCatalog.collectionBrowseAspectRatioProfile(
                specificCollectionId: snapshot.collectionId,
                preparedCollection: snapshot.preparedCollection
              ),
              profile.isCompatible(withItemCount: snapshot.itemCount) else {
            return nil
        }
        return profile
    }
}

nonisolated enum MobileCollectionBrowseThumbnailWindowPreparationResult:
    Equatable,
    Sendable {
    case planned
    case committed
    case unavailable
    case superseded
}

@MainActor
final class MobileCollectionBrowseThumbnailWindowPreparationOrder {
    struct Claim: Equatable {
        let sequence: UInt64
    }

    private var nextSequence: UInt64 = 0
    private var latestCommittedSequence: UInt64 = 0

    func claim() -> Claim {
        nextSequence &+= 1
        return Claim(sequence: nextSequence)
    }

    func commitIfNewer(_ claim: Claim) -> Bool {
        guard claim.sequence > latestCommittedSequence else { return false }
        latestCommittedSequence = claim.sequence
        return true
    }

    func supersedePendingClaims() {
        nextSequence &+= 1
        latestCommittedSequence = nextSequence
    }
}

@MainActor
final class MobilePlaybackSession {

    enum ExternalDisplayUpdate {
        case focus, preload, progressFlush
    }

    private enum LifecycleState: Equatable {
        case active
        case disconnecting
        case disconnected
    }

    private static let collectionBrowseThumbnailWindowPreparationOrder =
        MobileCollectionBrowseThumbnailWindowPreparationOrder()

    let config: MobilePlayerConfig

    var id: UUID {
        config.id
    }

    var isActive: Bool {
        lifecycleState == .active
    }

    private weak var display: MobilePlaybackSessionDisplay?
    private let playback: PlayerPlaybackSession
    fileprivate let mediaWindowOwnerID = UUID()
    private weak var registry: MobilePlaybackSessionRegistry?
    private let clearActiveMediaWindow: @MainActor (UUID) -> Void
    private var lifecycleState = LifecycleState.active
    let thumbnailPlanner: any CollectionBrowseThumbnailWindowPlanning
    private let installDownloadableMediaWindow: @MainActor (
        PlayerDownloadableMediaWindow,
        UUID
    ) -> Void
    private var collectionBrowseThumbnailWindowPreparationTask:
        Task<Void, Never>?
    private var collectionBrowseThumbnailWindowPreparationGeneration: UInt = 0
    private var collectionBrowseThumbnailWindowPreparationCompletion:
        (@MainActor (
            MobileCollectionBrowseThumbnailWindowPreparationResult
        ) -> Void)?

    fileprivate init(
        config: MobilePlayerConfig,
        viewingSessionTracker: any PlayerViewingSessionTracking,
        thumbnailPlanner: any CollectionBrowseThumbnailWindowPlanning,
        installDownloadableMediaWindow: @escaping @MainActor (PlayerDownloadableMediaWindow, UUID) -> Void,
        clearActiveMediaWindow: @escaping @MainActor (UUID) -> Void,
        registry: MobilePlaybackSessionRegistry
    ) {
        self.config = config
        self.playback = PlayerPlaybackSession(config: config, tracker: viewingSessionTracker)
        self.thumbnailPlanner = thumbnailPlanner
        self.installDownloadableMediaWindow = installDownloadableMediaWindow
        self.clearActiveMediaWindow = clearActiveMediaWindow
        self.registry = registry
    }

    func attach(display: MobilePlaybackSessionDisplay) {
        guard lifecycleState == .active else { return }
        self.display = display
    }

    func stopAndDisconnect() {
        guard lifecycleState == .active else { return }
        lifecycleState = .disconnecting
        config.presentation?.cancel()
        let thumbnailWindowCompletion =
            detachPendingCollectionBrowseThumbnailWindowPreparation()
        playback.cancelPendingRestart()
        display?.flushPendingViewingProgress()
        display = nil
        thumbnailPlanner.imageSourcesCache.clear()
        lifecycleState = .disconnected
        registry?.disconnect(self)
        registry = nil
        thumbnailWindowCompletion?(.superseded)
    }

    @discardableResult
    func showOnExternalDisplay(
        _ token: GeneratedToken, media: PlayerMediaRequest? = nil, update: ExternalDisplayUpdate = .focus
    ) -> Bool {
        guard isActive, let registry else { return false }
        return registry.show(ExternalDisplayItem(token, media: media), from: self, update: update)
    }

    func goForward() {
        guard lifecycleState == .active else { return }
        playback.cancelPendingRestart()
        display?.navigate(.forward)
    }

    func goBack() {
        guard lifecycleState == .active else { return }
        playback.cancelPendingRestart()
        display?.navigate(.back)
    }

    @discardableResult
    func restartCollection() -> Task<Void, Never>? {
        guard isActive, let display, display.canRestartCollection else { return nil }
        let startingPage = display.getCurrentPagePosition()
        return playback.restart(
            ifCurrent: { [weak self, weak display] in
                guard let self, let display else { return false }
                return self.isActive && self.display === display && display.canRestartCollection
                    && display.getCurrentPagePosition() == startingPage
            },
            onCommit: { [weak self, weak display] _, token in
                guard let self, let display else { return }
                self.registry?.replayIfCurrent(token, from: self)
                display.navigate(.restartCollection)
            }
        )
    }

    func cancelPendingCollectionRestart() {
        playback.cancelPendingRestart()
    }

    func clearDownloadableMediaWindow() {
        guard lifecycleState != .disconnected else { return }
        let completion =
            detachPendingCollectionBrowseThumbnailWindowPreparation()
        clearActiveMediaWindow(mediaWindowOwnerID)
        completion?(.superseded)
    }

    func getToken(pagePosition: PlayerPagePosition) -> GeneratedToken? {
        activePlayback?.getToken(pagePosition: pagePosition)
    }

    func canRender(pagePosition: PlayerPagePosition) -> Bool {
        activePlayback?.canRender(pagePosition: pagePosition) ?? false
    }

    var pageBounds: ClosedRange<Int> {
        activePlayback?.pageBounds ?? 0...0
    }

    func pageLabel(pagePosition: PlayerPagePosition) -> String? {
        activePlayback?.pageLabel(pagePosition: pagePosition)
    }

    func isInsertedWidgetToken(pagePosition: PlayerPagePosition) -> Bool {
        activePlayback?.isInsertedWidgetToken(pagePosition: pagePosition) ?? false
    }

    func collectionBrowseSnapshot() -> PlayerCollectionBrowseSnapshot? {
        activePlayback?.collectionBrowseSnapshot()
    }

    func prepareCollectionBrowse(
        containing pagePosition: PlayerPagePosition
    ) -> PlayerCollectionBrowsePreparation? {
        activePlayback?.prepareCollectionBrowse(containing: pagePosition)
    }

    func commitCollectionBrowse(
        preparation: PlayerCollectionBrowsePreparation
    ) -> PlayerCollectionBrowsePositionResolution {
        guard let playback = activePlayback else { return .unavailable }
        let result = playback.commitCollectionBrowse(preparation)
        if case let .resolved(position) = result, let token = playback.getToken(pagePosition: position) {
            showOnExternalDisplay(token, update: .preload)
        }
        return result
    }

    func collectionBrowseThumbnailDescriptor(
        pagePosition: PlayerPagePosition
    ) -> DownloadableMediaDescriptor? {
        guard let context = collectionTokenContext(pagePosition: pagePosition) else {
            return nil
        }

        return MobileCollectionCatalog.collectionBrowseThumbnailDescriptor(
            specificCollectionId: context.collectionId,
            tokenIndex: context.tokenIndex,
            preparedCollection: playback.preparedCollection
        )
    }

    func webGenerativeToken(for token: GeneratedToken) -> CollectionTokens.Item? {
        guard let source = activePlayback?.source, let context = source.context(for: token) else { return nil }
        return TokenGenerator.webGenerativeToken(
            specificCollectionId: source.id,
            tokenIndex: context.tokenIndex,
            preparedCollection: source.preparedCollection
        )
    }

    func layoutInteractionState(
        displayMode: MobilePlayerDisplayMode,
        pagePosition: PlayerPagePosition?,
        collectionBrowserAvailable expectedCollectionBrowserAvailability: Bool? = nil
    ) -> MobilePlayerLayoutInteractionState {
        let currentDescriptor = pagePosition.flatMap {
            collectionBrowseThumbnailDescriptor(pagePosition: $0)
                ?? downloadableMediaDescriptor(pagePosition: $0)
        }
        let collectionBrowserAvailable = expectedCollectionBrowserAvailability
            ?? PlayerCollectionBrowserSupport.isAvailable(for: currentDescriptor)
        guard let pagePosition,
              collectionTokenContext(pagePosition: pagePosition) != nil,
              collectionBrowserAvailable else {
            return MobilePlayerLayoutInteractionState(
                displayMode: displayMode,
                pagePosition: pagePosition,
                collectionBrowserAvailable: false,
                currentDescriptor: nil,
                browserSwitchMode: .animated
            )
        }

        return MobilePlayerLayoutInteractionState(
            displayMode: displayMode,
            pagePosition: pagePosition,
            collectionBrowserAvailable: true,
            currentDescriptor: currentDescriptor,
            browserSwitchMode: isInsertedWidgetToken(pagePosition: pagePosition)
                ? .offscreenInsertion
                : .animated
        )
    }

    func prepareDownloadableMediaWindow(
        pagePosition: PlayerPagePosition,
        direction: DownloadableMediaCache.PrefetchDirection
    ) -> PlayerDownloadableMediaWindow? {
        guard lifecycleState == .active else { return nil }
        let completion =
            detachPendingCollectionBrowseThumbnailWindowPreparation()
        guard let window = playback.downloadableMediaWindow(
            pagePosition: pagePosition,
            direction: direction
        ) else {
            clearActiveMediaWindow(mediaWindowOwnerID)
            completion?(.superseded)
            return nil
        }
        Self.collectionBrowseThumbnailWindowPreparationOrder
            .supersedePendingClaims()

        installDownloadableMediaWindow(window, mediaWindowOwnerID)
        completion?(.superseded)
        return window
    }

    func prepareCollectionBrowseThumbnailWindow(
        _ request: CollectionBrowseThumbnailWindowRequest,
        snapshot explicitSnapshot: PlayerCollectionBrowseSnapshot? = nil,
        shouldApply: @escaping @MainActor () -> Bool = { true },
        completion: @escaping @MainActor (
            MobileCollectionBrowseThumbnailWindowPreparationResult
        ) -> Void = { _ in }
    ) {
        guard lifecycleState == .active else {
            completion(.superseded)
            return
        }
        let supersededCompletion =
            detachPendingCollectionBrowseThumbnailWindowPreparation()
        guard let snapshot = explicitSnapshot ?? collectionBrowseSnapshot() else {
            thumbnailPlanner.imageSourcesCache.clear()
            clearActiveMediaWindow(mediaWindowOwnerID)
            supersededCompletion?(.superseded)
            completion(.unavailable)
            return
        }
        let generation = collectionBrowseThumbnailWindowPreparationGeneration
        let claim = Self.collectionBrowseThumbnailWindowPreparationOrder.claim()
        let plan = CollectionBrowseThumbnailWindowPlanRequest(
            snapshot: snapshot,
            window: request,
            cachedImages: DownloadableMediaCache.shared.decodedImageSnapshot()
        )
        collectionBrowseThumbnailWindowPreparationCompletion = completion
        collectionBrowseThumbnailWindowPreparationTask = Task { [weak self, thumbnailPlanner] in
            let preparedWindow = await thumbnailPlanner.makeWindow(for: plan)
            guard let self,
                  self.collectionBrowseThumbnailWindowPreparationGeneration
                    == generation else {
                return
            }
            self.collectionBrowseThumbnailWindowPreparationTask = nil
            let completion =
                self.collectionBrowseThumbnailWindowPreparationCompletion
            self.collectionBrowseThumbnailWindowPreparationCompletion = nil
            guard !Task.isCancelled,
                  self.lifecycleState == .active else {
                completion?(.superseded)
                return
            }
            let hasPreparedImageSources = preparedWindow != nil
                || thumbnailPlanner.imageSourcesCache.cachedImageSources(
                    snapshot: snapshot,
                    tokenIndex: request.tokenIndex
                ) != nil
            guard hasPreparedImageSources else {
                if self.collectionBrowseSnapshot() == snapshot,
                   shouldApply() {
                    self.clearActiveMediaWindow(self.mediaWindowOwnerID)
                }
                completion?(.unavailable)
                return
            }
            guard self.collectionBrowseSnapshot() == snapshot,
                  shouldApply(),
                  Self.collectionBrowseThumbnailWindowPreparationOrder
                    .commitIfNewer(claim) else {
                completion?(.planned)
                return
            }
            if let preparedWindow {
                self.installDownloadableMediaWindow(preparedWindow, self.mediaWindowOwnerID)
            } else {
                self.clearActiveMediaWindow(self.mediaWindowOwnerID)
            }
            completion?(.committed)
        }
        supersededCompletion?(.superseded)
    }

    func cancelPendingCollectionBrowseThumbnailWindowPreparation() {
        let completion =
            detachPendingCollectionBrowseThumbnailWindowPreparation()
        completion?(.superseded)
    }

    private func detachPendingCollectionBrowseThumbnailWindowPreparation()
        -> (@MainActor (
            MobileCollectionBrowseThumbnailWindowPreparationResult
        ) -> Void)? {
        collectionBrowseThumbnailWindowPreparationGeneration &+= 1
        collectionBrowseThumbnailWindowPreparationTask?.cancel()
        collectionBrowseThumbnailWindowPreparationTask = nil
        let completion = collectionBrowseThumbnailWindowPreparationCompletion
        collectionBrowseThumbnailWindowPreparationCompletion = nil
        return completion
    }

    func downloadableMediaDescriptor(
        pagePosition: PlayerPagePosition
    ) -> DownloadableMediaDescriptor? {
        guard let context = downloadableMediaTokenContext(pagePosition: pagePosition) else {
            return nil
        }

        return playback.source.mediaDescriptor(at: context.tokenIndex)
    }

    func hasNavigationDestination(
        from pagePosition: PlayerPagePosition,
        direction: PlaybackNavigationDirection
    ) -> Bool {
        activePlayback?.destination(from: pagePosition, direction: direction) != nil
    }

    func markViewed(
        pagePosition: PlayerPagePosition,
        hasViewedToEnd: Bool = false
    ) -> PlayerViewingPosition? {
        activePlayback?.markViewed(pagePosition: pagePosition, hasViewedToEnd: hasViewedToEnd)
    }

    func acknowledgeIntentionalViewingPosition() {
        activePlayback?.acknowledgeIntentionalViewingPosition()
    }

    func progress(
        pagePosition: PlayerPagePosition,
        resolvedToken: GeneratedToken
    ) -> PlayerViewingPosition? {
        activePlayback?.progress(
            pagePosition: pagePosition,
            resolvedToken: resolvedToken
        )
    }

    func downloadedFileShareItem(
        pagePosition: PlayerPagePosition
    ) async -> MobilePlayerFileShareItem? {
        guard let dataSource = activePlayback,
              let context = downloadableMediaTokenContext(
                dataSource: dataSource,
                pagePosition: pagePosition
              ),
              let descriptor = dataSource.source.mediaDescriptor(at: context.tokenIndex) else {
            return nil
        }

        let cache = DownloadableMediaCache.shared
        let fileLease = cache.fileLease(for: descriptor)
        let fileURL: URL?
        if let knownFileURL = cache.knownLocalFileURL(for: descriptor) {
            fileURL = knownFileURL
        } else {
            fileURL = await cache.existingFileURL(for: descriptor)
        }
        guard !Task.isCancelled,
              downloadableMediaDescriptor(pagePosition: pagePosition) == descriptor,
              let fileURL,
              let token = dataSource.getToken(pagePosition: pagePosition) else {
            fileLease.release()
            return nil
        }
        return MobilePlayerFileShareItem(
            fileURL: fileURL,
            previewTitle: MobilePlayerFileShareItem.previewTitle(
                for: token,
                progressText: dataSource.pageLabel(pagePosition: pagePosition)
                    ?? Strings.pagePosition(
                        current: context.tokenIndex + 1,
                        total: context.tokenCount
                    )
            ),
            fileLease: fileLease
        ) {
            cache.cachedDecodedImage(for: descriptor)
        }
    }

    func startPagePosition() -> PlayerPagePosition {
        activePlayback?.startPagePosition ?? .initial
    }

    private var activePlayback: PlayerPlaybackSession? {
        lifecycleState == .disconnected ? nil : playback
    }

    private func downloadableMediaTokenContext(
        pagePosition: PlayerPagePosition
    ) -> PlayerTokenContext? {
        guard let dataSource = activePlayback else { return nil }
        return downloadableMediaTokenContext(
            dataSource: dataSource,
            pagePosition: pagePosition
        )
    }

    private func collectionTokenContext(
        pagePosition: PlayerPagePosition
    ) -> PlayerTokenContext? {
        activePlayback?.collectionTokenContext(pagePosition: pagePosition)
    }

    private func downloadableMediaTokenContext(
        dataSource: PlayerPlaybackSession,
        pagePosition: PlayerPagePosition
    ) -> PlayerTokenContext? {
        guard dataSource.source.hasMediaDescriptors else { return nil }
        return dataSource.collectionTokenContext(pagePosition: pagePosition)
    }
}

@MainActor
final class MobilePlaybackSessionRegistry {

    struct Dependencies {
        let makeViewingSessionTracker:
            @MainActor (String) -> any PlayerViewingSessionTracking
        let clearActiveMediaWindow: @MainActor (UUID) -> Void
        let cancelAllMediaDownloads: @MainActor () -> Void
        var makeThumbnailPlanner: @MainActor () -> any CollectionBrowseThumbnailWindowPlanning = {
            CollectionBrowseThumbnailWindowPlanner()
        }
        var installDownloadableMediaWindow: @MainActor (PlayerDownloadableMediaWindow, UUID) -> Void = {
            DownloadableMediaCache.shared.prepareWindow($0, ownerId: $1)
        }
        var preloadArtworkDependency: @MainActor (String) -> Void = { _ in }
        var setPlaybackActive: @MainActor (Bool) -> Void = { _ in }
        var renderExternalDisplay: @MainActor (ExternalDisplayItem?, _ replay: Bool) -> Void = { _, _ in }

        fileprivate static let live = Dependencies(
            makeViewingSessionTracker: {
                PlayerViewingSessionTracker(continueViewingCollectionId: $0)
            },
            clearActiveMediaWindow: {
                DownloadableMediaCache.shared.clearActiveWindow(ownerId: $0)
            },
            cancelAllMediaDownloads: {
                DownloadableMediaCache.shared.cancelAllDownloads()
            },
            preloadArtworkDependency: preloadPersistentArtworkDependency,
            setPlaybackActive: { active in
                UIApplication.shared.isIdleTimerDisabled = active
                NativeMetalCardView.resetMotionCalibration()
            },
            renderExternalDisplay: ExternalDisplayViewController.show
        )

        @MainActor
        private static func preloadPersistentArtworkDependency(_ collectionId: String) {
            Task(priority: .utility) {
                try? await ArtworkContentResolver.prepareCollection(collectionId: collectionId)
            }
        }
    }

    private struct Entry {
        let session: MobilePlaybackSession
        var item: ExternalDisplayItem?
    }

    private let dependencies: Dependencies
    private var activeSessions = [Entry]()

    private var externalDisplayOwner: Entry? {
        activeSessions.last { $0.item != nil }
    }

    var activeSessionCount: Int {
        activeSessions.count
    }

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    func startSession(config: MobilePlayerConfig) -> MobilePlaybackSession {
        let session = MobilePlaybackSession(
            config: config,
            viewingSessionTracker: dependencies.makeViewingSessionTracker(config.collectionId),
            thumbnailPlanner: dependencies.makeThumbnailPlanner(),
            installDownloadableMediaWindow: dependencies.installDownloadableMediaWindow,
            clearActiveMediaWindow: dependencies.clearActiveMediaWindow,
            registry: self
        )
        activeSessions.append(Entry(session: session))
        if activeSessions.count == 1 { dependencies.setPlaybackActive(true) }
        if TokenGenerator.needsArtworkPreparation(collectionId: config.collectionId) {
            dependencies.preloadArtworkDependency(config.collectionId)
        }
        return session
    }

    fileprivate func show(
        _ item: ExternalDisplayItem, from session: MobilePlaybackSession, update: MobilePlaybackSession.ExternalDisplayUpdate
    ) -> Bool {
        guard let index = activeSessions.firstIndex(where: { $0.session === session }) else { return false }
        switch update {
        case .focus:
            activeSessions.remove(at: index)
            activeSessions.append(Entry(session: session, item: item))
        case .preload, .progressFlush:
            guard let previous = activeSessions[index].item,
                  update == .progressFlush || previous.token == item.token else { return false }
            activeSessions[index].item = item
            guard externalDisplayOwner?.session === session else { return true }
        }
        dependencies.renderExternalDisplay(item, false)
        return true
    }

    fileprivate func replayIfCurrent(_ token: GeneratedToken, from session: MobilePlaybackSession) {
        guard let owner = externalDisplayOwner, owner.session === session,
              let item = owner.item, item.token == token else { return }
        dependencies.renderExternalDisplay(item, true)
    }

    fileprivate func disconnect(_ session: MobilePlaybackSession) {
        guard let index = activeSessions.firstIndex(where: { $0.session === session }) else { return }
        let wasOwner = externalDisplayOwner?.session === session
        activeSessions.remove(at: index)
        if wasOwner {
            let previous = activeSessions.last { $0.session.isActive && $0.item != nil }
            dependencies.renderExternalDisplay(previous?.item, false)
        }
        if activeSessions.isEmpty {
            dependencies.setPlaybackActive(false)
            dependencies.cancelAllMediaDownloads()
        } else {
            dependencies.clearActiveMediaWindow(session.mediaWindowOwnerID)
        }
    }
}

@MainActor
final class MobilePlaybackController {

    static let shared = MobilePlaybackController()

    private let registry = MobilePlaybackSessionRegistry(dependencies: .live)

    private init() {}

    func startSession(config: MobilePlayerConfig) -> MobilePlaybackSession {
        registry.startSession(config: config)
    }
}

enum MobilePlayerPrewarmer {

    static func scheduleAfterLaunch(continueViewingProgress: MobileViewingProgress?, initialCollectionIds: [String]) {
        AutoReloadingWebView.scheduleFirstUsePrewarm()
        PlayerTokenPrewarmer.scheduleAfterLaunch(
            continueViewingProgress: continueViewingProgress,
            initialCollectionIds: initialCollectionIds
        )
    }
}
