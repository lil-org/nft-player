// ∅ 2026 lil org

import Foundation
import SwiftUI
import UIKit

private let tvContinueViewingButtonMaxWidth: CGFloat = 500
private let tvContinueViewingCollectionNameMaxWidth: CGFloat = 440
private let tvCollectionGridMinimumItemWidth: CGFloat = 230
private let tvCollectionGridColumnSpacing: CGFloat = 32
private let tvCollectionGridRowSpacing: CGFloat = 32
private let tvCollectionGridItemInset: CGFloat = 10
private let tvCollectionGridCornerRadius: CGFloat = 10
private let tvCollectionGridFocusedScale: CGFloat = 1.025
private let tvCollectionGridFocusRingOutset: CGFloat = 6
private let tvCollectionGridFocusRingWidth: CGFloat = 4

struct TvCollectionsView: View {
    
    private let collectionItems: [CollectionCatalogItem]
    @FocusState private var focusedGridDisplayedIndex: Int?
    @State private var gridPassCount: Int
    @State private var gridWidth: CGFloat = 0
    @State private var gridScrollMemoryTracker: CollectionsGridScrollMemoryTracker
    @State private var hasRestoredInitialGridScrollPosition: Bool
    @State private var playerModel: PlayerModel?
    @State private var openingDestination: CollectionOpeningDestination?
    @State private var isNavigatingToPlayer = false
    @State private var showPreferencesAlert = false
    @State private var progressRefresh = PlayerViewingProgressRefresh()
    @State private var pendingRestoredFocusDisplayedIndex: Int?
    @State private var restoredFocusTask: Task<Void, Never>?
    @State private var playerPresentationGate = PlayerPresentationRequestGate()
    @State private var collectionPreparation = CollectionPreparationState()

    init(collectionItems: [CollectionCatalogItem] = CollectionCatalog.allItems) {
        self.collectionItems = collectionItems
        let gridScrollMemoryTracker = CollectionsGridScrollMemoryTracker(items: collectionItems)
        _gridPassCount = State(initialValue: gridScrollMemoryTracker.initialGridPassCount)
        _gridScrollMemoryTracker = State(initialValue: gridScrollMemoryTracker)
        _hasRestoredInitialGridScrollPosition = State(
            initialValue: gridScrollMemoryTracker.initialDisplayedIndex == nil
        )
    }
    
    var body: some View {
        NavigationStack {
            ScrollViewReader { scrollProxy in
                ScrollView {
                    createGrid()
                }
                .collectionsGridScrollMemoryTracking(
                    tracker: gridScrollMemoryTracker,
                    gridWidth: gridWidth,
                    minimumItemWidth: tvCollectionGridMinimumItemWidth,
                    columnSpacing: tvCollectionGridColumnSpacing,
                    rowSpacing: tvCollectionGridRowSpacing,
                    visibleItemCount: visibleItemCount
                )
                .opacity(
                    hasRestoredInitialGridScrollPosition && progressRefresh.hasLoaded
                        ? 1
                        : 0
                )
                .disabled(
                    !hasRestoredInitialGridScrollPosition || !progressRefresh.hasLoaded
                )
                .collectionsGridScrollMemoryRestoration(
                    using: scrollProxy,
                    tracker: gridScrollMemoryTracker,
                    hasRestored: $hasRestoredInitialGridScrollPosition,
                    onRestored: { displayedIndex in
                        pendingRestoredFocusDisplayedIndex = displayedIndex
                        scheduleInitialGridFocusIfReady()
                    }
                )
            }
            .toolbar {
                ToolbarItem(placement: .principal) {}
            }
            .navigationBarItems(
                leading: continueViewingNavigationItem,
                trailing: HStack {
                    Button(action: {
                        showPreferencesAlert = true
                    }) {
                        Images.preferences
                    }
                    .buttonStyle(PlainButtonStyle())
                    .foregroundStyle(.tertiary)
                    .alert(isPresented: $showPreferencesAlert) {
                        Alert(
                            title: Text(Strings.sendFeedback),
                            message: Text(Strings.lilOrgLinkWithEmojis),
                            dismissButton: .default(Text(Strings.ok))
                        )
                    }
                    
                    shuffleButton
                }
            )
            .navigationDestination(isPresented: playerPresentationBinding) {
                playerDestination
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                guard !isNavigatingToPlayer else { return }
                progressRefresh.request(prewarm: true)
            }
            .onReceive(
                NotificationCenter.default.publisher(for: .playerViewingProgressDidChange)
                    .receive(on: RunLoop.main)
            ) { _ in
                guard !isNavigatingToPlayer else { return }
                progressRefresh.request()
            }
            .task(id: progressRefresh.requestID) { [id = progressRefresh.requestID] in
                await performViewingProgressRefresh(id: id)
            }
            .collectionsGridScrollMemoryLifecycleFlush(tracker: gridScrollMemoryTracker)
            .preloadCollectionCovers()
            .animation(.easeInOut(duration: 0.16), value: continueViewingProgress)
        }
        .onChange(of: isNavigatingToPlayer) { _, isNavigatingToPlayer in
            if isNavigatingToPlayer {
                cancelRestoredGridFocus()
                return
            }
            progressRefresh.request(prewarm: true)
        }
        .onDisappear {
            cancelPendingPlayerPresentation()
            cancelRestoredGridFocus()
        }
    }
    
    private var shuffleButton: some View {
        Button(action: showRandomPlayer) {
            Images.shuffle
        }.buttonStyle(PlainButtonStyle()).foregroundStyle(.tertiary)
    }

    private var playerDestination: some View {
        ZStack {
            Color.black
            if let playerModel {
                TvPlayerView(playerModel: playerModel)
                    .id(ObjectIdentifier(playerModel))
            } else if let openingDestination {
                CollectionOpeningView(
                    destination: openingDestination,
                    preparation: collectionPreparation
                )
                .environment(\.colorScheme, .dark)
            }
        }
        .ignoresSafeArea()
        .navigationTitle(openingDestination?.title ?? "")
        .navigationBarHidden(playerModel != nil)
    }

    private var playerPresentationBinding: Binding<Bool> {
        Binding(
            get: { isNavigatingToPlayer },
            set: { isPresented in
                if isPresented {
                    isNavigatingToPlayer = true
                } else {
                    dismissPlayerDestination()
                }
            }
        )
    }

    private var continueViewingProgress: PlayerViewingProgress? {
        progressRefresh.snapshot.firstVisibleContinueViewingProgress { collectionId in
            Self.isVisiblePlayableCollection(collectionId, collectionItems: collectionItems)
        }
    }

    @ViewBuilder
    private var continueViewingNavigationItem: some View {
        if let continueViewingProgress {
            TvContinueViewingButton(progress: continueViewingProgress) {
                resumeViewing(continueViewingProgress)
            }
            .transition(.opacity)
        }
    }

    private func resetGridFocus(to displayedIndex: Int) {
        restoredFocusTask?.cancel()
        restoredFocusTask = Task { @MainActor in
            await nextMainRunLoopTurn()
            guard !Task.isCancelled,
                  !isNavigatingToPlayer else {
                return
            }
            focusedGridDisplayedIndex = displayedIndex
            restoredFocusTask = nil
        }
    }

    private func scheduleInitialGridFocusIfReady() {
        guard progressRefresh.hasLoaded,
              hasRestoredInitialGridScrollPosition,
              visibleItemCount > 0 else {
            return
        }
        let displayedIndex = pendingRestoredFocusDisplayedIndex ?? 0
        pendingRestoredFocusDisplayedIndex = nil
        resetGridFocus(to: displayedIndex)
    }

    private func cancelRestoredGridFocus() {
        restoredFocusTask?.cancel()
        restoredFocusTask = nil
        pendingRestoredFocusDisplayedIndex = nil
    }

    private func nextMainRunLoopTurn() async {
        await withCheckedContinuation { continuation in
            RunLoop.main.perform {
                continuation.resume()
            }
        }
    }
    
    private func createGrid() -> some View {
        let gridLayout = [
            GridItem(
                .adaptive(minimum: tvCollectionGridMinimumItemWidth),
                spacing: tvCollectionGridColumnSpacing
            )
        ]
        let grid = LazyVGrid(columns: gridLayout, alignment: .center, spacing: tvCollectionGridRowSpacing) {
            ForEach(0..<visibleItemCount, id: \.self) { index in
                let sourceIndex = sourceIndex(for: index)
                let item = collectionItems[sourceIndex]
                TvCollectionGridItemButton(
                    item: item,
                    progressPercent: progressRefresh.snapshot.percentagesByCollectionId[item.id],
                    hasViewedToEnd: progressRefresh.snapshot.viewedToEndCollectionIds.contains(item.id),
                    displayedIndex: index,
                    focusedDisplayedIndex: $focusedGridDisplayedIndex
                ) {
                    didSelectCollectionItem(item)
                }
                .padding(tvCollectionGridItemInset)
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
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                gridWidth = width
            }
            .padding(.horizontal)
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
    
    private func collectionItemContextMenu(item: CollectionCatalogItem) -> some View {
        Group {
            Text(item.name)
            if isPlayableCollectionItem(item) {
                Divider()
                Button(Strings.play, action: {
                    didSelectCollectionItem(item)
                })
            }
        }
    }
    
    private func didSelectCollectionItem(_ item: CollectionCatalogItem) {
        guard isPlayableCollectionItem(item) else { return }

        let progress = progressRefresh.snapshot.progress(collectionId: item.id)
        beginOpening(collectionId: item.id, progress: progress)
    }

    private func showRandomPlayer() {
        collectionPreparation.cancel()
        let request = playerPresentationGate.begin()
        Task {
            await PlayerPersistenceUpdates.flush()
            guard playerPresentationGate.isPending(request), !Task.isCancelled else { return }
            let snapshot = await PlayerViewingProgressStore.shared.progressSnapshot()
            guard playerPresentationGate.isPending(request), !Task.isCancelled else { return }
            guard let item = randomCollectionItemPreferringUnfinishedCollections(
                progressSnapshot: snapshot
            ) else { return }
            let savedProgress = snapshot.progress(collectionId: item.id)
            let progress = savedProgress?.isComplete == false ? savedProgress : nil

            playerModel = nil
            openingDestination = CollectionOpeningDestination(
                collectionId: item.id,
                initialTokenIndex: progress?.tokenIndex
            )
            isNavigatingToPlayer = true
            await openPlayer(
                collectionId: item.id,
                opening: .shuffle,
                request: request
            )
        }
    }

    private func isPlayableCollectionItem(_ item: CollectionCatalogItem) -> Bool {
        CollectionCatalog.canOpenCollection(specificCollectionId: item.id)
    }

    private func resumeViewing(_ progress: PlayerViewingProgress) {
        guard Self.isVisiblePlayableCollection(
            progress.collectionId,
            collectionItems: collectionItems
        ) else { return }
        beginOpening(collectionId: progress.collectionId, progress: progress)
    }

    private func beginOpening(collectionId: String, progress: PlayerViewingProgress?) {
        let request = beginPlayerPresentation(
            collectionId: collectionId,
            initialTokenIndex: progress?.tokenIndex
        )
        Task {
            await openPlayer(
                collectionId: collectionId,
                opening: .resume(fallback: progress),
                request: request
            )
        }
    }

    private func openPlayer(
        collectionId: String,
        opening: PlayerModel.Opening,
        request: PlayerPresentationRequestGate.Request
    ) async {
        guard playerPresentationGate.isPending(request), !Task.isCancelled else { return }
        guard CollectionCatalog.canOpenCollection(specificCollectionId: collectionId) else { return }
        guard await collectionPreparation.prepare(
            collectionId: collectionId,
            isCurrent: { playerPresentationGate.isPending(request) },
            retry: {
                Task {
                    await openPlayer(
                        collectionId: collectionId,
                        opening: opening,
                        request: request
                    )
                }
            }
        ) else { return }

        guard let model = await PlayerModel.restore(
            collectionId: collectionId,
            opening: opening,
            isCurrent: { playerPresentationGate.isPending(request) }
        ) else { return }
        let openingProgress = model.currentProgress
        playerPresentationGate.commit(
            request,
            present: {
                playerModel = model
            },
            persist: {
                if let openingProgress {
                    await model.markViewed(openingProgress)
                }
            }
        )
    }

    private func cancelPendingPlayerPresentation() {
        collectionPreparation.cancel()
        playerPresentationGate.cancel()
        if playerModel == nil {
            openingDestination = nil
            isNavigatingToPlayer = false
        }
    }

    private func beginPlayerPresentation(
        collectionId: String,
        initialTokenIndex: Int? = nil
    ) -> PlayerPresentationRequestGate.Request {
        collectionPreparation.cancel()
        let request = playerPresentationGate.begin()
        playerModel = nil
        openingDestination = CollectionOpeningDestination(
            collectionId: collectionId,
            initialTokenIndex: initialTokenIndex
        )
        isNavigatingToPlayer = true
        return request
    }

    private func dismissPlayerDestination() {
        cancelPendingPlayerPresentation()
        playerModel = nil
        openingDestination = nil
        isNavigatingToPlayer = false
    }

    private func randomCollectionItemPreferringUnfinishedCollections(
        progressSnapshot: PlayerViewingProgressSnapshot
    ) -> CollectionCatalogItem? {
        let playableItems = collectionItems.filter(isPlayableCollectionItem)
        guard !playableItems.isEmpty else { return nil }

        let unfinishedItems = playableItems.filter { !progressSnapshot.viewedToEndCollectionIds.contains($0.id) }
        return (unfinishedItems.isEmpty ? playableItems : unfinishedItems).randomElement()
    }

    private func performViewingProgressRefresh(id refreshID: Int) async {
        let snapshot = await PlayerViewingProgressStore.shared.progressSnapshot()
        guard let update = progressRefresh.apply(snapshot, id: refreshID) else { return }

        if update.isFirstLoad {
            scheduleInitialGridFocusIfReady()
        }
        if update.shouldPrewarm {
            schedulePlayerPrewarm()
        }
    }

    private func schedulePlayerPrewarm() {
        TvPlayerPrewarmer.scheduleAfterLaunch(
            continueViewingProgress: continueViewingProgress,
            initialCollectionIds: likelyInitialCollectionIds()
        )
    }

    private func likelyInitialCollectionIds() -> [String] {
        gridScrollMemoryTracker.initialCollectionIds(limit: 2)
    }

    private static func isVisiblePlayableCollection(
        _ collectionId: String,
        collectionItems: [CollectionCatalogItem]
    ) -> Bool {
        collectionItems.contains(where: { $0.id == collectionId })
            && CollectionCatalog.canOpenCollection(specificCollectionId: collectionId)
    }
    
}

private struct TvCollectionGridItemButton: View {
    let item: CollectionCatalogItem
    let progressPercent: Int?
    let hasViewedToEnd: Bool
    let displayedIndex: Int
    let focusedDisplayedIndex: FocusState<Int?>.Binding
    let action: () -> Void

    private var isFocused: Bool {
        focusedDisplayedIndex.wrappedValue == displayedIndex
    }

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                CollectionCoverImage(assetName: item.coverAssetName, hasCover: item.hasCover)
                    .contentShape(Rectangle())

                VStack {
                    Spacer()
                    title
                }

                progressBadge
                    .padding(8)
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: tvCollectionGridCornerRadius, style: .continuous))
            .overlay {
                if isFocused {
                    RoundedRectangle(
                        cornerRadius: tvCollectionGridCornerRadius + tvCollectionGridFocusRingOutset,
                        style: .continuous
                    )
                        .strokeBorder(.white.opacity(0.92), lineWidth: tvCollectionGridFocusRingWidth)
                        .padding(-tvCollectionGridFocusRingOutset)
                }
            }
            .shadow(color: isFocused ? .black.opacity(0.24) : .clear, radius: 10, y: 5)
            .scaleEffect(isFocused ? tvCollectionGridFocusedScale : 1)
        }
        .buttonStyle(TvCollectionGridButtonStyle())
        .focused(focusedDisplayedIndex, equals: displayedIndex)
        .tvCollectionGridFocusEffectDisabled()
        .zIndex(isFocused ? 1 : 0)
        .animation(.easeInOut(duration: 0.12), value: isFocused)
    }

    private var title: some View {
        HStack {
            Text(item.name)
                .font(.system(size: 15, weight: .regular))
                .lineLimit(2)
                .foregroundColor(.white)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 1)
                .background(Color.black.opacity(0.7))
                .cornerRadius(3)
                .padding(.leading, 4)
                .padding(.bottom, 3)
            Spacer()
        }
    }

    @ViewBuilder
    private var progressBadge: some View {
        if hasViewedToEnd {
            TvGridProgressBadge {
                Images.checkmark
                    .font(.caption.weight(.semibold))
            }
        } else if let progressPercent, progressPercent > 0 {
            TvGridProgressBadge {
                Text(Strings.percent(progressPercent))
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
            }
        }
    }
}

private struct TvCollectionGridButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.94 : 1)
    }
}

private extension View {
    @ViewBuilder
    func tvCollectionGridFocusEffectDisabled() -> some View {
        focusEffectDisabled()
    }
}

private struct TvGridProgressBadge<Content: View>: View {
    let content: () -> Content

    var body: some View {
        content()
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .frame(minWidth: 30, minHeight: 30)
            .background(Color.black.opacity(0.72), in: Capsule())
    }
}

private struct TvContinueViewingButton: View {
    let progress: PlayerViewingProgress
    let action: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Images.play
                    .font(.subheadline.weight(.bold))

                VStack(alignment: .leading, spacing: 2) {
                    Text(Strings.continueViewing)
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                    Text(progress.collectionName)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: tvContinueViewingCollectionNameMaxWidth, alignment: .leading)
                        .layoutPriority(1)
                }
            }
            .foregroundStyle(isFocused ? Color.black : Color.white.opacity(0.64))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: tvContinueViewingButtonMaxWidth, alignment: .leading)
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focused($isFocused)
        .accessibilityLabel(Text(verbatim: "\(Strings.continueViewing), \(progress.collectionName)"))
    }
}
