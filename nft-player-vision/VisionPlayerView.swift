// ∅ 2026 lil org

import Observation
import PlayerMediaCache
import SwiftUI
import UIKit
import PlayerMedia
import PlayerPlayback
import PlayerSync

private let visionPlayerTitlePillWidth: CGFloat = 280
private let visionPlayerCompactTitlePillWidth: CGFloat = 104

typealias VisionPlayerConfig = PlayerPlaybackConfiguration

struct VisionPlayerView: View {
    
    let playerModel: VisionPlayerModel
    let onDismiss: () -> Void
    @State private var navigationBridge = VisionPlayerNavigationBridge()
    
    var body: some View {
        VisionPlayerPagerView(
            playerModel: playerModel,
            navigationBridge: navigationBridge
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .ornament(
            visibility: .visible,
            attachmentAnchor: .scene(.top),
            contentAlignment: .bottom
        ) {
            playerOrnament
                .padding(
                    .horizontal,
                    VisionOrnamentMetrics.horizontalPadding + VisionOrnamentMetrics.sideControlReservedWidth
                )
                .padding(.bottom, VisionOrnamentMetrics.bottomPadding)
        }
        .task(id: playerModel.currentToken.fullCollectionId) {
            guard TokenGenerator.needsArtworkPreparation(
                collectionId: playerModel.currentToken.fullCollectionId
            ) else { return }
            try? await ArtworkContentResolver.prepareCollection(
                collectionId: playerModel.currentToken.fullCollectionId
            )
        }
        .onDisappear {
            playerModel.cancelPendingCollectionRestart()
            DownloadableMediaCache.shared.clearActiveWindow(ownerId: playerModel.id)
        }
    }

    private var playerOrnament: some View {
        ViewThatFits(in: .horizontal) {
            playerOrnamentContent {
                playerTitlePill
            }
            playerOrnamentContent {
                compactPlayerTitlePill
            }
            playerActionControlsGroup
        }
    }

    private func playerOrnamentContent<Title: View>(
        @ViewBuilder title: () -> Title
    ) -> some View {
        HStack(spacing: VisionOrnamentMetrics.spacing) {
            title()
            playerActionControlsGroup
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var playerActionControlsGroup: some View {
        HStack(spacing: VisionOrnamentMetrics.controlGroupSpacing) {
            playerNavigationControls
            playerCompletionControls
            playerBookmarkButton
            moreMenu
        }
        .visionOrnamentControlGroupStyle()
    }

    private var playerTitlePill: some View {
        VStack(spacing: 2) {
            Text(playerModel.currentToken.collectionName)
                .font(.headline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)

            if !playerModel.currentPageLabel.isEmpty {
                Text(playerModel.currentPageLabel)
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 16)
        .frame(
            width: visionPlayerTitlePillWidth,
            height: VisionOrnamentMetrics.controlGroupHeight
        )
        .background(.ultraThinMaterial, in: Capsule())
        .clipShape(Capsule())
        .accessibilityElement(children: .combine)
    }

    private var compactPlayerTitlePill: some View {
        Text(compactPlayerTitleText)
            .font(.caption.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .padding(.horizontal, 12)
            .frame(
                width: visionPlayerCompactTitlePillWidth,
                height: VisionOrnamentMetrics.controlGroupHeight
            )
            .background(.ultraThinMaterial, in: Capsule())
            .clipShape(Capsule())
            .accessibilityLabel(Text(compactPlayerTitleText))
    }

    private var compactPlayerTitleText: String {
        playerModel.currentPageLabel.isEmpty
            ? playerModel.currentToken.collectionName
            : playerModel.currentPageLabel
    }

    private var playerNavigationControls: some View {
        HStack(spacing: VisionOrnamentMetrics.controlGroupSpacing) {
            VisionOrnamentIconButton(
                image: Images.back,
                accessibilityLabel: Strings.back,
                action: goBack
            )
            .keyboardShortcut("[", modifiers: .command)
            .disabled(!playerModel.canGoBack)

            VisionOrnamentIconButton(
                image: Images.forward,
                accessibilityLabel: Strings.forward,
                action: goForward
            )
            .keyboardShortcut("]", modifiers: .command)
            .disabled(!playerModel.canGoForward)
        }
    }

    @ViewBuilder
    private var playerCompletionControls: some View {
        if playerModel.showsCompletionControls {
            VisionOrnamentIconButton(
                image: Images.viewAgain,
                accessibilityLabel: Strings.viewAgain,
                action: viewAgain
            )

            VisionOrnamentIconButton(
                image: Images.finish,
                accessibilityLabel: Strings.finish,
                action: onDismiss
            )
        }
    }

    @ViewBuilder
    private var playerBookmarkButton: some View {
        if playerModel.canBookmarkCurrentToken {
            VisionOrnamentIconButton(
                image: playerModel.isCurrentTokenBookmarked ? Images.bookmarkFill : Images.bookmark,
                accessibilityLabel: playerModel.isCurrentTokenBookmarked ? Strings.removeBookmark : Strings.bookmark,
                action: toggleCurrentTokenBookmark
            )
            .disabled(!playerModel.canToggleCurrentTokenBookmark)
        }
    }

    private var moreMenu: some View {
        Menu {
            Button(Strings.viewOnBlockExplorer, action: viewOnWeb)
                .disabled(playerModel.currentToken.url == nil)
        } label: {
            VisionOrnamentIconLabel(image: Images.ellipsis)
        }
        .menuIndicator(.hidden)
        .visionOrnamentIconControlStyle()
        .accessibilityLabel(Strings.more)
    }
    
    private func viewOnWeb() {
        if let url = playerModel.currentToken.url {
            UIApplication.shared.open(url)
        }
    }

    private func goBack() {
        navigationBridge.goBack(animated: false)
    }

    private func goForward() {
        navigationBridge.goForward(animated: false)
    }

    private func viewAgain() {
        guard let pager = navigationBridge.pageController else { return }
        playerModel.restartCollection { [weak pager] in pager?.canRestartCollection == true }
    }

    private func toggleCurrentTokenBookmark() {
        playerModel.toggleCurrentTokenBookmark()
    }

}

@MainActor
final class VisionPlayerModelOwner {

    private let config: VisionPlayerConfig

    init(config: VisionPlayerConfig) {
        self.config = config
    }

    lazy var model = VisionPlayerModel(config: config)

}

@MainActor @Observable
final class VisionPlayerModel {

    let id: UUID
    private let playback: PlayerPlaybackSession
    private var displayState: VisionPlayerDisplayState
    private let bookmarkController: PlayerBookmarkController

    init(
        config: VisionPlayerConfig,
        progressStore: PlayerViewingProgressStore = .shared,
        bookmarkController: PlayerBookmarkController = PlayerBookmarkController()
    ) {
        self.bookmarkController = bookmarkController
        id = config.id
        let playback = PlayerPlaybackSession(
            config: config,
            tracker: PlayerViewingSessionTracker(
                continueViewingCollectionId: config.continueViewingCollectionId,
                progressStore: progressStore
            )
        )
        self.playback = playback
        displayState = Self.displayPage(.initial, in: playback, direction: .forward)
        updateBookmarkTarget()
        bookmarkController.start()
    }

    var currentToken: GeneratedToken {
        displayState.token
    }

    var currentPagePosition: PlayerPagePosition {
        displayState.pagePosition
    }

    var showsCompletionControls: Bool {
        displayState.progress?.isComplete == true
            && !playback.isInsertedWidgetToken(pagePosition: currentPagePosition)
    }

    var currentPageLabel: String {
        displayState.pageLabel
    }

    var preferredPrefetchDirection: DownloadableMediaCache.PrefetchDirection {
        displayState.preferredPrefetchDirection
    }

    var canBookmarkCurrentToken: Bool {
        !currentToken.fullCollectionId.isEmpty && !currentToken.id.isEmpty
    }

    var canToggleCurrentTokenBookmark: Bool {
        canBookmarkCurrentToken && bookmarkController.canToggle
    }

    var isCurrentTokenBookmarked: Bool {
        bookmarkController.isBookmarked
    }

    var canGoBack: Bool {
        playback.destination(from: currentPagePosition, direction: .back) != nil
    }

    var canGoForward: Bool {
        playback.destination(from: currentPagePosition, direction: .forward) != nil
    }

    func pageMedia(
        for pagePosition: PlayerPagePosition,
        direction: DownloadableMediaCache.PrefetchDirection,
        ownsWindow: Bool
    ) -> VisionPlayerPageMedia {
        let token = playback.getToken(pagePosition: pagePosition)
        let window = ownsWindow
            ? playback.downloadableMediaWindow(pagePosition: pagePosition, direction: direction)
            : nil
        return VisionPlayerPageMedia(
            token: token,
            window: window,
            direction: direction,
            ownsWindow: ownsWindow
        )
    }

    func canRender(_ pagePosition: PlayerPagePosition) -> Bool {
        playback.canRender(pagePosition: pagePosition)
    }

    func display(
        pagePosition: PlayerPagePosition,
        direction: DownloadableMediaCache.PrefetchDirection
    ) {
        guard playback.canRender(pagePosition: pagePosition) else { return }

        playback.acknowledgeIntentionalViewingPosition()
        displayState = Self.displayPage(pagePosition, in: playback, direction: direction)
        updateBookmarkTarget()
    }

    @discardableResult
    func restartCollection(
        ifCurrent: @escaping @MainActor () -> Bool = { true }
    ) -> Task<Void, Never>? {
        let start = currentPagePosition
        guard ifCurrent(), canRender(start) else { return nil }
        return playback.restart(
            ifCurrent: { [weak self] in self?.currentPagePosition == start && ifCurrent() },
            onCommit: { [weak self] page, _ in self?.display(pagePosition: page, direction: .forward) }
        )
    }

    func cancelPendingCollectionRestart() {
        playback.cancelPendingRestart()
    }

    func toggleCurrentTokenBookmark() {
        bookmarkController.toggle()
    }

    private func updateBookmarkTarget() {
        bookmarkController.updateTarget(.init(
            collectionId: currentToken.fullCollectionId,
            tokenId: currentToken.id
        ))
    }

    private static func displayPage(
        _ pagePosition: PlayerPagePosition,
        in playback: PlayerPlaybackSession,
        direction: DownloadableMediaCache.PrefetchDirection
    ) -> VisionPlayerDisplayState {
        let token = playback.getToken(pagePosition: pagePosition)
        let progress = playback.markViewed(pagePosition: pagePosition, resolvedToken: token)
        return VisionPlayerDisplayState(
            pagePosition: pagePosition,
            token: token,
            progress: progress,
            pageLabel: playback.pageLabel(pagePosition: pagePosition) ?? "",
            preferredPrefetchDirection: direction
        )
    }
}

struct VisionPlayerPageMedia {
    let token: GeneratedToken
    var descriptor: CollectionCatalogDownloadableMediaDescriptor? { token.downloadableMediaDescriptor }
    let window: PlayerDownloadableMediaWindow?
    let direction: DownloadableMediaCache.PrefetchDirection
    let ownsWindow: Bool

    var request: PlayerMediaRequest? {
        descriptor.map { PlayerMediaRequest($0, adjacent: window?.adjacentDescriptor) }
    }
}

private struct VisionPlayerDisplayState {
    let pagePosition: PlayerPagePosition
    let token: GeneratedToken
    let progress: PlayerViewingPosition?
    let pageLabel: String
    let preferredPrefetchDirection: DownloadableMediaCache.PrefetchDirection
}

private final class VisionPlayerNavigationBridge {

    fileprivate weak var pageController: VisionPlayerPageController?

    @discardableResult
    func goBack(animated: Bool = true) -> Bool {
        pageController?.goBack(animated: animated) ?? false
    }

    @discardableResult
    func goForward(animated: Bool = true) -> Bool {
        pageController?.goForward(animated: animated) ?? false
    }

}

private enum VisionPlayerPagingTuning {
    static let pageGap: CGFloat = 23
}

private enum VisionPlayerZoomTuning {
    static let maximumScale: CGFloat = 4
    static let doubleTapScale: CGFloat = 2.5
    static let resetTolerance: CGFloat = 0.01
    static let edgePaginationTolerance: CGFloat = 2
    static let horizontalIntentRatio: CGFloat = 1.15
}

private enum VisionPlayerZoomContentLayout: Equatable {
    case viewport
    case intrinsicMediaSize(CGSize)
}

private enum VisionPlayerPageNavigation {
    case back, forward

    var offset: Int {
        switch self {
        case .back:
            return -1
        case .forward:
            return 1
        }
    }

    var pageDirection: UIPageViewController.NavigationDirection {
        switch self {
        case .back:
            return .reverse
        case .forward:
            return .forward
        }
    }

    var prefetchDirection: DownloadableMediaCache.PrefetchDirection {
        switch self {
        case .back:
            return .backward
        case .forward:
            return .forward
        }
    }
}

private enum VisionPlayerSideTapSide {
    case left, right

    var navigation: VisionPlayerPageNavigation {
        switch self {
        case .left:
            return .back
        case .right:
            return .forward
        }
    }

    var opposite: VisionPlayerSideTapSide {
        switch self {
        case .left:
            return .right
        case .right:
            return .left
        }
    }
}

private enum VisionPlayerSideTapTuning {
    static let navigationWidth: CGFloat = 64
    static let highlightWidth: CGFloat = 72
    static let maximumMovement: CGFloat = 12
    static let highlightMaximumMovement: CGFloat = maximumMovement / 2
    static let hoverHighlightOpacity: Float = 0.62
    static let highlightActivationDelay: TimeInterval = 0.3
    static let highlightTapFlashDuration: TimeInterval = 0.09
    static let highlightFadeInDuration: TimeInterval = 0.1
    static let highlightFadeOutDuration: TimeInterval = 0.34

    static func side(at location: CGPoint, in bounds: CGRect) -> VisionPlayerSideTapSide? {
        guard bounds.width > 0, bounds.height > 0, bounds.contains(location) else { return nil }

        let edgeWidth = min(navigationWidth, bounds.width / 2)
        if location.x <= bounds.minX + edgeWidth {
            return .left
        }
        if location.x >= bounds.maxX - edgeWidth {
            return .right
        }
        return nil
    }
}

private final class VisionPlayerSideTapGestureRecognizer: UIGestureRecognizer {

    var sideProvider: ((CGPoint) -> VisionPlayerSideTapSide?)?
    var canBeginSideTap: ((VisionPlayerSideTapSide) -> Bool)?
    var onSidePressBegan: ((VisionPlayerSideTapSide) -> Void)?
    var onSidePressMovedPastHighlightThreshold: ((VisionPlayerSideTapSide) -> Void)?
    var onSidePressCancelled: ((VisionPlayerSideTapSide) -> Void)?
    var onSideTapRecognized: ((VisionPlayerSideTapSide) -> Void)?

    private var trackedTouch: UITouch?
    private var initialLocation = CGPoint.zero
    private var activeSide: VisionPlayerSideTapSide?
    private var didMoveEnoughToCancelHighlight = false

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard trackedTouch == nil,
              event.allTouches?.count == 1,
              let touch = touches.first,
              let view else {
            cancelOrFailActivePress()
            return
        }

        let location = touch.location(in: view)
        guard let side = sideProvider?(location),
              canBeginSideTap?(side) == true else {
            state = .failed
            return
        }

        trackedTouch = touch
        initialLocation = location
        activeSide = side
        didMoveEnoughToCancelHighlight = false
        onSidePressBegan?(side)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let trackedTouch, touches.contains(trackedTouch), let view, let activeSide else { return }

        let location = trackedTouch.location(in: view)
        guard isTapStillValid(at: location, for: activeSide) else {
            cancelOrFailActivePress()
            return
        }

        if !didMoveEnoughToCancelHighlight,
           hasMovedEnoughToCancelHighlight(at: location) {
            didMoveEnoughToCancelHighlight = true
            onSidePressMovedPastHighlightThreshold?(activeSide)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let trackedTouch, touches.contains(trackedTouch), let view, let activeSide else {
            cancelOrFailActivePress()
            return
        }

        let location = trackedTouch.location(in: view)
        guard isTapStillValid(at: location, for: activeSide) else {
            cancelOrFailActivePress()
            return
        }

        let recognizedSide = activeSide
        clearActivePress()
        onSideTapRecognized?(recognizedSide)
        state = .recognized
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        cancelOrFailActivePress()
    }

    override func reset() {
        let cancelledSide = activeSide
        clearActivePress()
        if let cancelledSide {
            onSidePressCancelled?(cancelledSide)
        }
    }

    private func clearActivePress() {
        trackedTouch = nil
        initialLocation = .zero
        activeSide = nil
        didMoveEnoughToCancelHighlight = false
    }

    private func isTapStillValid(at location: CGPoint, for side: VisionPlayerSideTapSide) -> Bool {
        guard sideProvider?(location) == side else { return false }

        let distance = hypot(location.x - initialLocation.x, location.y - initialLocation.y)
        return distance <= VisionPlayerSideTapTuning.maximumMovement
    }

    private func hasMovedEnoughToCancelHighlight(at location: CGPoint) -> Bool {
        let distance = hypot(location.x - initialLocation.x, location.y - initialLocation.y)
        return distance > VisionPlayerSideTapTuning.highlightMaximumMovement
    }

    private func cancelOrFailActivePress() {
        let cancelledSide = activeSide
        clearActivePress()
        if let cancelledSide {
            onSidePressCancelled?(cancelledSide)
        }
        state = .failed
    }
}

private final class VisionPlayerSideTapHighlightView: UIView {

    private static let opacityAnimationKey = "sideTapHighlightOpacity"

    private let side: VisionPlayerSideTapSide

    override class var layerClass: AnyClass {
        CAGradientLayer.self
    }

    private var gradientLayer: CAGradientLayer {
        layer as! CAGradientLayer
    }

    init(side: VisionPlayerSideTapSide) {
        self.side = side
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        configureGradient()
        gradientLayer.opacity = 0
    }

    required init?(coder: NSCoder) {
        fatalError("yo")
    }

    func setHighlighted(_ isHighlighted: Bool, intensity: Float = 1) {
        let targetOpacity = isHighlighted ? intensity : 0
        if gradientLayer.animation(forKey: Self.opacityAnimationKey) == nil,
           gradientLayer.opacity == targetOpacity {
            return
        }

        let currentOpacity = gradientLayer.presentation()?.opacity ?? gradientLayer.opacity
        gradientLayer.removeAnimation(forKey: Self.opacityAnimationKey)

        gradientLayer.opacity = targetOpacity

        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = currentOpacity
        animation.toValue = targetOpacity
        animation.duration = isHighlighted
            ? VisionPlayerSideTapTuning.highlightFadeInDuration
            : VisionPlayerSideTapTuning.highlightFadeOutDuration
        animation.timingFunction = isHighlighted
            ? CAMediaTimingFunction(controlPoints: 0.2, 0, 0, 1)
            : CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
        gradientLayer.add(animation, forKey: Self.opacityAnimationKey)
    }

    private func configureGradient() {
        let edgeColor = UIColor.black.withAlphaComponent(0.36).cgColor
        let midColor = UIColor.black.withAlphaComponent(0.18).cgColor
        let featherColor = UIColor.black.withAlphaComponent(0.05).cgColor
        let clearColor = UIColor.black.withAlphaComponent(0).cgColor
        gradientLayer.startPoint = CGPoint(x: 0, y: 0.5)
        gradientLayer.endPoint = CGPoint(x: 1, y: 0.5)
        gradientLayer.colors = side == .left
            ? [edgeColor, midColor, featherColor, clearColor]
            : [clearColor, featherColor, midColor, edgeColor]
        gradientLayer.locations = [0, 0.34, 0.72, 1]
    }
}

private struct VisionPlayerQueuedNavigationRequest {
    let navigation: VisionPlayerPageNavigation
    let animated: Bool
}

private struct VisionPlayerPagerView: UIViewControllerRepresentable {

    let playerModel: VisionPlayerModel
    let navigationBridge: VisionPlayerNavigationBridge

    func makeUIViewController(context: Context) -> VisionPlayerPageController {
        let pageController = VisionPlayerPageController(playerModel: playerModel)
        navigationBridge.pageController = pageController
        return pageController
    }

    func updateUIViewController(_ pageController: VisionPlayerPageController, context: Context) {
        navigationBridge.pageController = pageController
        pageController.update()
    }

    static func dismantleUIViewController(_ pageController: VisionPlayerPageController, coordinator: ()) {
        pageController.cleanup()
    }
}

private final class VisionPlayerPageController: UIPageViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIGestureRecognizerDelegate {

    private let playerModel: VisionPlayerModel
    private let leftSideTapHighlight = VisionPlayerSideTapHighlightView(side: .left)
    private let rightSideTapHighlight = VisionPlayerSideTapHighlightView(side: .right)
    private lazy var sideTapRecognizer: VisionPlayerSideTapGestureRecognizer = {
        let gesture = VisionPlayerSideTapGestureRecognizer()
        gesture.cancelsTouchesInView = false
        gesture.delegate = self
        gesture.sideProvider = { [weak self] location in
            self?.sideTapSide(at: location)
        }
        gesture.canBeginSideTap = { [weak self] side in
            self?.canNavigateBySideTap(side) == true
        }
        gesture.onSidePressBegan = { [weak self] side in
            self?.beginSideTapHighlight(on: side)
        }
        gesture.onSidePressMovedPastHighlightThreshold = { [weak self] side in
            self?.cancelSideTapPressHighlight(on: side)
        }
        gesture.onSidePressCancelled = { [weak self] side in
            self?.endSideTapHighlight(on: side)
        }
        gesture.onSideTapRecognized = { [weak self] side in
            self?.handleSideTap(on: side)
        }
        return gesture
    }()
    private lazy var sideTapHoverRecognizer: UIHoverGestureRecognizer = {
        let gesture = UIHoverGestureRecognizer(target: self, action: #selector(handleSideTapHover(_:)))
        gesture.cancelsTouchesInView = false
        gesture.delegate = self
        return gesture
    }()
    private var isTransitioning = false
    private var queuedNavigationRequest: VisionPlayerQueuedNavigationRequest?
    private weak var transitionDestinationPage: VisionPlayerPageHostController?
    private var configuredPagingPanGestures = [ObjectIdentifier: UIPanGestureRecognizer]()
    private var zoomedPagingPanRestingOffsets = [ObjectIdentifier: CGFloat]()
    private var unlockedZoomedPagingPanGestures = Set<ObjectIdentifier>()
    private var sideTapPressSide: VisionPlayerSideTapSide?
    private var hoveredSideTapSide: VisionPlayerSideTapSide?
    private var sideTapFlashSide: VisionPlayerSideTapSide?
    private var pendingSideTapHighlightSide: VisionPlayerSideTapSide?
    private var sideTapHighlightTask: Task<Void, Never>?
    private var sideTapFlashTask: Task<Void, Never>?
    private var sideTapHighlightRequestId = 0

    init(playerModel: VisionPlayerModel) {
        self.playerModel = playerModel
        super.init(
            transitionStyle: .scroll,
            navigationOrientation: .horizontal,
            options: [.interPageSpacing: VisionPlayerPagingTuning.pageGap]
        )
    }

    required init?(coder: NSCoder) {
        fatalError("yo")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        dataSource = self
        delegate = self
        setCurrentPage(
            pagePosition: playerModel.currentPagePosition,
            preferredPrefetchDirection: playerModel.preferredPrefetchDirection,
            direction: .forward,
            animated: false
        )
        configurePagingScrollViews()
        installSideTapNavigation()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        configurePagingScrollViews()
        bringSideTapHighlightsToFront()
    }

    func update() {
        guard isViewLoaded else { return }
        guard let currentPage else {
            setCurrentPage(
                pagePosition: playerModel.currentPagePosition,
                preferredPrefetchDirection: playerModel.preferredPrefetchDirection,
                direction: .forward,
                animated: false
            )
            return
        }

        guard !isTransitioning else { return }

        if currentPage.pagePosition != playerModel.currentPagePosition {
            setCurrentPage(
                pagePosition: playerModel.currentPagePosition,
                preferredPrefetchDirection: playerModel.preferredPrefetchDirection,
                direction: pageDirection(
                    from: currentPage.pagePosition,
                    to: playerModel.currentPagePosition
                ),
                animated: false
            )
        } else {
            currentPage.update(
                pagePosition: playerModel.currentPagePosition,
                preferredPrefetchDirection: playerModel.preferredPrefetchDirection
            )
        }
    }

    func cleanup() {
        queuedNavigationRequest = nil
        transitionDestinationPage = nil
        view.removeGestureRecognizer(sideTapRecognizer)
        view.removeGestureRecognizer(sideTapHoverRecognizer)
        cancelSideTapHighlights()
        dataSource = nil
        delegate = nil
        configuredPagingPanGestures.values.forEach {
            $0.removeTarget(self, action: #selector(handlePagingPan(_:)))
        }
        configuredPagingPanGestures.removeAll()
        zoomedPagingPanRestingOffsets.removeAll()
        unlockedZoomedPagingPanGestures.removeAll()
    }

    @discardableResult
    func goBack(animated: Bool) -> Bool {
        navigate(.back, animated: animated)
    }

    @discardableResult
    func goForward(animated: Bool) -> Bool {
        navigate(.forward, animated: animated)
    }

    private var currentPage: VisionPlayerPageHostController? {
        viewControllers?.first as? VisionPlayerPageHostController
    }

    var canRestartCollection: Bool {
        !isTransitioning && transitionCoordinator == nil && currentPage?.pagePosition == playerModel.currentPagePosition
    }

    private var displayedPagePosition: PlayerPagePosition {
        currentPage?.pagePosition ?? playerModel.currentPagePosition
    }

    private func setCurrentPage(
        pagePosition: PlayerPagePosition,
        preferredPrefetchDirection: DownloadableMediaCache.PrefetchDirection,
        direction: UIPageViewController.NavigationDirection,
        animated: Bool
    ) {
        let page = makePage(
            pagePosition: pagePosition,
            preferredPrefetchDirection: preferredPrefetchDirection
        )
        setViewControllers([page], direction: direction, animated: animated, completion: nil)
    }

    private func makePage(
        pagePosition: PlayerPagePosition,
        preferredPrefetchDirection: DownloadableMediaCache.PrefetchDirection,
        ownsDownloadableMediaWindow: Bool = true
    ) -> VisionPlayerPageHostController {
        let page = VisionPlayerPageHostController(
            playerModel: playerModel,
            pagePosition: pagePosition,
            preferredPrefetchDirection: preferredPrefetchDirection,
            ownsDownloadableMediaWindow: ownsDownloadableMediaWindow,
            shouldIgnoreDoubleTap: { [weak self] location, bounds in
                guard let side = VisionPlayerSideTapTuning.side(at: location, in: bounds) else {
                    return false
                }
                return self?.canNavigateBySideTap(side) == true
            }
        )
        pagingPanGestures.forEach { page.registerPagingPanGesture($0) }
        return page
    }

    @discardableResult
    private func navigate(
        _ request: VisionPlayerPageNavigation,
        animated: Bool,
        preservingSideTapFlash: Bool = false
    ) -> Bool {
        playerModel.cancelPendingCollectionRestart()
        let sourcePagePosition = displayedPagePosition
        let targetPagePosition = targetPagePosition(from: sourcePagePosition, for: request)
        guard playerModel.canRender(targetPagePosition) else {
            queuedNavigationRequest = nil
            return false
        }

        guard !isTransitioning else {
            queuedNavigationRequest = VisionPlayerQueuedNavigationRequest(
                navigation: request,
                animated: animated
            )
            return true
        }

        return startNavigation(
            request,
            from: sourcePagePosition,
            animated: animated,
            preservingSideTapFlash: preservingSideTapFlash
        )
    }

    @discardableResult
    private func startNavigation(
        _ request: VisionPlayerPageNavigation,
        from sourcePagePosition: PlayerPagePosition,
        animated: Bool,
        preservingSideTapFlash: Bool = false
    ) -> Bool {
        let targetPagePosition = targetPagePosition(from: sourcePagePosition, for: request)
        guard playerModel.canRender(targetPagePosition) else { return false }

        let targetPage = makePage(
            pagePosition: targetPagePosition,
            preferredPrefetchDirection: request.prefetchDirection
        )
        let sourcePage = currentPage
        cancelSideTapHighlights(preservingFlash: preservingSideTapFlash)
        isTransitioning = true
        sourcePage?.resetZoomForReuse()
        setViewControllers([targetPage], direction: request.pageDirection, animated: animated) { [weak self] completed in
            guard let self else { return }

            if completed {
                self.markPageAsNotOwningDownloadableMediaWindow(sourcePage)
                self.playerModel.display(
                    pagePosition: targetPagePosition,
                    direction: request.prefetchDirection
                )
            } else {
                self.markPageAsNotOwningDownloadableMediaWindow(targetPage)
                self.refreshCurrentDownloadableMediaWindow()
            }
            self.finishTransition()
        }
        return true
    }

    private func refreshCurrentDownloadableMediaWindow() {
        guard let currentPage else { return }
        currentPage.refreshDownloadableMediaWindow()
    }

    private func finishTransition() {
        let queuedRequest = queuedNavigationRequest
        queuedNavigationRequest = nil
        isTransitioning = false
        configurePagingScrollViews()
        cancelSideTapHighlights(preservingFlash: sideTapFlashSide != nil)
        refreshSideTapHoverIfNeeded()

        guard let queuedRequest else { return }
        Task { @MainActor [weak self] in
            await Task.yield()
            self?.navigate(queuedRequest.navigation, animated: queuedRequest.animated)
        }
    }

    private func pageDirection(
        from source: PlayerPagePosition,
        to target: PlayerPagePosition
    ) -> UIPageViewController.NavigationDirection {
        target.position < source.position ? .reverse : .forward
    }

    private func targetPagePosition(
        from sourcePagePosition: PlayerPagePosition,
        for navigation: VisionPlayerPageNavigation
    ) -> PlayerPagePosition {
        sourcePagePosition.advanced(by: navigation.offset)
    }

    private func adjacentPage(
        from viewController: UIViewController,
        navigation: VisionPlayerPageNavigation
    ) -> UIViewController? {
        guard let sourcePage = viewController as? VisionPlayerPageHostController else { return nil }
        let targetPagePosition = targetPagePosition(from: sourcePage.pagePosition, for: navigation)
        guard playerModel.canRender(targetPagePosition) else { return nil }
        return makePage(
            pagePosition: targetPagePosition,
            preferredPrefetchDirection: navigation.prefetchDirection,
            ownsDownloadableMediaWindow: false
        )
    }

    func pageViewController(
        _ pageViewController: UIPageViewController,
        viewControllerBefore viewController: UIViewController
    ) -> UIViewController? {
        adjacentPage(from: viewController, navigation: .back)
    }

    func pageViewController(
        _ pageViewController: UIPageViewController,
        viewControllerAfter viewController: UIViewController
    ) -> UIViewController? {
        adjacentPage(from: viewController, navigation: .forward)
    }

    func pageViewController(
        _ pageViewController: UIPageViewController,
        willTransitionTo pendingViewControllers: [UIViewController]
    ) {
        guard let pendingPage = pendingViewControllers.first as? VisionPlayerPageHostController else { return }
        playerModel.cancelPendingCollectionRestart()
        cancelSideTapHighlights()
        pendingPage.setOwnsDownloadableMediaWindow(true, forceRefresh: true)
        transitionDestinationPage = pendingPage
        isTransitioning = true
    }

    func pageViewController(
        _ pageViewController: UIPageViewController,
        didFinishAnimating finished: Bool,
        previousViewControllers: [UIViewController],
        transitionCompleted completed: Bool
    ) {
        let destinationPage = transitionDestinationPage
        transitionDestinationPage = nil

        if completed, let currentPage {
            previousViewControllers.forEach {
                resetZoomForInactivePage($0)
                markPageAsNotOwningDownloadableMediaWindow($0)
            }
            playerModel.display(
                pagePosition: currentPage.pagePosition,
                direction: currentPage.preferredPrefetchDirection
            )
        } else {
            markPageAsNotOwningDownloadableMediaWindow(destinationPage)
            refreshCurrentDownloadableMediaWindow()
        }
        finishTransition()
    }

    private var pagingScrollViews: [UIScrollView] {
        view.subviews.compactMap { $0 as? UIScrollView }
    }

    private var pagingPanGestures: [UIPanGestureRecognizer] {
        pagingScrollViews.map(\.panGestureRecognizer)
    }

    private func installSideTapNavigation() {
        installSideTapHighlights()
        if view.gestureRecognizers?.contains(where: { $0 === sideTapRecognizer }) != true {
            view.addGestureRecognizer(sideTapRecognizer)
        }
        if view.gestureRecognizers?.contains(where: { $0 === sideTapHoverRecognizer }) != true {
            view.addGestureRecognizer(sideTapHoverRecognizer)
        }
    }

    private func installSideTapHighlights() {
        guard leftSideTapHighlight.superview == nil,
              rightSideTapHighlight.superview == nil else {
            return
        }

        [leftSideTapHighlight, rightSideTapHighlight].forEach { highlightView in
            highlightView.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(highlightView)
        }

        NSLayoutConstraint.activate([
            leftSideTapHighlight.topAnchor.constraint(equalTo: view.topAnchor),
            leftSideTapHighlight.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            leftSideTapHighlight.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            leftSideTapHighlight.widthAnchor.constraint(equalToConstant: VisionPlayerSideTapTuning.highlightWidth),

            rightSideTapHighlight.topAnchor.constraint(equalTo: view.topAnchor),
            rightSideTapHighlight.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            rightSideTapHighlight.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            rightSideTapHighlight.widthAnchor.constraint(equalToConstant: VisionPlayerSideTapTuning.highlightWidth)
        ])
    }

    private func bringSideTapHighlightsToFront() {
        guard leftSideTapHighlight.superview === view,
              rightSideTapHighlight.superview === view else {
            installSideTapHighlights()
            return
        }

        view.bringSubviewToFront(leftSideTapHighlight)
        view.bringSubviewToFront(rightSideTapHighlight)
        refreshSideTapHoverIfNeeded()
    }

    private func sideTapSide(at location: CGPoint) -> VisionPlayerSideTapSide? {
        VisionPlayerSideTapTuning.side(at: location, in: view.bounds)
    }

    private func navigableSideTapSide(at location: CGPoint) -> VisionPlayerSideTapSide? {
        guard let side = sideTapSide(at: location),
              canNavigateBySideTap(side) else {
            return nil
        }
        return side
    }

    private func canNavigateBySideTap(_ side: VisionPlayerSideTapSide) -> Bool {
        guard !isTransitioning, transitionCoordinator == nil else { return false }

        let targetPagePosition = targetPagePosition(
            from: displayedPagePosition,
            for: side.navigation
        )
        return playerModel.canRender(targetPagePosition)
    }

    @objc private func handleSideTapHover(_ gesture: UIHoverGestureRecognizer) {
        switch gesture.state {
        case .began, .changed:
            updateSideTapHover(at: gesture.location(in: view))

        case .ended, .cancelled, .failed:
            endSideTapHover()

        default:
            break
        }
    }

    private func updateSideTapHover(at location: CGPoint) {
        guard let side = navigableSideTapSide(at: location) else {
            endSideTapHover()
            return
        }

        beginSideTapHover(on: side)
    }

    private func beginSideTapHover(on side: VisionPlayerSideTapSide) {
        guard !isSideTapVisualStateLocked else { return }
        guard hoveredSideTapSide != side else { return }

        if let hoveredSideTapSide {
            sideTapHighlight(for: hoveredSideTapSide).setHighlighted(false)
        }
        hoveredSideTapSide = side

        sideTapHighlight(for: side.opposite).setHighlighted(false)
        sideTapHighlight(for: side).setHighlighted(
            true,
            intensity: VisionPlayerSideTapTuning.hoverHighlightOpacity
        )
    }

    private func endSideTapHover() {
        guard let hoveredSideTapSide else { return }

        self.hoveredSideTapSide = nil
        guard sideTapPressSide == nil, sideTapFlashSide == nil else { return }

        sideTapHighlight(for: hoveredSideTapSide).setHighlighted(false)
    }

    private var isSideTapVisualStateLocked: Bool {
        sideTapPressSide != nil || sideTapFlashSide != nil
    }

    private func beginSideTapHighlight(on side: VisionPlayerSideTapSide) {
        cancelSideTapHighlights()
        sideTapPressSide = side

        guard canNavigateBySideTap(side) else { return }

        pendingSideTapHighlightSide = side
        sideTapHighlightRequestId += 1
        let requestId = sideTapHighlightRequestId
        sideTapHighlightTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(VisionPlayerSideTapTuning.highlightActivationDelay))
            guard !Task.isCancelled else { return }
            guard let self,
                  self.sideTapHighlightRequestId == requestId,
                  self.pendingSideTapHighlightSide == side,
                  self.canNavigateBySideTap(side) else {
                return
            }

            self.pendingSideTapHighlightSide = nil
            self.sideTapHighlightTask = nil
            self.sideTapHighlight(for: side).setHighlighted(true)
        }
    }

    private func cancelSideTapPressHighlight(on side: VisionPlayerSideTapSide) {
        cancelPendingSideTapHighlight()
        sideTapHighlightRequestId += 1
        sideTapHighlight(for: side).setHighlighted(false)
    }

    private func endSideTapHighlight(
        on side: VisionPlayerSideTapSide,
        refreshingHover: Bool = true
    ) {
        cancelPendingSideTapHighlight()
        if sideTapPressSide == side {
            sideTapPressSide = nil
        }
        sideTapHighlightRequestId += 1
        sideTapHighlight(for: side).setHighlighted(false)
        if refreshingHover {
            refreshSideTapHoverIfNeeded()
        }
    }

    private func handleSideTap(on side: VisionPlayerSideTapSide) {
        guard canNavigateBySideTap(side) else {
            endSideTapHighlight(on: side)
            return
        }

        if cancelPendingSideTapHighlight(on: side) {
            flashSideTapHighlight(on: side)
        } else {
            endSideTapHighlight(on: side, refreshingHover: false)
        }

        let didNavigate = navigate(
            side.navigation,
            animated: false,
            preservingSideTapFlash: sideTapFlashSide == side
        )
        if !didNavigate {
            refreshSideTapHoverIfNeeded()
        }
    }

    @discardableResult
    private func cancelPendingSideTapHighlight(on side: VisionPlayerSideTapSide? = nil) -> Bool {
        guard let pendingSide = pendingSideTapHighlightSide else {
            return false
        }
        if let side, pendingSide != side {
            return false
        }

        sideTapHighlightTask?.cancel()
        sideTapHighlightTask = nil
        pendingSideTapHighlightSide = nil
        sideTapHighlightRequestId += 1
        return true
    }

    private func flashSideTapHighlight(on side: VisionPlayerSideTapSide) {
        sideTapPressSide = nil
        hoveredSideTapSide = nil
        sideTapFlashSide = side
        sideTapHighlight(for: side.opposite).setHighlighted(false)
        sideTapHighlight(for: side).setHighlighted(true)
        sideTapHighlightRequestId += 1
        let requestId = sideTapHighlightRequestId

        sideTapFlashTask?.cancel()
        sideTapFlashTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(VisionPlayerSideTapTuning.highlightTapFlashDuration))
            guard !Task.isCancelled else { return }
            guard let self,
                  self.sideTapHighlightRequestId == requestId,
                  self.sideTapFlashSide == side else {
                return
            }

            self.sideTapFlashTask = nil
            self.sideTapFlashSide = nil
            self.sideTapHighlight(for: side).setHighlighted(false)
            self.refreshSideTapHoverIfNeeded()
        }
    }

    private func cancelSideTapHighlights(preservingFlash: Bool = false) {
        if preservingFlash, sideTapFlashSide != nil {
            sideTapHighlightTask?.cancel()
            sideTapHighlightTask = nil
            pendingSideTapHighlightSide = nil
            sideTapPressSide = nil
            hoveredSideTapSide = nil
            return
        }

        sideTapHighlightTask?.cancel()
        sideTapHighlightTask = nil
        sideTapFlashTask?.cancel()
        sideTapFlashTask = nil
        pendingSideTapHighlightSide = nil
        sideTapPressSide = nil
        hoveredSideTapSide = nil
        sideTapFlashSide = nil
        sideTapHighlightRequestId += 1
        leftSideTapHighlight.setHighlighted(false)
        rightSideTapHighlight.setHighlighted(false)
    }

    private func refreshSideTapHoverIfNeeded() {
        guard sideTapPressSide == nil, sideTapFlashSide == nil else { return }

        switch sideTapHoverRecognizer.state {
        case .began, .changed:
            updateSideTapHover(at: sideTapHoverRecognizer.location(in: view))

        default:
            break
        }
    }

    private func sideTapHighlight(for side: VisionPlayerSideTapSide) -> VisionPlayerSideTapHighlightView {
        switch side {
        case .left:
            return leftSideTapHighlight
        case .right:
            return rightSideTapHighlight
        }
    }

    private func configurePagingScrollViews() {
        pagingScrollViews.forEach { scrollView in
            let panGesture = scrollView.panGestureRecognizer
            let panGestureId = ObjectIdentifier(panGesture)
            if configuredPagingPanGestures[panGestureId] == nil {
                panGesture.addTarget(self, action: #selector(handlePagingPan(_:)))
                configuredPagingPanGestures[panGestureId] = panGesture
            }
        }
        registerPagingPanGesturesWithActivePages()
    }

    private func registerPagingPanGesturesWithActivePages() {
        let gestures = pagingPanGestures
        guard !gestures.isEmpty else { return }

        activePages.forEach { page in
            gestures.forEach { page.registerPagingPanGesture($0) }
        }
    }

    private var activePages: [VisionPlayerPageHostController] {
        var pages = [VisionPlayerPageHostController]()
        func append(_ page: VisionPlayerPageHostController?) {
            guard let page,
                  !pages.contains(where: { $0 === page }) else {
                return
            }
            pages.append(page)
        }

        append(currentPage)
        append(transitionDestinationPage)
        viewControllers?
            .compactMap { $0 as? VisionPlayerPageHostController }
            .forEach { append($0) }
        return pages
    }

    @objc private func handlePagingPan(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            beginZoomedPagingPanIfNeeded(gesture)

        case .changed:
            updateZoomedPagingPanLock(for: gesture)

        case .ended, .cancelled, .failed:
            endZoomedPagingPan(gesture)

        default:
            break
        }
    }

    private func beginZoomedPagingPanIfNeeded(_ gesture: UIPanGestureRecognizer) {
        guard currentPage?.requiresZoomEdgeForPaging == true,
              let scrollView = pagingScrollView(for: gesture) else {
            return
        }

        let gestureId = ObjectIdentifier(gesture)
        zoomedPagingPanRestingOffsets[gestureId] = scrollView.contentOffset.x
        unlockedZoomedPagingPanGestures.remove(gestureId)
    }

    private func updateZoomedPagingPanLock(for gesture: UIPanGestureRecognizer) {
        guard let currentPage,
              currentPage.requiresZoomEdgeForPaging,
              let scrollView = pagingScrollView(for: gesture) else {
            return
        }

        let gestureId = ObjectIdentifier(gesture)
        let restingOffsetX = zoomedPagingPanRestingOffsets[gestureId] ?? scrollView.contentOffset.x
        guard !unlockedZoomedPagingPanGestures.contains(gestureId) else { return }

        if currentPage.allowsPagingPanFromCurrentZoomEdge(gesture) {
            scrollView.contentOffset.x = restingOffsetX
            gesture.setTranslation(.zero, in: view)
            zoomedPagingPanRestingOffsets[gestureId] = scrollView.contentOffset.x
            unlockedZoomedPagingPanGestures.insert(gestureId)
        } else {
            scrollView.contentOffset.x = restingOffsetX
        }
    }

    private func endZoomedPagingPan(_ gesture: UIPanGestureRecognizer) {
        let gestureId = ObjectIdentifier(gesture)
        zoomedPagingPanRestingOffsets.removeValue(forKey: gestureId)
        unlockedZoomedPagingPanGestures.remove(gestureId)
    }

    private func pagingScrollView(for gesture: UIPanGestureRecognizer) -> UIScrollView? {
        if let scrollView = gesture.view as? UIScrollView {
            return scrollView
        }

        return pagingScrollViews.first { $0.panGestureRecognizer === gesture }
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        gestureRecognizer === sideTapRecognizer
            || otherGestureRecognizer === sideTapRecognizer
            || gestureRecognizer === sideTapHoverRecognizer
            || otherGestureRecognizer === sideTapHoverRecognizer
    }

    private func resetZoomForInactivePage(_ viewController: UIViewController?) {
        guard let page = viewController as? VisionPlayerPageHostController,
              page !== currentPage else {
            return
        }

        page.resetZoomForReuse()
    }

    private func markPageAsNotOwningDownloadableMediaWindow(_ viewController: UIViewController?) {
        guard let page = viewController as? VisionPlayerPageHostController,
              page !== currentPage else {
            return
        }

        page.setOwnsDownloadableMediaWindow(false)
    }
}

final class VisionPlayerPageHostController: UIViewController, UIScrollViewDelegate {

    private struct DeferredZoomContentLayout {
        let layout: VisionPlayerZoomContentLayout
        let generation: Int
    }

    private let playerModel: VisionPlayerModel
    private let zoomScrollView = VisionPlayerZoomScrollView()
    private let zoomContentView = UIView()
    private var retryView: UIView?
    private lazy var hostingController: UIHostingController<VisionPlayerPageHostView> = {
        UIHostingController(rootView: makeRootView())
    }()
    private let shouldIgnoreDoubleTap: (CGPoint, CGRect) -> Bool
    private var renderGeneration = 0
    private var mediaRefreshGeneration = 0
    private var zoomContentLayout: VisionPlayerZoomContentLayout = .viewport
    private var deferredZoomContentLayout: DeferredZoomContentLayout?
    private var laidOutZoomViewportSize: CGSize = .zero
    private let videoVersions = PlayerMediaFileVersions(
        knownFile: DownloadableMediaCache.shared.knownLocalFileURL(for:),
        generation: DownloadableMediaCache.shared.fileGeneration(for:)
    )
    private var currentVideoSizeIdentity: VisionMediaSizeRequest?
    private var currentVideoVersion: PlayerMediaMetadata.FileVersion?
    private var videoSizeLoad: Task<Void, Never>?
    private var cachedVideoSizes = PlayerMediaMetadata.VideoSizeCache()
    private(set) var pagePosition: PlayerPagePosition
    private(set) var preferredPrefetchDirection: DownloadableMediaCache.PrefetchDirection
    private(set) var ownsDownloadableMediaWindow: Bool
    var requiresZoomEdgeForPaging: Bool {
        retryView == nil && zoomScrollView.isZoomed
    }

    init(
        playerModel: VisionPlayerModel,
        pagePosition: PlayerPagePosition,
        preferredPrefetchDirection: DownloadableMediaCache.PrefetchDirection,
        ownsDownloadableMediaWindow: Bool,
        shouldIgnoreDoubleTap: @escaping (CGPoint, CGRect) -> Bool
    ) {
        self.playerModel = playerModel
        self.pagePosition = pagePosition
        self.preferredPrefetchDirection = preferredPrefetchDirection
        self.ownsDownloadableMediaWindow = ownsDownloadableMediaWindow
        self.shouldIgnoreDoubleTap = shouldIgnoreDoubleTap
        super.init(nibName: nil, bundle: nil)
        view.backgroundColor = .black
    }

    isolated deinit {
        cancelVideoSizeLoad()
    }

    required init?(coder: NSCoder) {
        fatalError("yo")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        configureZoomScrollView()
        installHostingController()
        installTapGestures()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        let viewportSize = zoomScrollView.bounds.size
        guard viewportSize.width > 0, viewportSize.height > 0 else { return }

        if laidOutZoomViewportSize != viewportSize {
            laidOutZoomViewportSize = viewportSize
            if zoomScrollView.isZoomed {
                resetZoom(animated: false)
            }
            updateZoomContentFrame(resetOffset: true)
        } else {
            updateZoomContentInsetsAndOffset()
        }
    }

    func update(
        pagePosition: PlayerPagePosition,
        preferredPrefetchDirection: DownloadableMediaCache.PrefetchDirection,
        ownsDownloadableMediaWindow: Bool = true,
        forceRefresh: Bool = false
    ) {
        let didBecomeDownloadableMediaWindowOwner = !self.ownsDownloadableMediaWindow && ownsDownloadableMediaWindow
        guard forceRefresh
                || self.pagePosition != pagePosition
                || self.preferredPrefetchDirection != preferredPrefetchDirection
                || self.ownsDownloadableMediaWindow != ownsDownloadableMediaWindow else {
            return
        }

        let resetsContent = forceRefresh || self.pagePosition != pagePosition
        if resetsContent || didBecomeDownloadableMediaWindowOwner { setRetryAction(nil) }
        if resetsContent {
            clearVideoZoomContentLayout()
            resetZoomForReuse()
            setZoomContentLayout(.viewport)
        }
        self.pagePosition = pagePosition
        self.preferredPrefetchDirection = preferredPrefetchDirection
        self.ownsDownloadableMediaWindow = ownsDownloadableMediaWindow
        if forceRefresh || didBecomeDownloadableMediaWindowOwner {
            if !resetsContent {
                clearVideoZoomContentLayout()
            }
            renderGeneration += 1
        }
        updateHostedRootView()
    }

    private func updateHostedRootView() {
        hostingController.rootView = makeRootView()
    }

    private func makeRootView() -> VisionPlayerPageHostView {
        let media = playerModel.pageMedia(
            for: pagePosition,
            direction: preferredPrefetchDirection,
            ownsWindow: ownsDownloadableMediaWindow
        )
        return VisionPlayerPageHostView(
            media: media,
            ownerId: playerModel.id,
            allowsDependencyDownloads: media.ownsWindow
                || media.token.fullCollectionId == playerModel.currentToken.fullCollectionId,
            renderGeneration: renderGeneration,
            mediaRefreshGeneration: mediaRefreshGeneration,
            onRetryChange: { [weak self, renderGeneration, pagePosition] retry in
                guard let self, self.renderGeneration == renderGeneration, self.pagePosition == pagePosition else { return }
                self.setRetryAction(retry)
            },
            onZoomContentLayoutChange: { [weak self] layout, generation in
                self?.setZoomContentLayout(layout, from: generation)
            },
            onVideoZoomContentLayoutRequest: { [weak self] request in
                self?.requestVideoZoomContentLayout(request)
            }
        )
    }

    func setRetryAction(_ retry: (() -> Void)?) {
        retryView?.removeFromSuperview()
        retryView = nil
        guard let retry else { return }
        let overlay = UIHostingConfiguration {
            PlayerMediaRetryView(retry: retry)
        }
        .margins(.all, 0)
        .makeContentView()
        overlay.frame = view.bounds
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(overlay)
        retryView = overlay
    }

    func setOwnsDownloadableMediaWindow(
        _ ownsDownloadableMediaWindow: Bool,
        forceRefresh: Bool = false
    ) {
        update(
            pagePosition: pagePosition,
            preferredPrefetchDirection: preferredPrefetchDirection,
            ownsDownloadableMediaWindow: ownsDownloadableMediaWindow,
            forceRefresh: forceRefresh
        )
    }

    func registerPagingPanGesture(_ panGesture: UIPanGestureRecognizer) {
        zoomScrollView.registerPagingPanGesture(panGesture)
    }

    func allowsPagingPanFromCurrentZoomEdge(_ panGesture: UIPanGestureRecognizer) -> Bool {
        zoomScrollView.allowsPagingPanFromCurrentZoomEdge(panGesture)
    }

    func resetZoomForReuse() {
        resetZoom(animated: false)
        applyDeferredZoomContentLayoutIfNeeded()
        applyCachedCurrentVideoSizeIfAvailable()
    }

    func refreshDownloadableMediaWindow() {
        guard ownsDownloadableMediaWindow else { return }
        mediaRefreshGeneration += 1
        updateHostedRootView()
    }

    private func configureZoomScrollView() {
        zoomScrollView.delegate = self
        zoomScrollView.minimumZoomScale = 1
        zoomScrollView.maximumZoomScale = VisionPlayerZoomTuning.maximumScale
        zoomScrollView.bounces = true
        zoomScrollView.bouncesZoom = true
        zoomScrollView.showsHorizontalScrollIndicator = false
        zoomScrollView.showsVerticalScrollIndicator = false
        zoomScrollView.contentInsetAdjustmentBehavior = .never
        zoomScrollView.backgroundColor = .black
        zoomContentView.backgroundColor = .black

        zoomScrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(zoomScrollView)
        zoomScrollView.addSubview(zoomContentView)

        NSLayoutConstraint.activate([
            zoomScrollView.topAnchor.constraint(equalTo: view.topAnchor),
            zoomScrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            zoomScrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            zoomScrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        updateZoomContentFrame(resetOffset: true)
        updateZoomInteraction()
    }

    private func installHostingController() {
        addChild(hostingController)
        hostingController.view.backgroundColor = .black
        hostingController.view.isUserInteractionEnabled = true
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        zoomContentView.addSubview(hostingController.view)
        NSLayoutConstraint.activate([
            hostingController.view.topAnchor.constraint(equalTo: zoomContentView.topAnchor),
            hostingController.view.bottomAnchor.constraint(equalTo: zoomContentView.bottomAnchor),
            hostingController.view.leadingAnchor.constraint(equalTo: zoomContentView.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: zoomContentView.trailingAnchor)
        ])
        hostingController.didMove(toParent: self)
    }

    private func installTapGestures() {
        let doubleTapRecognizer = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTapRecognizer.numberOfTapsRequired = 2
        doubleTapRecognizer.cancelsTouchesInView = false
        view.addGestureRecognizer(doubleTapRecognizer)
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended, retryView == nil else { return }

        let location = gesture.location(in: view)
        if shouldIgnoreDoubleTap(location, view.bounds) {
            return
        }

        toggleZoom(at: location, in: view)
    }

    private func toggleZoom(at location: CGPoint, in coordinateView: UIView) {
        guard isViewLoaded else { return }
        guard zoomScrollView.bounds.width > 0, zoomScrollView.bounds.height > 0 else { return }

        if zoomScrollView.isZoomed {
            resetZoom(animated: true)
            return
        }

        applyCachedCurrentVideoSizeIfAvailable()

        let locationInContent = coordinateView.convert(location, to: zoomContentView)
        let targetScale = min(
            VisionPlayerZoomTuning.doubleTapScale,
            zoomScrollView.maximumZoomScale
        )
        let zoomSize = CGSize(
            width: zoomScrollView.bounds.width / targetScale,
            height: zoomScrollView.bounds.height / targetScale
        )
        let zoomRect = PlayerZoomGeometry(
            viewportSize: zoomSize,
            allowedContentRect: zoomAllowedContentRect()
        ).boundedRect(centeredAt: locationInContent)
        zoomScrollView.zoom(to: zoomRect, animated: true)
    }

    private func resetZoom(animated: Bool) {
        guard isViewLoaded else { return }
        guard zoomScrollView.zoomScale != zoomScrollView.minimumZoomScale else {
            updateZoomInteraction()
            return
        }

        zoomScrollView.setZoomScale(zoomScrollView.minimumZoomScale, animated: animated)
        if !animated {
            updateZoomContentInsetsAndOffset(resetOffset: true)
            updateZoomInteraction()
        }
    }

    private func setZoomContentLayout(
        _ layout: VisionPlayerZoomContentLayout,
        from generation: Int
    ) {
        guard generation == renderGeneration else { return }

        if zoomContentLayout != layout,
           zoomScrollView.isZoomed || zoomScrollView.isZooming {
            deferredZoomContentLayout = DeferredZoomContentLayout(
                layout: layout,
                generation: generation
            )
            return
        }

        clearVideoZoomContentLayout()
        setZoomContentLayout(layout)
    }

    private func applyDeferredZoomContentLayoutIfNeeded() {
        guard !zoomScrollView.isZoomed,
              !zoomScrollView.isZooming,
              let deferredZoomContentLayout else {
            return
        }
        self.deferredZoomContentLayout = nil
        guard deferredZoomContentLayout.generation == renderGeneration else {
            return
        }

        clearVideoZoomContentLayout()
        setZoomContentLayout(deferredZoomContentLayout.layout)
    }

    private func setZoomContentLayout(_ layout: VisionPlayerZoomContentLayout) {
        guard zoomContentLayout != layout else { return }

        zoomContentLayout = layout
        resetZoom(animated: false)
        updateZoomContentFrame(resetOffset: true)
    }

    private func updateZoomContentFrame(resetOffset: Bool) {
        let viewportSize = zoomScrollView.bounds.size
        guard viewportSize.width > 0, viewportSize.height > 0 else { return }

        let contentSize = zoomContentSize(fitting: viewportSize)
        if !zoomScrollView.isZoomed {
            zoomContentView.transform = .identity
            zoomContentView.frame = CGRect(origin: .zero, size: contentSize)
            zoomScrollView.contentSize = contentSize
        }

        updateZoomContentInsetsAndOffset(resetOffset: resetOffset)
    }

    private func zoomContentSize(fitting viewportSize: CGSize) -> CGSize {
        switch zoomContentLayout {
        case .viewport:
            return viewportSize

        case .intrinsicMediaSize(let imageSize):
            guard imageSize.width > 0, imageSize.height > 0 else { return viewportSize }

            let scale = min(viewportSize.width / imageSize.width, viewportSize.height / imageSize.height)
            return CGSize(
                width: imageSize.width * scale,
                height: imageSize.height * scale
            )
        }
    }

    private func updateZoomContentInsetsAndOffset(resetOffset: Bool = false) {
        let geometry = PlayerZoomGeometry(
            viewportSize: zoomScrollView.bounds.size,
            allowedContentRect: zoomAllowedContentRect(),
            contentScale: zoomScrollView.zoomScale
        )
        if let insets = geometry.contentInsets(for: zoomScrollView.contentSize) {
            let contentInset = UIEdgeInsets(
                top: insets.top,
                left: insets.left,
                bottom: insets.bottom,
                right: insets.right
            )
            if zoomScrollView.contentInset != contentInset {
                zoomScrollView.contentInset = contentInset
            }
        }

        let offset = resetOffset ? geometry.resetOffset : geometry.clampedOffset(zoomScrollView.contentOffset)
        if resetOffset || zoomScrollView.contentOffset != offset {
            zoomScrollView.contentOffset = offset
        }
    }

    private func zoomAllowedContentRect() -> CGRect {
        let contentBounds = CGRect(origin: .zero, size: zoomContentView.bounds.size)
        guard contentBounds.width > 0, contentBounds.height > 0 else { return .zero }
        return contentBounds
    }

    private func updateZoomInteraction() {
        let shouldActivateZoomInteraction = zoomScrollView.isZoomed
        if zoomScrollView.panGestureRecognizer.isEnabled != shouldActivateZoomInteraction {
            zoomScrollView.panGestureRecognizer.isEnabled = shouldActivateZoomInteraction
        }
    }

    private func requestVideoZoomContentLayout(_ identity: VisionMediaSizeRequest) {
        guard identity.generation == renderGeneration, currentVideoSizeIdentity != identity else { return }
        clearVideoZoomContentLayout()
        guard identity.isCurrent else { return }
        currentVideoSizeIdentity = identity
        videoSizeLoad = Task(priority: .utility) { [weak self, videoVersions] in
            let url = identity.revision.url
            let version = await videoVersions.readVersion(at: url, for: identity.descriptor)
            guard !Task.isCancelled, let self, self.currentVideoSizeIdentity == identity,
                  self.renderGeneration == identity.generation else { return }
            guard let version, version.revision == identity.revision else {
                self.clearVideoZoomContentLayout()
                return
            }

            self.currentVideoVersion = version
            if let cachedSize = self.cachedVideoSizes[version] {
                self.videoSizeLoad = nil
                self.applyVideoSizeIfCurrent(cachedSize, for: version)
                return
            }

            let size = await DownloadableMediaVideoLayout.displaySize(at: url)
            guard !Task.isCancelled, self.currentVideoSizeIdentity == identity else { return }
            let latest = await videoVersions.readVersion(at: url, for: identity.descriptor)
            guard !Task.isCancelled, self.currentVideoSizeIdentity == identity,
                  self.renderGeneration == identity.generation else { return }

            self.videoSizeLoad = nil
            guard let latest, latest.revision == identity.revision else {
                self.clearVideoZoomContentLayout()
                return
            }
            guard latest == version else {
                self.clearVideoZoomContentLayout()
                self.requestVideoZoomContentLayout(identity)
                return
            }
            guard let size else {
                self.setZoomContentLayout(.viewport, from: identity.generation)
                return
            }

            self.cachedVideoSizes.insert(size, for: version)
            self.applyVideoSizeIfCurrent(size, for: version)
        }
    }

    private func applyCachedCurrentVideoSizeIfAvailable() {
        guard let currentVideoVersion,
              let cachedSize = cachedVideoSizes[currentVideoVersion] else {
            return
        }

        applyVideoSizeIfCurrent(cachedSize, for: currentVideoVersion)
    }

    private func applyVideoSizeIfCurrent(_ size: CGSize, for version: PlayerMediaMetadata.FileVersion) {
        guard currentVideoVersion == version,
              let identity = currentVideoSizeIdentity, identity.generation == renderGeneration,
              identity.revision == version.revision, identity.isCurrent,
              !zoomScrollView.isZoomed,
              !zoomScrollView.isZooming else {
            return
        }

        setZoomContentLayout(.intrinsicMediaSize(size))
    }

    private func clearVideoZoomContentLayout() {
        deferredZoomContentLayout = nil
        currentVideoSizeIdentity = nil
        currentVideoVersion = nil
        cancelVideoSizeLoad()
    }

    private func cancelVideoSizeLoad() {
        videoSizeLoad?.cancel()
        videoSizeLoad = nil
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        zoomContentView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        updateZoomContentInsetsAndOffset()
        updateZoomInteraction()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        if scale <= scrollView.minimumZoomScale + VisionPlayerZoomTuning.resetTolerance {
            resetZoom(animated: true)
            applyDeferredZoomContentLayoutIfNeeded()
            applyCachedCurrentVideoSizeIfAvailable()
        } else {
            updateZoomContentInsetsAndOffset()
            updateZoomInteraction()
        }
    }

}

private final class VisionPlayerZoomScrollView: UIScrollView {

    private var pagingPanGestureRecognizerIds = Set<ObjectIdentifier>()
    var isZoomed: Bool {
        zoomScale > minimumZoomScale + VisionPlayerZoomTuning.resetTolerance
    }

    func registerPagingPanGesture(_ panGesture: UIPanGestureRecognizer) {
        pagingPanGestureRecognizerIds.insert(ObjectIdentifier(panGesture))
    }

    func allowsPagingPanFromCurrentZoomEdge(_ panGesture: UIPanGestureRecognizer) -> Bool {
        guard isZoomed else { return false }

        let velocity = panGesture.velocity(in: self)
        let isHorizontalPan = abs(velocity.x) > abs(velocity.y) * VisionPlayerZoomTuning.horizontalIntentRatio
        guard isHorizontalPan else { return false }

        if velocity.x > 0 {
            return isAtLeftContentEdge
        } else if velocity.x < 0 {
            return isAtRightContentEdge
        } else {
            return false
        }
    }

    @objc func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard isZoomed else { return false }

        return gestureRecognizer === panGestureRecognizer && isPagingPanGesture(otherGestureRecognizer)
            || otherGestureRecognizer === panGestureRecognizer && isPagingPanGesture(gestureRecognizer)
    }

    private func isPagingPanGesture(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let panGesture = gestureRecognizer as? UIPanGestureRecognizer else { return false }

        return pagingPanGestureRecognizerIds.contains(ObjectIdentifier(panGesture))
    }

    private var isAtLeftContentEdge: Bool {
        contentOffset.x <= minimumContentOffsetX + VisionPlayerZoomTuning.edgePaginationTolerance
    }

    private var isAtRightContentEdge: Bool {
        contentOffset.x >= maximumContentOffsetX - VisionPlayerZoomTuning.edgePaginationTolerance
    }

    private var minimumContentOffsetX: CGFloat {
        -adjustedContentInset.left
    }

    private var maximumContentOffsetX: CGFloat {
        max(minimumContentOffsetX, contentSize.width - bounds.width + adjustedContentInset.right)
    }
}

private struct VisionPlayerPageHostView: View {

    let media: VisionPlayerPageMedia
    let ownerId: UUID
    let allowsDependencyDownloads: Bool
    let renderGeneration: Int
    let mediaRefreshGeneration: Int
    let onRetryChange: ((() -> Void)?) -> Void
    let onZoomContentLayoutChange: (VisionPlayerZoomContentLayout, Int) -> Void
    let onVideoZoomContentLayoutRequest: (VisionMediaSizeRequest) -> Void

    var body: some View {
        VisionPlayerMediaView(
            media: media,
            ownerId: ownerId,
            allowsDependencyDownloads: allowsDependencyDownloads,
            mediaRefreshGeneration: mediaRefreshGeneration,
            layoutGeneration: renderGeneration,
            onRetryChange: onRetryChange,
            onZoomContentLayoutChange: onZoomContentLayoutChange,
            onVideoZoomContentLayoutRequest: onVideoZoomContentLayoutRequest
        )
        .id(media.descriptor?.isStaticImage == true ? nil : renderGeneration)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }
}

private struct VisionPlayerMediaView: View {

    let media: VisionPlayerPageMedia
    let ownerId: UUID
    let allowsDependencyDownloads: Bool
    let mediaRefreshGeneration: Int
    let layoutGeneration: Int
    let onRetryChange: ((() -> Void)?) -> Void
    let onZoomContentLayoutChange: (VisionPlayerZoomContentLayout, Int) -> Void
    let onVideoZoomContentLayoutRequest: (VisionMediaSizeRequest) -> Void

    @State private var loader = PlayerMediaLoader()

    var body: some View {
        let request = zoomRequest
        content
            .onAppear(perform: renderCurrentContent)
            .onChange(of: renderKey) { _, _ in
                renderCurrentContent()
            }
            .onChange(of: mediaRefreshGeneration) { _, _ in
                renderCurrentContent()
            }
            .onChange(of: retryAttempt, initial: true) { [weak loader, onRetryChange] _, attempt in
                guard let attempt else { return onRetryChange(nil) }
                onRetryChange { loader?.retry(attempt) }
            }
            .task { await loader.observeFileAvailability() }
            .task(id: request) {
                await updateZoom(for: request)
            }
            .onDisappear {
                onRetryChange(nil)
                loader.reset()
                onZoomContentLayoutChange(.viewport, layoutGeneration)
            }
    }

    @ViewBuilder
    private var content: some View {
        if let request = media.request {
            switch loader.content(for: request.descriptor) {
            case let .image(entry):
                Image(uiImage: entry.image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
            case let .web(page):
                VisionWebView(
                    content: localWebContent(for: request.descriptor, page: page),
                    onLocalMediaPresented: { [weak loader, id = page.id] in loader?.webPageDidPresent(id) },
                    onLocalFailure: { [weak loader, id = page.id] failure in
                        Task { await loader?.webPageDidFail(id, failure: failure) }
                    }
                )
                .id(page.id)
            case let .fallback(html, preload):
                if let fallback = loader.fallback(for: request.descriptor) {
                    VisionWebView(content: .fallback(html, media: fallback, preload: preload))
                        .id(fallback.id)
                } else {
                    VisionWebView(
                        source: .html(html),
                        allowsDependencyDownloads: allowsDependencyDownloads,
                        imagePreload: preload
                    )
                }
            case .loading, .unavailable:
                Color.black
            }
        } else if case let .web(source) = media.token.content {
            VisionWebView(source: source, allowsDependencyDownloads: allowsDependencyDownloads)
        }
    }

    private var retryAttempt: PlayerMediaLoader.Retry? {
        guard let descriptor = media.descriptor,
              case let .unavailable(attempt) = loader.content(for: descriptor) else { return nil }
        return attempt
    }

    private var renderKey: VisionPlayerRenderKey {
        VisionPlayerRenderKey(
            collectionId: media.token.fullCollectionId,
            tokenId: media.token.id,
            request: media.request,
            ownsWindow: media.ownsWindow,
            generation: layoutGeneration,
            preferredPrefetchDirection: media.direction
        )
    }

    private func renderCurrentContent() {
        if media.ownsWindow {
            let cache = DownloadableMediaCache.shared
            if let window = media.window {
                cache.prepareWindow(window, ownerId: ownerId)
            } else {
                cache.clearActiveWindow(ownerId: ownerId)
            }
        }
        if let request = media.request {
            loader.load(request, ownsWindow: media.ownsWindow)
        } else {
            loader.reset()
        }
    }

    private func localWebContent(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        page: PlayerMediaLoader.WebPage
    ) -> VisionWebContent {
        let cache = DownloadableMediaCache.shared
        let directory = cache.webViewHTMLDirectoryURL
        let readAccess: URL
        if case .html = descriptor.media {
            readAccess = directory
        } else {
            readAccess = cache.webViewReadAccessURL
        }
        return .localHTML(
            page: page, kind: descriptor.webMediaKind, htmlDirectoryURL: directory, readAccessURL: readAccess
        )
    }

    private enum ZoomRequest: Equatable {
        case layout(VisionPlayerZoomContentLayout, Int)
        case file(VisionMediaSizeRequest)
    }

    private var zoomRequest: ZoomRequest {
        guard let descriptor = media.descriptor else { return .layout(.viewport, layoutGeneration) }
        switch loader.content(for: descriptor) {
        case let .image(entry):
            return .layout(.intrinsicMediaSize(entry.image.size), layoutGeneration)
        case let .web(page):
            if case .html = descriptor.media {
                let layout = page.viewportSize.map(VisionPlayerZoomContentLayout.intrinsicMediaSize) ?? .viewport
                return .layout(layout, layoutGeneration)
            }
            return .file(VisionMediaSizeRequest(
                descriptor: descriptor,
                revision: page.revision,
                generation: layoutGeneration,
                availabilityGeneration: loader.fileAvailabilityGeneration
            ))
        case .loading, .fallback, .unavailable:
            return .layout(.viewport, layoutGeneration)
        }
    }

    private func updateZoom(for request: ZoomRequest) async {
        guard !Task.isCancelled, request == zoomRequest else { return }
        switch request {
        case let .layout(layout, generation):
            onZoomContentLayoutChange(layout, generation)
        case let .file(identity):
            if case .video = identity.descriptor.media {
                onVideoZoomContentLayoutRequest(identity)
                return
            }
            guard identity.isCurrent else { return }
            let size = await PlayerMediaMetadata.imageSize(at: identity.revision.url, allowSVGFallback: true)
            guard !Task.isCancelled, request == zoomRequest, identity.isCurrent else { return }
            if let size {
                onZoomContentLayoutChange(.intrinsicMediaSize(size), layoutGeneration)
            } else {
                onZoomContentLayoutChange(.viewport, layoutGeneration)
            }
        }
    }
}

private struct VisionPlayerRenderKey: Hashable {
    let collectionId: String
    let tokenId: String
    let request: PlayerMediaRequest?
    let ownsWindow: Bool
    let generation: Int
    let preferredPrefetchDirection: DownloadableMediaCache.PrefetchDirection
}

nonisolated private struct VisionMediaSizeRequest: Hashable, Sendable {
    let descriptor: CollectionCatalogDownloadableMediaDescriptor
    let revision: PlayerMediaFileRevision
    let generation: Int
    let availabilityGeneration: Int

    @MainActor var isCurrent: Bool {
        let cache = DownloadableMediaCache.shared
        return cache.knownLocalFileURL(for: descriptor) == revision.url
            && cache.fileGeneration(for: revision.url) == revision.generation
    }
}

enum VisionPlayerPrewarmer {

    static func scheduleAfterLaunch(continueViewingProgress: PlayerViewingProgress?, initialCollectionIds: [String]) {
        VisionPlayerWebView.scheduleFirstUsePrewarm()
        PlayerTokenPrewarmer.scheduleAfterLaunch(
            continueViewingProgress: continueViewingProgress,
            initialCollectionIds: initialCollectionIds
        )
    }
}
