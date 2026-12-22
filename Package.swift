// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "NftPlayerSyncCore",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v26)
    ],
    targets: [
        .target(
            name: "NftPlayerSyncCore",
            path: "Shared",
            exclude: [
                "Assets",
                "Views",
                "Extensions/CollectionsGridScrollViewHelpers.swift",
                "Extensions/Links.swift",
                "Extensions/Notification.swift",
                "Models/Chain.swift",
                "Models/CardNft2CardMetadata.swift",
                "Models/CollectionBrowseThumbnails.swift",
                "Models/CollectionCatalog.swift",
                "Models/CollectionPreparationState.swift",
                "Models/CollectionsGridScrollMemory.swift",
                "Models/Consts.swift",
                "Models/Images.swift",
                "Models/NftGallery.swift",
                "Models/NativeMetalCardMetadata.swift",
                "Models/PonchoDrifellaCardMetadata.swift",
                "Models/PlayerCollectionBrowserSupport.swift",
                "Models/PlayerWidgetTokenInsertion.swift",
                "Services/CollectionBrowseThumbnailWindowPlanner.swift",
                "Services/DownloadableMediaCache.swift",
                "Services/DownloadableMediaCacheSupport.swift",
                "Services/DownloadableMediaAvailabilityCoordinator.swift",
                "Services/DownloadableMediaDecodeCoordinator.swift",
                "Services/DownloadableMediaDecodeQueue.swift",
                "Services/DownloadableMediaDemand.swift",
                "Services/DownloadableMediaDownloadCoordinator.swift",
                "Services/DownloadableMediaWindowPlanner.swift",
                "Services/DownloadableMediaDownloadScheduler.swift",
                "Services/DownloadableMediaEviction.swift",
                "Services/PlayerMediaWindowBuilder.swift",
                "Services/DownloadableMediaDownloader.swift",
                "Services/DownloadableMediaImageDecoder.swift",
                "Services/DownloadableMediaMemoryCache.swift",
                "Services/DownloadableMediaDiskStore.swift",
                "Services/CardNft2AssetCache.swift",
                "Services/NativeMetalCardAssetCache.swift",
                "Services/NativeMetalCardRendererCore.swift",
                "Services/PlayerLocalHTMLFile.swift",
                "Services/PlayerLocalMedia.swift",
                "Services/PlayerMediaLoader.swift",
                "Services/PlayerMediaMetadata.swift",
                "Services/PlayerMediaRequest.swift",
                "Services/PlayerStaticImageRecovery.swift",
                "Services/PlayerTokenPrewarmer.swift",
                "Services/PlayerWebContentLoadCoordinator.swift",
                "Services/PlayerWebDependencyLoader.swift",
                "Services/PonchoDrifellaAssetCache.swift"
            ],
            sources: [
                "Models/CompactTokenManifest.swift",
                "Models/ArtworkMediaResolver.swift",
                "Models/CollectionBrowserConfiguration.swift",
                "Models/CollectionPlatformAvailability.swift",
                "Models/ArtworkAssetPolicy.swift",
                "Models/MobilePlayerBrowserLayout.swift",
                "Models/PlayerBrowserGridCrossfade.swift",
                "Models/PlayerBrowserGridSourceCoverage.swift",
                "Models/PlayerBrowserGridInteractionCoordinator.swift",
                "Models/PlayerBrowserGridTransitionRuntime.swift",
                "Models/PlayerBrowserGridPinchPolicy.swift",
                "Models/PlayerCardMinimizePinchPolicy.swift",
                "Models/PlayerCollectionScrollPolicy.swift",
                "Models/PlayerSyncTypes.swift",
                "Models/PlayerViewingProgressRefresh.swift",
                "Models/PlayerViewingProgressStore.swift",
                "Models/PlayerViewingSessionTracker.swift",
                "Models/PlayerZoomGeometry.swift",
                "Models/PlayerPageWindow.swift",
                "Models/PlayerBookmarksStore.swift",
                "Models/PlayerBookmarkController.swift",
                "Models/Strings.swift",
                "Models/WidgetDeepLink.swift",
                "Models/WidgetArtwork.swift",
                "Services/PlayerICloudSync.swift",
                "Services/PersistentArtworkDependencyCache.swift",
                "Services/PersistentCollectionCoverCache.swift",
                "Services/PersistentCollectionTokenCache.swift",
                "Services/CollectionCoverImageCache.swift",
                "Services/CollectionCoverRecovery.swift",
                "Services/PersistentJavaScriptLibrary.swift",
                "Services/PersistentWebContentLoadGate.swift"
            ],
            swiftSettings: [
                .enableUpcomingFeature("InferIsolatedConformances"),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault")
            ]
        ),
        .testTarget(
            name: "NftPlayerSyncCoreTests",
            dependencies: ["NftPlayerSyncCore"],
            path: "Tests/NftPlayerSyncCoreTests",
            swiftSettings: [
                .enableUpcomingFeature("InferIsolatedConformances"),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault")
            ]
        )
    ],
    swiftLanguageModes: [.v6]
)
