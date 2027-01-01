import QuartzCore
import PlayerMediaCache
import UIKit
import PlayerPlayback

@MainActor
final class MobilePlayerCollectionBrowserScrollCoordinator {
    enum FocusPublicationCadence {
        case immediate
        case continuous
    }

    struct Snapshot {
        let publicationState: PlayerCollectionScrollPublicationState?
        let hasFinishedInitialPositioning: Bool
        let focusedTokenIndex: Int?
        let forcedFocusedTokenIndex: Int?
        let retainedFocusFocalBias: PlayerCollectionScrollFocalBias?
        let lastEmittedFocusedTokenIndex: Int?
        let lastScrollOffsetY: CGFloat?
        let lastPrefetchDirection: PlayerMediaPrefetchDirection
    }

    struct ContentAccess {
        let pagePosition: @MainActor (Int) -> PlayerPagePosition?
        let publishFocusedPagePosition: @MainActor (
            PlayerPagePosition
        ) -> Void
        let publishSettledPosition: @MainActor (
            PlayerCollectionScrollPublication
        ) -> Bool
        let performScheduledScrollObservation: @MainActor () -> Void
        let scrollMotionAnimationDidExpire: @MainActor () -> Void
    }

    private static let continuousFocusPublicationInterval: CFTimeInterval =
        1 / 12
    private static let scrollMotionAnimationTimeout: TimeInterval = 2

    private var contentAccess: ContentAccess?
    private var positioningGeneration: UInt = 0
    private var pendingFocusedTokenIndex: Int?
    private var lastFocusPublicationTime: CFTimeInterval?
    private var hasAcknowledgedCurrentDrag = false
    private var scrollUpdateTask: Task<Void, Never>?
    private var focusPublicationTask: Task<Void, Never>?
    private var scrollMotionAnimationTimeoutTask: Task<Void, Never>?
    private var isInvalidated = false

    private(set) var isActive = false
    private(set) var isApplyingPosition = false
    private(set) var isScrollMotionActive = false
    private(set) var settlementGeneration: UInt = 0
    private(set) var publicationState: PlayerCollectionScrollPublicationState?
    private(set) var hasFinishedInitialPositioning = false
    var focusedTokenIndex: Int?
    private(set) var forcedFocusedTokenIndex: Int?
    private(set) var retainedFocusFocalBias: PlayerCollectionScrollFocalBias?
    private(set) var lastEmittedFocusedTokenIndex: Int?
    var lastScrollOffsetY: CGFloat?
    private(set) var dragStartContentOffsetY: CGFloat?
    private(set) var lastPrefetchDirection:
        PlayerMediaPrefetchDirection = .forward

    func configure(contentAccess: ContentAccess) {
        guard !isInvalidated else { return }
        self.contentAccess = contentAccess
    }

    func snapshot() -> Snapshot {
        Snapshot(
            publicationState: publicationState,
            hasFinishedInitialPositioning: hasFinishedInitialPositioning,
            focusedTokenIndex: focusedTokenIndex,
            forcedFocusedTokenIndex: forcedFocusedTokenIndex,
            retainedFocusFocalBias: retainedFocusFocalBias,
            lastEmittedFocusedTokenIndex: lastEmittedFocusedTokenIndex,
            lastScrollOffsetY: lastScrollOffsetY,
            lastPrefetchDirection: lastPrefetchDirection
        )
    }

    func restore(
        _ snapshot: Snapshot,
        exactGeometry: Bool,
        currentOffsetY: CGFloat,
        makeBias: (Int) -> PlayerCollectionScrollFocalBias?
    ) {
        guard !isInvalidated else { return }
        let savedBias = exactGeometry ? snapshot.retainedFocusFocalBias : nil
        let bias = savedBias ?? snapshot.forcedFocusedTokenIndex.flatMap(makeBias)
        publicationState = snapshot.publicationState
        hasFinishedInitialPositioning = snapshot.hasFinishedInitialPositioning
        focusedTokenIndex = snapshot.focusedTokenIndex
        forcedFocusedTokenIndex = snapshot.forcedFocusedTokenIndex
        retainedFocusFocalBias = bias
        lastEmittedFocusedTokenIndex = snapshot.lastEmittedFocusedTokenIndex
        lastScrollOffsetY = exactGeometry ? snapshot.lastScrollOffsetY : currentOffsetY
        lastPrefetchDirection = snapshot.lastPrefetchDirection
    }

    func retainFocus(_ tokenIndex: Int?, bias: PlayerCollectionScrollFocalBias?) {
        guard !isInvalidated else { return }
        forcedFocusedTokenIndex = tokenIndex
        retainedFocusFocalBias = tokenIndex == nil ? nil : bias
    }

    func commitFocus(_ tokenIndex: Int, bias: PlayerCollectionScrollFocalBias?) {
        guard !isInvalidated else { return }
        focusedTokenIndex = tokenIndex
        retainFocus(tokenIndex, bias: bias)
    }

    func resolvedAnchor(candidate: Int?, itemCount: Int, columnCount: Int) -> Int? {
        guard !isInvalidated else { return nil }
        let resolved = PlayerCollectionScrollPolicy.resolvedAnchorIndex(
            retainedIndex: forcedFocusedTokenIndex,
            candidateIndex: candidate,
            itemCount: itemCount,
            configuredColumnCount: columnCount
        )
        if resolved != forcedFocusedTokenIndex { forcedFocusedTokenIndex = nil }
        return resolved
    }

    func adjustedFocalPoint(_ point: CGPoint, geometry: PlayerCollectionScrollFocalGeometry) -> CGPoint {
        guard !isInvalidated, let bias = retainedFocusFocalBias else { return point }
        let minimum = geometry.firstItemCenter.y
        let maximum = geometry.lastItemCenter.y
        if bias.isExpired(at: point.y, minimumFocalY: minimum, maximumFocalY: maximum) {
            retainedFocusFocalBias = nil
            return point
        }
        return bias.adjustedFocalPoint(from: point, minimumFocalY: minimum, maximumFocalY: maximum)
    }

    func setActive(_ active: Bool) {
        guard !isInvalidated else { return }
        isActive = active
    }

    func setApplyingPosition(_ applying: Bool) {
        guard !isInvalidated else { return }
        isApplyingPosition = applying
    }

    func beginPositioning() -> UInt {
        cancelPositioning()
        return positioningGeneration
    }

    func cancelPositioning() {
        guard !isInvalidated else { return }
        positioningGeneration &+= 1
        cancelScheduledScrollUpdate()
        cancelPendingFocusPublication(resetLastPublicationTime: false)
    }

    func isCurrentPositioningGeneration(_ generation: UInt) -> Bool {
        !isInvalidated && positioningGeneration == generation
    }

    func beginPublicationPositioning(
        at tokenIndex: Int,
        snapshotChanged: Bool
    ) {
        guard !isInvalidated else { return }
        if hasFinishedInitialPositioning, !snapshotChanged {
            if publicationState == nil {
                publicationState = PlayerCollectionScrollPublicationState(
                    initialIndex: tokenIndex
                )
                publicationState?.finishInitialPositioning()
            }
            publicationState?.beginProgrammaticPositioning(at: tokenIndex)
        } else {
            publicationState = PlayerCollectionScrollPublicationState(
                initialIndex: tokenIndex
            )
            hasFinishedInitialPositioning = false
        }
    }

    func resetInitialPositioning(
        at tokenIndex: Int?,
        resetsLastEmittedFocus: Bool
    ) {
        guard !isInvalidated else { return }
        publicationState = tokenIndex.map {
            PlayerCollectionScrollPublicationState(initialIndex: $0)
        }
        hasFinishedInitialPositioning = false
        focusedTokenIndex = tokenIndex
        if resetsLastEmittedFocus {
            lastEmittedFocusedTokenIndex = nil
        }
    }

    func finishPositioning() {
        guard !isInvalidated else { return }
        if !hasFinishedInitialPositioning {
            finishInitialPositioning()
        } else {
            publicationState?.finishProgrammaticPositioning()
        }
        isApplyingPosition = false
    }

    func finishInitialPositioning() {
        guard !isInvalidated else { return }
        hasFinishedInitialPositioning = true
        publicationState?.finishInitialPositioning()
    }

    func observe(
        tokenIndex: Int,
        focusCadence: FocusPublicationCadence
    ) {
        guard !isInvalidated else { return }
        publicationState?.observeCandidate(tokenIndex)
        publishFocus(tokenIndex: tokenIndex, cadence: focusCadence)
    }

    func publishFocus(
        tokenIndex: Int,
        cadence: FocusPublicationCadence
    ) {
        guard !isInvalidated else { return }
        focusedTokenIndex = tokenIndex
        switch cadence {
        case .immediate:
            cancelPendingFocusPublication(resetLastPublicationTime: false)
            emitFocus(tokenIndex: tokenIndex)

        case .continuous:
            guard isActive else { return }
            if lastEmittedFocusedTokenIndex == tokenIndex {
                cancelPendingFocusPublication(resetLastPublicationTime: false)
                return
            }
            pendingFocusedTokenIndex = tokenIndex
            let now = CACurrentMediaTime()
            let elapsed = lastFocusPublicationTime.map { now - $0 }
                ?? Self.continuousFocusPublicationInterval
            guard elapsed < Self.continuousFocusPublicationInterval else {
                cancelPendingFocusPublication(resetLastPublicationTime: false)
                emitFocus(tokenIndex: tokenIndex)
                return
            }
            guard focusPublicationTask == nil else { return }

            let delay = Self.continuousFocusPublicationInterval - elapsed
            focusPublicationTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, !self.isInvalidated else { return }
                self.focusPublicationTask = nil
                guard let tokenIndex = self.pendingFocusedTokenIndex else {
                    return
                }
                self.pendingFocusedTokenIndex = nil
                self.emitFocus(tokenIndex: tokenIndex)
            }
        }
    }

    func cancelPendingFocusPublication(resetLastPublicationTime: Bool) {
        focusPublicationTask?.cancel()
        focusPublicationTask = nil
        pendingFocusedTokenIndex = nil
        if resetLastPublicationTime {
            lastFocusPublicationTime = nil
        }
    }

    func settle(hasViewedToEnd: Bool) {
        guard !isInvalidated else { return }
        publishSettledPosition(publicationState?.settle(hasViewedToEnd: hasViewedToEnd))
    }

    func didRecordSelection(at tokenIndex: Int) {
        guard !isInvalidated else { return }
        publicationState?.observeCandidate(tokenIndex)
        _ = publicationState?.finalFlush()
    }

    func finalFlush(hasViewedToEnd: Bool) {
        guard !isInvalidated else { return }
        publishSettledPosition(publicationState?.finalFlush(hasViewedToEnd: hasViewedToEnd))
    }

    private func publishSettledPosition(_ publication: PlayerCollectionScrollPublication?) {
        guard let publication else { return }
        if contentAccess?.publishSettledPosition(publication) != true {
            publicationState?.retryPublication(of: publication)
        }
    }

    func beginSettlement() {
        guard !isInvalidated else { return }
        settlementGeneration &+= 1
        cancelScheduledScrollUpdate()
    }

    func beginScrollMotion() -> Bool {
        guard !isInvalidated, !isScrollMotionActive else { return false }
        isScrollMotionActive = true
        return true
    }

    func endScrollMotion() {
        guard !isInvalidated else { return }
        isScrollMotionActive = false
        cancelScrollMotionAnimationTimeout()
    }

    func beginDrag(
        contentOffsetY: CGFloat,
        clampedContentOffsetY: CGFloat
    ) -> Bool {
        guard !isInvalidated else { return false }
        lastScrollOffsetY = contentOffsetY
        dragStartContentOffsetY = clampedContentOffsetY
        hasAcknowledgedCurrentDrag = false
        return beginScrollMotion()
    }

    func resetDragState() {
        guard !isInvalidated else { return }
        dragStartContentOffsetY = nil
        hasAcknowledgedCurrentDrag = false
    }

    func markCurrentDragAcknowledged() -> Bool {
        guard !isInvalidated, !hasAcknowledgedCurrentDrag else { return false }
        hasAcknowledgedCurrentDrag = true
        return true
    }

    func acknowledgeIntentionalScrollIfNeeded(
        clampedContentOffsetY: CGFloat,
        epsilon: CGFloat
    ) -> Bool {
        guard !isInvalidated,
              !hasAcknowledgedCurrentDrag,
              let dragStartContentOffsetY,
              abs(clampedContentOffsetY - dragStartContentOffsetY) > epsilon else {
            return false
        }
        hasAcknowledgedCurrentDrag = true
        return true
    }

    func observeContentOffset(_ contentOffsetY: CGFloat) -> CGFloat? {
        guard !isInvalidated else { return nil }
        let previousOffsetY = lastScrollOffsetY
        lastScrollOffsetY = contentOffsetY
        return previousOffsetY
    }

    func adjustDragStartContentOffset(by offsetDeltaY: CGFloat) {
        guard !isInvalidated, let dragStartContentOffsetY else { return }
        self.dragStartContentOffsetY = dragStartContentOffsetY + offsetDeltaY
    }

    func updatePrefetchDirection(
        offsetDelta: CGFloat,
        epsilon: CGFloat
    ) -> PlayerMediaPrefetchDirection? {
        guard !isInvalidated, abs(offsetDelta) > epsilon else { return nil }
        lastPrefetchDirection = offsetDelta > 0 ? .forward : .backward
        return lastPrefetchDirection
    }

    func setPrefetchDirection(
        _ direction: PlayerMediaPrefetchDirection
    ) {
        guard !isInvalidated else { return }
        lastPrefetchDirection = direction
    }

    func scheduleScrollUpdate() {
        guard !isInvalidated, scrollUpdateTask == nil else { return }
        scrollUpdateTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self, !self.isInvalidated else { return }
            self.scrollUpdateTask = nil
            guard self.isActive,
                  self.hasFinishedInitialPositioning,
                  !self.isApplyingPosition else {
                return
            }
            self.contentAccess?.performScheduledScrollObservation()
        }
    }

    func cancelScheduledScrollUpdate() {
        scrollUpdateTask?.cancel()
        scrollUpdateTask = nil
    }

    func scheduleScrollMotionAnimationTimeout() {
        guard !isInvalidated, isScrollMotionActive else { return }
        cancelScrollMotionAnimationTimeout()
        scrollMotionAnimationTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.scrollMotionAnimationTimeout))
            guard !Task.isCancelled, let self, !self.isInvalidated, self.isScrollMotionActive else { return }
            self.scrollMotionAnimationTimeoutTask = nil
            self.contentAccess?.scrollMotionAnimationDidExpire()
        }
    }

    func cancelScrollMotionAnimationTimeout() {
        scrollMotionAnimationTimeoutTask?.cancel()
        scrollMotionAnimationTimeoutTask = nil
    }

#if DEBUG
    var isScrollMotionAnimationTimeoutScheduled: Bool {
        scrollMotionAnimationTimeoutTask != nil
    }
#endif

    func invalidate() {
        guard !isInvalidated else { return }
        cancelPositioning()
        cancelScrollMotionAnimationTimeout()
        isInvalidated = true
        contentAccess = nil
    }

    private func emitFocus(tokenIndex: Int) {
        guard isActive,
              lastEmittedFocusedTokenIndex != tokenIndex,
              let pagePosition = contentAccess?.pagePosition(tokenIndex) else {
            return
        }
        lastEmittedFocusedTokenIndex = tokenIndex
        lastFocusPublicationTime = CACurrentMediaTime()
        contentAccess?.publishFocusedPagePosition(pagePosition)
    }
}
