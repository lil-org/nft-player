// ∅ 2026 lil org

import SwiftUI
import PlayerCatalog
import PlayerSync

private let visionCollectionsMinimumWindowWidth: CGFloat = 720
private let visionCollectionsMinimumWindowHeight: CGFloat = 540
private let visionCollectionsContinueViewingMinWidth: CGFloat = 360
private let visionCollectionsContinueViewingMaxWidth: CGFloat = 520
private let visionCollectionsGridMinimumItemWidth: CGFloat = 150
private let visionCollectionsGridColumnSpacing: CGFloat = 0
private let visionCollectionsGridRowSpacing: CGFloat = 0
private let visionCollectionsTopOrnamentWidth: CGFloat = (
    visionCollectionsMinimumWindowWidth
    - VisionOrnamentMetrics.horizontalPadding * 2
    - VisionOrnamentMetrics.sideControlReservedWidth
)

private enum VisionImmersiveSpaceState {
    case closed
    case opening
    case open

    var isOpening: Bool {
        self == .opening
    }
}

struct VisionCollectionsView: View {
    
    private let collectionItems: [CollectionCatalogItem]
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @Environment(VisionImmersiveModeModel.self) private var immersiveMode
    private let widgetLaunchPresentationState: WidgetLaunchPresentationState
    @State private var gridPassCount: Int
    @State private var gridScrollMemoryTracker: CollectionsGridScrollMemoryTracker
    @State private var hasRestoredInitialGridScrollPosition: Bool
    @State private var playerModelOwner: VisionPlayerModelOwner?
    @State private var playerRequest: PlayerPresentationRequestGate.Request?
    @State private var immersiveSpaceState = VisionImmersiveSpaceState.closed
    @State private var immersiveModeRequestID = 0
    @State private var shouldEnableImmersiveModeWhenReady = false
    @State private var playerPresentationGate = PlayerPresentationRequestGate()
    @State private var collectionPreparation = CollectionPreparationState()
    @State private var progressRefresh = PlayerViewingProgressRefresh()

    init(
        collectionItems: [CollectionCatalogItem] = CollectionCatalog.allItems,
        widgetLaunchPresentationState: WidgetLaunchPresentationState = .shared
    ) {
        self.collectionItems = collectionItems
        self.widgetLaunchPresentationState = widgetLaunchPresentationState
        let gridScrollMemoryTracker = CollectionsGridScrollMemoryTracker(items: collectionItems)
        _gridPassCount = State(initialValue: gridScrollMemoryTracker.initialGridPassCount)
        _gridScrollMemoryTracker = State(initialValue: gridScrollMemoryTracker)
        _hasRestoredInitialGridScrollPosition = State(
            initialValue: gridScrollMemoryTracker.initialDisplayedIndex == nil
        )
    }

    private var viewingProgressByCollectionId: [String: Int] {
        progressRefresh.snapshot.percentagesByCollectionId
    }

    private var viewedToEndCollectionIds: Set<String> {
        progressRefresh.snapshot.viewedToEndCollectionIds
    }

    private var continueViewingProgress: PlayerViewingProgress? {
        progressRefresh.snapshot.firstVisibleContinueViewingProgress { collectionId in
            collectionItems.contains { $0.id == collectionId }
        }
    }

    var body: some View {
        ZStack {
            ScrollViewReader { scrollProxy in
                ScrollView {
                    createGrid()
                        .frame(maxWidth: .infinity)
                }
                .collectionsGridTracking(
                    items: collectionItems,
                    tracker: gridScrollMemoryTracker,
                    minimumItemWidth: visionCollectionsGridMinimumItemWidth,
                    columnSpacing: visionCollectionsGridColumnSpacing,
                    rowSpacing: visionCollectionsGridRowSpacing,
                    visibleItemCount: visibleItemCount
                )
                .opacity(
                    hasRestoredInitialGridScrollPosition && progressRefresh.hasLoaded
                        ? 1
                        : 0
                )
                .allowsHitTesting(
                    hasRestoredInitialGridScrollPosition && progressRefresh.hasLoaded
                        && playerRequest == nil
                )
                .accessibilityHidden(playerRequest != nil)
                .collectionsGridScrollMemoryRestoration(
                    using: scrollProxy,
                    tracker: gridScrollMemoryTracker,
                    hasRestored: $hasRestoredInitialGridScrollPosition
                )
            }

            if let playerRequest {
                VisionCollectionDestinationView(
                    preparation: collectionPreparation,
                    playerModel: playerModelOwner?.model,
                    onDismiss: { dismissPlayerDestination(playerRequest) }
                )
                .ignoresSafeArea()
                .zIndex(1)
                .transition(.opacity)
            }
        }
        .frame(
            minWidth: visionCollectionsMinimumWindowWidth,
            minHeight: visionCollectionsMinimumWindowHeight
        )
        .ornament(
            visibility: playerRequest == nil ? .visible : .hidden,
            attachmentAnchor: .scene(.top),
            contentAlignment: .bottom
        ) {
            VisionCollectionsTopOrnament(
                continueViewingProgress: widgetLaunchPresentationState.isPreparingWidgetPlayerPresentation
                    ? nil
                    : continueViewingProgress,
                onContinueViewing: { openCollection(collectionId: $0.collectionId, fallback: $0) },
                onShowRandomPlayer: showRandomPlayer
            )
            .padding(.leading, VisionOrnamentMetrics.horizontalPadding)
            .padding(
                .trailing,
                VisionOrnamentMetrics.horizontalPadding + VisionOrnamentMetrics.sideControlReservedWidth
            )
            .padding(.bottom, VisionOrnamentMetrics.bottomPadding)
        }
        .ornament(
            visibility: .visible,
            attachmentAnchor: .scene(.topTrailing),
            contentAlignment: .bottomTrailing
        ) {
            VisionImmersiveModeButton(
                isEnabled: immersiveMode.isEnabled,
                isOpening: immersiveSpaceState.isOpening,
                action: toggleImmersiveMode
            )
            .padding(.trailing, VisionOrnamentMetrics.horizontalPadding)
            .padding(.bottom, VisionOrnamentMetrics.bottomPadding)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            progressRefresh.request(prewarm: true)
        }
        .onChange(of: immersiveMode.isSpaceVisible) { _, _ in
            reconcileImmersiveSpaceVisibility()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .playerViewingProgressDidChange)
                .receive(on: RunLoop.main)
        ) { _ in
            guard playerRequest == nil else { return }
            progressRefresh.request()
        }
        .task(id: progressRefresh.requestID) { [id = progressRefresh.requestID] in
            await performViewingProgressRefresh(id: id)
        }
        .collectionsGridScrollMemoryLifecycleFlush(tracker: gridScrollMemoryTracker)
        .onDisappear {
            if playerModelOwner == nil { cancelPendingPlayerPresentation() }
            dismissImmersiveSpaceIfNeeded()
        }
        .onOpenURL(perform: requestWidgetURL)
    }
    
    private func createGrid() -> some View {
        let gridLayout = [
            GridItem(
                .adaptive(minimum: visionCollectionsGridMinimumItemWidth),
                spacing: visionCollectionsGridColumnSpacing
            )
        ]
        let grid = LazyVGrid(columns: gridLayout, alignment: .leading, spacing: visionCollectionsGridRowSpacing) {
            ForEach(0..<visibleItemCount, id: \.self) { index in
                let sourceIndex = sourceIndex(for: index)
                let item = collectionItems[sourceIndex]
                Button(action: {
                    didSelectCollectionItem(item)
                }) {
                    ZStack(alignment: .topTrailing) {
                        CollectionCoverImage(assetName: item.coverAssetName, hasCover: item.hasCover)
                            .contentShape(Rectangle())
                        VStack {
                            Spacer()
                            gridItemText(item.name) {
                                didSelectCollectionItem(item)
                            }
                        }
                        gridProgressBadge(for: item)
                            .padding(6)
                    }
                }
                .aspectRatio(1, contentMode: .fit)
                .contextMenu { collectionItemContextMenu(item: item) }
                .collectionsGridMemoryItem(
                    displayedIndex: index,
                    tracker: gridScrollMemoryTracker
                )
                .onAppear {
                    appendNextPassIfNeeded(for: index)
                }
            }
        }
        return grid
    }

    private var visibleItemCount: Int {
        collectionItems.count * gridPassCount
    }

    private func sourceIndex(for displayedIndex: Int) -> Int {
        CollectionsGridLoop.sourceIndex(
            forDisplayedIndex: displayedIndex,
            itemCount: collectionItems.count
        )
    }

    private func appendNextPassIfNeeded(for index: Int) {
        guard CollectionsGridLoop.shouldAppendNextPass(
            forDisplayedIndex: index,
            itemCount: collectionItems.count,
            visibleItemCount: visibleItemCount
        ) else { return }
        gridPassCount += 1
    }
    
    private func gridItemText(_ text: String, onTap: @escaping () -> Void) -> some View {
        HStack {
            Text(text).font(.system(size: 15, weight: .regular)).lineLimit(2)
                .foregroundColor(.white)
                .padding(.horizontal, 1)
                .background(Color.black.opacity(0.7)).cornerRadius(3)
                .multilineTextAlignment(.leading)
                .padding(.leading, 4).padding(.bottom, 3).onTapGesture {
                    onTap()
                }
            Spacer()
        }
    }

    @ViewBuilder
    private func gridProgressBadge(for item: CollectionCatalogItem) -> some View {
        if viewedToEndCollectionIds.contains(item.id) {
            VisionGridProgressBadge {
                Images.checkmark
                    .font(.caption.weight(.semibold))
            }
        } else if let progressPercent = viewingProgressByCollectionId[item.id], progressPercent > 0 {
            VisionGridProgressBadge {
                Text(Strings.percent(progressPercent))
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
            }
        }
    }
    
    private func collectionItemContextMenu(item: CollectionCatalogItem) -> some View {
        Group {
            Text(item.name)
            Divider()
            Button(Strings.play, action: {
                didSelectCollectionItem(item)
            })
        }
    }
    
    private func didSelectCollectionItem(_ item: CollectionCatalogItem) {
        openCollection(collectionId: item.id)
    }

    private func showRandomPlayer() {
        guard !collectionItems.isEmpty else { return }
        let opening = beginPlayerPresentation()
        Task {
            guard let selection = await opening.shuffledCollection(in: collectionItems) else { return }
            await openPlayer(collectionId: selection.id, intent: .shuffle, opening: opening)
        }
    }

    private func dismissPlayerDestination(_ request: PlayerPresentationRequestGate.Request) {
        guard playerRequest == request else { return }
        cancelPendingPlayerPresentation()
        playerModelOwner = nil
        playerRequest = nil
        progressRefresh.request()
    }

    private func toggleImmersiveMode() {
        if immersiveMode.isEnabled {
            immersiveMode.isEnabled = false
        } else {
            enableImmersiveMode()
        }
    }

    private func enableImmersiveMode() {
        if immersiveMode.isSpaceVisible {
            immersiveSpaceState = .open
            immersiveMode.isEnabled = true
            shouldEnableImmersiveModeWhenReady = false
        } else if immersiveSpaceState == .opening {
            shouldEnableImmersiveModeWhenReady = true
        } else {
            prepareImmersiveSpaceIfNeeded(shouldEnableWhenReady: true)
        }
    }

    private func prepareImmersiveSpaceIfNeeded(shouldEnableWhenReady: Bool = false) {
        if shouldEnableWhenReady {
            shouldEnableImmersiveModeWhenReady = true
        }

        if immersiveMode.isSpaceVisible {
            immersiveSpaceState = .open
            if shouldEnableImmersiveModeWhenReady {
                immersiveMode.isEnabled = true
                shouldEnableImmersiveModeWhenReady = false
            }
            return
        }

        guard immersiveSpaceState != .opening else { return }

        immersiveModeRequestID += 1
        let requestID = immersiveModeRequestID
        immersiveSpaceState = .opening

        Task { @MainActor in
            await finishOpeningImmersiveSpace(requestID: requestID)
        }
    }

    private func finishOpeningImmersiveSpace(requestID: Int) async {
        let result = await openImmersiveSpace(id: WindowId.blackImmersiveBackdrop)

        guard requestID == immersiveModeRequestID else {
            if case .opened = result {
                await dismissImmersiveSpace()
            }
            return
        }

        switch result {
        case .opened:
            immersiveSpaceState = .open
            if shouldEnableImmersiveModeWhenReady {
                immersiveMode.isEnabled = true
                shouldEnableImmersiveModeWhenReady = false
            }
        case .userCancelled, .error:
            immersiveSpaceState = .closed
            immersiveMode.isEnabled = false
            shouldEnableImmersiveModeWhenReady = false
        @unknown default:
            immersiveSpaceState = .closed
            immersiveMode.isEnabled = false
            shouldEnableImmersiveModeWhenReady = false
        }
    }

    private func reconcileImmersiveSpaceVisibility() {
        if immersiveMode.isSpaceVisible {
            immersiveSpaceState = .open
            if shouldEnableImmersiveModeWhenReady {
                immersiveMode.isEnabled = true
                shouldEnableImmersiveModeWhenReady = false
            }
        } else if immersiveSpaceState != .closed {
            immersiveSpaceState = .closed
            shouldEnableImmersiveModeWhenReady = false
        }
    }

    private func dismissImmersiveSpaceIfNeeded() {
        guard immersiveSpaceState != .closed || immersiveMode.isEnabled || immersiveMode.isSpaceVisible else { return }

        immersiveModeRequestID += 1
        immersiveMode.isEnabled = false
        shouldEnableImmersiveModeWhenReady = false

        let shouldDismissVisibleSpace = immersiveMode.isSpaceVisible
        immersiveSpaceState = .closed

        guard shouldDismissVisibleSpace else { return }
        Task { @MainActor in
            await dismissImmersiveSpace()
        }
    }

    private func schedulePlayerPrewarm() {
        VisionPlayerPrewarmer.scheduleAfterLaunch(
            continueViewingProgress: continueViewingProgress,
            initialCollectionIds: likelyInitialCollectionIds()
        )
    }

    private func likelyInitialCollectionIds() -> [String] {
        gridScrollMemoryTracker.initialCollectionIds(limit: 2)
    }

    private func openCollection(collectionId: String, fallback: PlayerViewingProgress? = nil) {
        guard isVisibleCollection(collectionId) else { return }

        let opening = beginPlayerPresentation()
        Task {
            await openPlayer(collectionId: collectionId, intent: .resume(fallback: fallback), opening: opening)
        }
    }

    private func requestWidgetURL(_ url: URL) {
        guard let deepLink = WidgetDeepLink(url: url),
              case let .collection(collectionId, tokenId) = deepLink,
              isVisibleCollection(collectionId) else {
            widgetLaunchPresentationState.finishWidgetPlayerHandoff(for: url)
            return
        }

        let opening = beginPlayerPresentation()
        let handoffRequest = widgetLaunchPresentationState.beginWidgetPlayerHandoff(for: url)
        Task {
            defer {
                widgetLaunchPresentationState.finishWidgetPlayerHandoff(handoffRequest)
            }
            await openPlayer(
                collectionId: collectionId,
                intent: tokenId.map { .widget(tokenId: $0) } ?? .resume(),
                opening: opening
            )
        }
    }

    private func openPlayer(
        collectionId: String,
        intent: CollectionOpeningCoordinator.Intent,
        opening: CollectionOpeningCoordinator
    ) async {
        await opening.open(
            collectionId: collectionId,
            intent: intent,
            preparation: collectionPreparation,
            present: { destination in
                playerModelOwner = VisionPlayerModelOwner(config: destination.preparedConfig())
            }
        )
    }

    private func cancelPendingPlayerPresentation() {
        collectionPreparation.cancel()
        playerPresentationGate.cancel()
        if playerModelOwner == nil {
            playerRequest = nil
        }
    }

    private func beginPlayerPresentation() -> CollectionOpeningCoordinator {
        collectionPreparation.cancel()
        let opening = CollectionOpeningCoordinator(gate: playerPresentationGate)
        playerModelOwner = nil
        playerRequest = opening.request
        return opening
    }

    private func performViewingProgressRefresh(id refreshID: Int) async {
        let snapshot = await PlayerViewingProgressStore.shared.progressSnapshot()
        if progressRefresh.apply(snapshot, id: refreshID)?.shouldPrewarm == true {
            schedulePlayerPrewarm()
        }
    }

    private func isVisibleCollection(_ collectionId: String) -> Bool {
        collectionItems.contains { $0.id == collectionId }
    }

}

struct VisionCollectionDestinationView: View {
    let preparation: CollectionPreparationState
    let playerModel: VisionPlayerModel?
    let onDismiss: () -> Void

    func dismiss() {
        playerModel?.cancelPendingCollectionRestart()
        onDismiss()
    }

    var body: some View {
        ZStack {
            Color.black
            if let playerModel {
                VisionPlayerView(playerModel: playerModel, onDismiss: dismiss)
                    .id(playerModel.id)
            } else {
                CollectionOpeningErrorView(preparation: preparation)
                    .environment(\.colorScheme, .dark)
            }
        }
        .ornament(
            visibility: .visible,
            attachmentAnchor: .scene(.topLeading),
            contentAlignment: .bottomLeading
        ) {
            VisionOrnamentIconButton(
                image: Images.back,
                accessibilityLabel: Strings.back,
                action: dismiss
            )
            .padding(.leading, VisionOrnamentMetrics.horizontalPadding)
            .padding(.bottom, VisionOrnamentMetrics.bottomPadding)
        }
    }
}

private struct VisionImmersiveModeButton: View {
    let isEnabled: Bool
    let isOpening: Bool
    let action: () -> Void

    var body: some View {
        VisionOrnamentIconButton(
            image: image,
            accessibilityLabel: accessibilityLabel,
            isDisabled: isOpening,
            action: action
        )
    }

    private var image: Image {
        isEnabled ? Images.exitImmersiveMode : Images.enterImmersiveMode
    }

    private var accessibilityLabel: String {
        isEnabled ? Strings.exitImmersiveMode : Strings.enterImmersiveMode
    }
}

private struct VisionCollectionsTopOrnament: View {
    let continueViewingProgress: PlayerViewingProgress?
    let onContinueViewing: (PlayerViewingProgress) -> Void
    let onShowRandomPlayer: () -> Void

    var body: some View {
        HStack(spacing: VisionOrnamentMetrics.spacing) {
            if let continueViewingProgress {
                VisionContinueViewingButton(progress: continueViewingProgress) {
                    onContinueViewing(continueViewingProgress)
                }
                .transition(.opacity)
            }

            Spacer(minLength: VisionOrnamentMetrics.spacing)

            controlsGroup
        }
        .frame(width: visionCollectionsTopOrnamentWidth)
        .animation(.easeInOut(duration: 0.16), value: continueViewingProgress)
    }

    private var controlsGroup: some View {
        HStack(spacing: VisionOrnamentMetrics.controlGroupSpacing) {
            settingsMenu

            VisionOrnamentIconButton(
                image: Images.shuffle,
                accessibilityLabel: Strings.shuffle,
                action: onShowRandomPlayer
            )
        }
        .visionOrnamentControlGroupStyle()
    }

    private var settingsMenu: some View {
        Menu {
            Text(Strings.sendFeedback)
            Button(Strings.github, action: { UIApplication.shared.open(URL.github) })
            Button(Strings.mail, action: { UIApplication.shared.open(URL.mail) })
            Button(Strings.x, action: { UIApplication.shared.open(URL.x) })
            Divider()
            Button(Strings.rateOnTheAppStore) { UIApplication.shared.open(URL.writeAppStoreReview) }
        } label: {
            VisionOrnamentIconLabel(image: Images.preferences)
        }
        .menuIndicator(.hidden)
        .visionOrnamentIconControlStyle()
        .accessibilityLabel(Strings.settings)
    }
}

private struct VisionGridProgressBadge<Content: View>: View {
    let content: () -> Content

    var body: some View {
        content()
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .frame(minWidth: 24, minHeight: 24)
            .background(Color.black.opacity(0.72), in: Capsule())
    }
}

private struct VisionContinueViewingButton: View {
    let progress: PlayerViewingProgress
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Images.play
                    .font(.subheadline.weight(.bold))

                VStack(alignment: .leading, spacing: 2) {
                    Text(Strings.continueViewing)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Text(progress.collectionName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                }

                Spacer(minLength: 16)

                Text(Strings.percent(progress.percent))
                    .font(.subheadline.weight(.bold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .frame(
                minWidth: visionCollectionsContinueViewingMinWidth,
                maxWidth: visionCollectionsContinueViewingMaxWidth,
                minHeight: VisionOrnamentMetrics.controlGroupHeight,
                maxHeight: VisionOrnamentMetrics.controlGroupHeight
            )
            .background {
                VisionContinueViewingCapsuleBackground()
            }
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "\(Strings.continueViewing), \(progress.collectionName)"))
    }
}

private struct VisionContinueViewingCapsuleBackground: View {
    var body: some View {
        Capsule()
            .fill(.clear)
            .background(.ultraThinMaterial, in: Capsule())
    }
}
