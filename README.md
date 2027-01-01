# nft-player

Requires iOS, iPadOS, macOS, visionOS, or tvOS 26.0 or later.

download on the [app store](https://player.lil.org)

![nft player on apple tv](https://github.com/user-attachments/assets/abe9fe36-fa9d-4a49-9567-c435d8da6c2a)

> [!IMPORTANT]  
> big thanks to [nouns](https://nouns.camp) for supporting nft player with a [garden round](https://prop.house/0x6c7f962819d04c5e95a1ca750e8f076c9735da2b/2) grant

## development

Builds and tests run in a dedicated headless macOS VM on Apple silicon. The host compiles a small Virtualization.framework launcher, starts the VM and transfers files. Project builds, app windows, simulators and test processes stay in the guest.

### Shared code

The four apps link the local `PlayerCore` product from [Package.swift](Package.swift). The widgets link only `PlayerCatalog`. SwiftPM discovers source and test files in the corresponding folders under `Sources` and `Tests`.

| Module | Owns | Project dependencies |
| --- | --- | --- |
| [PlayerCatalog](Sources/PlayerCatalog) | Collection, artist and script metadata, catalog validation, compact manifests, token indexes, media URLs, platform availability and widget data | None |
| [PlayerMedia](Sources/PlayerMedia) | Media selection, artwork HTML, Art Blocks calibration, presentation, recovery, adjacent preloads, persistent dependencies and covers | PlayerCatalog |
| [PlayerMediaCache](Sources/PlayerMediaCache) | Download scheduling, playback windows, image decoding, file leases, disk storage and eviction | PlayerMedia, PlayerCatalog, PlayerPlayback |
| [PlayerPlayback](Sources/PlayerPlayback) | Page order, navigation, page windows, restoration, zoom and browser layout, gestures and transitions | PlayerCatalog |
| [PlayerSync](Sources/PlayerSync) | Bookmarks, progress, session ordering and CloudKit | None |

The apps and widgets use [PlayerCatalog](Sources/PlayerCatalog/CatalogSnapshot.swift) to load valid records in catalog order and report problems with individual entries. The [player-catalog](Sources/PlayerCatalogTool) executable uses the same schema to [validate the catalog, update manifests and generate widget resources](docs/catalog.md#updating-metadata). Run `scripts/test.sh exec player-catalog validate` to check the bundled catalog without downloading artwork. The VM runs this check during tooling tests and Release builds.

The app targets supply views, renderers and adapters that need application resources or platform types. Xcode tracks their synchronized folders in `nft-player.xcodeproj`. The collection browser, collections grid, [pager](Features/Pager) and native cards use folder-level target membership under `Features`.

[PlayerPageOrder](Sources/PlayerPlayback/PlayerPageOrder.swift) maps each page position to its catalog row. [PlayerPlaybackSession](Shared/Models/PlayerPlaybackSession.swift) gives all four apps an immutable page with its artwork, bookmark target, playable neighbors and completion state. The player can prepare a neighbor without recording a view. A settled page can update progress only while it belongs to the same session and page order.

The iOS and visionOS pagers share [edge tap recognition](Sources/PlayerPlayback/PlayerEdgeTap.swift), [zoomed pan handling](Sources/PlayerPlayback/PlayerZoomPagingPan.swift) and [page navigation](Sources/PlayerPlayback/PlayerPagerNavigation.swift). A pan releases the pager once it moves outward at the edge of the zoomed artwork. During a transition, iOS ignores additional page turns. On visionOS, the latest navigation command replaces any queued turn. The pager rechecks the destination after the transition finishes or is cancelled. A new swipe, navigation command or accepted View Again request cancels a turn still waiting to run.

In the iOS collection browser, [CollectionBrowserViewport](nft-player-ios/CollectionBrowserViewport.swift) owns the collection view, layout and scroll coordinator. It keeps the focused artwork in place across changes to display scale, safe areas and image dimensions. The [scroll coordinator](nft-player-ios/MobilePlayerCollectionBrowserScrollCoordinator.swift) tracks focus and publishes settled positions. Cancelling a transition restores the original offset when the geometry still matches, or recomputes the position for the new viewport.

[PlayerBrowserGridTransitionRuntime](Sources/PlayerPlayback/PlayerBrowserGridTransitionRuntime.swift) orders pinch and grid menu effects, including recovery if the renderer cannot finish a transition. The iOS grid coordinator performs each effect and reports the result before requesting the next one.

[PlayerBrowserGridDestinationPlan](Sources/PlayerPlayback/PlayerBrowserGridDestinationPlan.swift) maps selected source cells to destination items before rendering. Aligned grids use a fixed row and column shift. Other layouts match the nearest destination. When cells compete for the same item, visible cells take priority over buffered cells and the lower source index breaks ties. The renderer uses the same mapping for thumbnail requests, animation and the final handoff. A destination stays uncovered until its source has a prepared image.

During a pinch, [PlayerBrowserGridRenderFrame](Sources/PlayerPlayback/PlayerBrowserGridRenderFrame.swift) tracks geometry and fade progress separately. The renderer can skip equivalent frames, but it must process changes that start a fade, reverse it or release a fallback. The [coverage plan](Sources/PlayerPlayback/PlayerBrowserGridSourceCoverage.swift) removes overlapping temporary cells as soon as a source can draw the destination. If that source disappears during a fade, the renderer fills the gap before painting the next frame.

The [scheduler](Sources/PlayerPlayback/PlayerBrowserGridScheduler.swift) picks the next operation within the available frame budget. The [work queue](Sources/PlayerPlayback/PlayerBrowserGridWorkQueue.swift) keeps one entry per job and releases cancelled image results immediately. The [representation store](Sources/PlayerPlayback/PlayerBrowserGridRepresentationStore.swift) tracks each cell independently, even when two cells show the same artwork. When a cell is reused, the player retires work for the old item before calling cancellation handlers.

[GridMaterializer](nft-player-ios/GridMaterializer.swift) applies these decisions on iOS. [GridTransitionCells](nft-player-ios/GridTransitionCells.swift) registers and recycles views, [GridTransitionImages](nft-player-ios/GridTransitionImages.swift) loads and installs artwork, and [GridPlaneRenderer](nft-player-ios/GridPlaneRenderer.swift) applies transforms and masks.

The [image pipeline](nft-player-ios/MobilePlayerCollectionBrowserImagePipeline.swift) sends one thumbnail request through the playback session to the [shared planner](Features/CollectionBrowser/CollectionBrowseThumbnailWindowPlanner.swift), which also serves the Mac browser.

### Media rendering

[PlayerMediaSources](Shared/Services/PlayerMediaSources.swift) connects the download cache to one [PlayerMediaRecoverySession](Sources/PlayerMedia/PlayerMediaRecoverySession.swift) per player. The session coordinates file lookups, page preparation, fallback playback and retries across all four apps and the iOS external display. Changing artwork cancels pending work and releases the old file lease. Updating the neighboring artwork keeps the current session alive.

[PlayerMediaPage](Sources/PlayerMedia/PlayerMediaPage.swift) binds a local page to the file version that produced it. Images use a versioned URL, and videos use the file URL and resume position. Both wrappers are ready synchronously. Downloaded HTML is read off the main actor, uses the final download URL as its base, and is checked for replacement before display. The Mac and external display present it inline. The iOS pager and visionOS restrict file access to the wrapper directory. The pager handles sizing in its zoom view.

[PlayerLocalMedia](Sources/PlayerMedia/PlayerLocalMedia.swift) handles replacement, presentation checks and preloading on Mac and iOS. On tvOS and visionOS, [PlayerMediaLoader](Shared/Services/PlayerMediaLoader.swift) publishes the prepared page to SwiftUI. The platform views own previews, zoom and playback controls. On tvOS, the wrapper includes playback signals when it is built, so changing the preload leaves the playing document untouched.

[PlayerMediaPlayback](Sources/PlayerMedia/PlayerMediaPlayback.swift) decides how to handle a failure. A newer cached file gets first priority. Otherwise the session can start a remote source, wait for a pending file or offer Retry. The iOS pager normally waits for its playback window. Mac previews stay cache-only. Renderers handle thumbnails, zoom and error presentation.

Each remote load and Retry action has its own identity. A late callback cannot take over a newer presentation. A cached file can replace a pending fallback. Once remote playback starts, it continues until a failure or sustained stall. Each stall check has its own identity, even for two stalls at the same position. A new interruption cancels the previous check and any pending file verification. A playback error takes priority over a stall, and its position survives until the replacement starts playing.

On iOS and Mac, the shared player watches a cached movie for errors and a stream for both errors and stalls. During a stall it keeps listening for an error while it checks the replacement. Resuming the stream restores stall detection.

On tvOS and visionOS, playback signals stay active and the shared player checks that the cached video is readable just before switching to it. A refresh can finish downloading a video even if the stream has already recovered. A missing file reported by a delayed disk check can only trigger a retry for the interruption that started the check.

[PlayerMediaFileResolver](Sources/PlayerMedia/PlayerMediaFileResolver.swift) checks the cache, waits for a playback window or requests a download. When retrying a failed file, it passes the exact version to the cache for cleanup.

If a remote animation fails on tvOS or visionOS, the player lets any pending local replacement finish. If the animation had already started playing, the player checks for a copy cached during playback. On visionOS, the web view listens for errors on the displayed image until its document is replaced. Errors from preloaded images cannot interrupt playback.

If neither source works, the player shows Retry. A timeout or navigation failure leaves the cached artwork intact. An explicit decode failure marks that version for replacement on Retry. If another viewer still holds the failed file, Retry stays available until the player can replace it.

On tvOS, a native image that is the only way to display an animation stays visible when a cached file arrives. The native Retry button bypasses the local HTTP cache. A failed animation also drops the matching cached response before handing recovery back to the shared player. An optional preview can fail without interrupting a working web view.

[PlayerMediaWindowBuilder](Sources/PlayerMediaCache/PlayerMediaWindowBuilder.swift) keeps one catalog lookup function and reuses overlapping descriptors as the viewer moves through a collection. Each playback session owns its builder. A window keeps its original page order and lookup function so network changes can resize it independently. Leaving widget order resets the paging speed estimate.

The iOS pager waits for its playback window to download the file. If that transfer fails, the pager keeps the thumbnail visible until a remote image or video is ready and preserves the current zoom when switching to it. The pager waits for the current remote image to load before asking WebKit to preload its neighbor. A thumbnail that arrives after an artwork failure appears behind the Retry button.

On Mac, a cached video that fails during playback resumes from a newer file when available, otherwise from the stream. A stream error triggers a local file request. A stalled stream keeps playing if it recovers before the file is ready. If both sources fail, Retry keeps the saved position and replaces only the failed file version. If a replacement disappears during preparation and the next download fails, the Retry button stays available.

On Mac, Retry reopens the cached artwork after a presentation timeout or wrapper navigation failure. Confirmed decode failures and empty HTML documents still trigger replacement on Retry.

The iOS pager offers Retry if a stream stalls before its first frame. Once playback has started, two seconds of buffering trigger a disk check. The pager reuses a cached video or requests the file once if it’s missing. A recovered stream keeps playing. If the stream fails during the download, the pager shows the cached thumbnail while the download finishes. Switching to the local video preserves zoom and the latest playback position. If the download fails and the stream is still stalled, the pager offers Retry at the saved position. The prompt disappears if playback resumes. When WebKit denies autoplay without reporting a media error, Retry reuses the cached video.

On tvOS and visionOS, a refresh, stream error or two seconds of buffering can request a missing video. During startup, a stall triggers a disk check even if the cache still lists a previously failed copy. The stream can start while the player waits for a replacement.

When a playing stream stalls, the player confirms the stall before verifying an eligible cached file and again before switching to it. If the cache lists a previously failed copy, the player checks the disk first and confirms the stall only if it finds a replacement. If the file disappears, the player can request it once more per stall or error. Joining a pending download preserves that retry. A navigation failure allows one automatic retry of the wrapper after remote playback starts. A media error rules out that copy until the file changes.

[DownloadableMediaKey](Sources/PlayerMediaCache/DownloadableMediaKey.swift) gives each asset one collection directory and filename, shared by download requests, file leases and decoded images. The key includes the collection ID, token index, token ID, source URL fingerprint and file extension. Display purpose and aspect ratio share the same file. Decoded sizes have separate memory entries.

New downloads go into `DownloadableTokenMedia-v2`. For the first seven days after that directory is created, a cache miss can [reuse a legacy file](Sources/PlayerMediaCache/DownloadableMediaLegacyCache.swift) and its metadata. The original collection and token IDs must map unambiguously to the exact spelling on disk. If the move fails or the name is ambiguous, the player downloads the asset as usual.

After the grace period, each cache startup removes up to 2,048 old entries in the background. Playback and eviction use only the versioned directory.

[DownloadableMediaCache](Sources/PlayerMediaCache/DownloadableMediaCache.swift) checks the file generation before cleanup so a delayed failure cannot delete a replacement. Cleanup for a corrupt image waits for the last lease, rejects exports of that copy and allows one replacement download. Web media cleanups for the same key run in order. Readers wait until cleanup finishes and receive a notification if a replacement survives.

[PlayerMediaPresentation](Sources/PlayerMedia/PlayerMediaPresentation.swift) checks the artwork after its HTML wrapper loads. Each document gets one check at a time. Replacing a document cancels the old check. Local images must load successfully before the player preloads a neighbor or resets the limit of one automatic recovery attempt for a missing animated image. HTML and video can retry on a later refresh.

[PlayerMediaHTML](Sources/PlayerMedia/PlayerMediaHTML.swift) rejects whitespace-only files before building the protected document wrapper. Once WebKit loads the frame, the player checks its body for artwork. Metadata, comments and empty containers alone count as blank. Scripts and styles can draw later. The player checks for a replacement before acting on a failure from an older document.

If a wrapper cannot be written or opened, Retry reuses the cached artwork. On iOS, tvOS and visionOS, Retry checks the file on disk and downloads it again if it disappeared. The Mac player preserves zoom while retrying.

On iOS, the pager requests one replacement if an HTML document, animated image or video disappears during preparation. It shows the cached thumbnail when available, including behind Retry if the HTML download fails. If a stream fails and the video listed in the cache is missing from disk, the pager requests a replacement and resumes at the saved position.

After reconnecting, the iOS pager can prepare a local file while a remote image or video is still loading. If either source fails, the other can still finish. If both fail, the pager offers Retry. For HTML, the pager offers Retry if the replacement disappears or the connection drops before an automatic retry is scheduled.

On tvOS and visionOS, once the player reads the HTML, it can display it even if the cached file disappears. A replacement file takes priority when detected. On visionOS, Retry stays centered in the window even when the artwork is zoomed or panned.

On iOS, the [playback session registry](nft-player-ios/MobilePlaybackController.swift) keeps auto-lock disabled from the first player opening until the last one closes. It resets motion calibration at those two points. The external display follows the latest window to focus an artwork or settle on a new browser item. Closing that window restores the most recent remaining artwork and its image preload. Windows that have yet to show artwork and preload updates in other windows cannot take over the display.

External displays request missing files directly. They show a cached preview or a loading indicator while waiting for playback. A pause or brief buffering interruption during startup keeps the preview in place until the same video resumes and advances. If a download fails, the preview stays visible until WebKit decodes the remote image or the video starts advancing. Playing animations and videos continue uninterrupted when the cached copy arrives.

If a local video fails during playback, the iOS pager and external display check for a newer cached copy and resume it at the saved position. If there’s no replacement, the external display tries the stream at that position and skips the failed file until it changes. If neither source works, the display keeps the preview or shows “Artwork unavailable.”

If a stream fails, the external display saves the playback position until a local copy starts playing. A two-second buffering stall can also trigger a switch when a local copy is available. If buffering resolves before the file arrives, the stream keeps playing. Protected HTML artwork loads directly from memory without a temporary copy of the document.

[PlayerMediaFileVersions](Sources/PlayerMedia/PlayerMediaFileVersions.swift) tracks the current file separately from the adjacent image so a direction change can update the preload without restarting playback. On iOS and macOS, if neither the size nor the modification date of the current file is available, the player checks that the file still exists on disk. Adjacent image preloads rely on the cache index when that metadata is missing.

### One-time setup

Install Xcode 27 or newer. Setup reuses the provisioning utilities in a sibling `../big-wallet` checkout and the stopped, locally signed development baseline in `~/Library/Application Support/Big Wallet Test VM`. It takes an APFS copy-on-write clone, assigns fresh machine and network identities, and installs an NFT Player login agent and a dedicated SSH key in the clone. Setup never boots the template or a Big Wallet test machine.

```sh
scripts/test.sh setup
scripts/test.sh status
```

The VM lives under `~/Library/Application Support/NFT Player Test VM`. It uses 4 CPUs, 8 GiB of memory and a Retina display. The visionOS suite uses 6 CPUs and 12 GiB. The iOS suite, full suite and exhaustive Art Blocks sweep use 6 CPUs and 16 GiB. Its sparse disks share unchanged blocks with the template and grow as the guest writes data. The existing guest account and installed Xcode and simulator runtimes come from the template. Subsequent runs use only NFT Player's own VM and lock. One job runs at a time. If setup or guest verification fails, the command stops.

### Running tests

```sh
scripts/test.sh
scripts/test.sh tools
scripts/test.sh swift
scripts/test.sh swift --filter PlayerCatalogToolTests
scripts/test.sh swift --filter ArtBlocksCalibrationTests
scripts/test.sh swift --filter BookmarkPartitionSyncTests
scripts/test.sh swift -c release --filter BookmarkPerformanceTests
scripts/test.sh swift --filter PlayerMediaPlaybackTests
scripts/test.sh swift --filter PlayerMediaRecoverySessionTests
scripts/test.sh swift --filter PlayerMediaCacheTests
scripts/test.sh swift --filter PlayerPlaybackTests
scripts/test.sh swift --filter DownloadableMediaFileCleanupTests
scripts/test.sh swift --filter CollectionPlatformAvailabilityTests
scripts/test.sh macos
scripts/test.sh ios nft-player-iosTests/ArtBlocksExternalDisplayTests
scripts/test.sh ios nft-player-iosTests/DownloadableMediaCacheTests
scripts/test.sh ios nft-player-iosTests/MobilePlayerCollectionBrowserGridRendererTests nft-player-iosTests/GridMaterializationSchedulerTests
scripts/test.sh ios nft-player-iosTests/MobileCollectionBrowserGridModePresentationTests/testCachedGridScrollingAndTransitionPerformance
scripts/test.sh visionos
scripts/test.sh artblocks
scripts/test.sh build macos
scripts/test.sh build-for-testing
scripts/test.sh exec xcrun simctl list devices available
```

With no arguments, the runner executes tooling, Swift package, macOS, visionOS and iOS tests. Pass Xcode test identifiers after the platform to focus on a target, class or method. Test runs fail if no cases run or if any requested Xcode identifier or Swift package filter matches no cases.

The [SwiftPM cache suites](Tests/PlayerMediaCacheTests) cover scheduling, file leases, availability, decoding and recovery using generated media and controlled transfers. The [iOS cache tests](nft-player-iosTests/DownloadableMediaCacheTests.swift) cover UIKit images, memory warnings, platform-specific cache policies and player integration. Both targets compile the same [test fixtures](Tests/PlayerMediaCacheTests/Support).

The [bookmark performance test](Tests/PlayerSyncTests/BookmarkPerformanceTests.swift) measures migration from defaults, reopening, reads, toggles and the change in live heap allocations. Look for `BOOKMARK_BENCH` in the Release job’s `run.log`. The test seeds one collection with 100, 10,000 or 50,000 records, including deletions. It measures 21 toggles after three warmups. The overflow case runs tvOS recovery in the Mac test process, including the size check for the entire test defaults domain. Compare runs on the same configuration.

The [browser performance test](nft-player-iosTests/CollectionBrowserPerformanceTests.swift) uses the Fidenza manifest and a synthetic cached thumbnail. It checks that all visible cells display images before each switch and before and after scrolling. At least one newly visible cell must already show an image during the drag.

Look for `Browser timing` in the job’s `run.log`. Compare runs on the same device and build configuration.

- Six switches between five and nine columns report median and maximum time from the mode request until the transition cover is removed. This includes the fade and the 50 ms grace period before selection resumes.
- After a two-screen warmup scroll, three round trips in the nine-column grid provide 180 samples. The test reports median and p95 for synchronous scrolling and layout work and for time between display link callbacks. Neither measures GPU rendering time.

The normal Mac suite renders six representative projects. `artblocks` checks all 292 projects at five token positions including a revisit. It starts a fresh test process for each of six batches so WebKit can release resources between batches. The `build` command makes a Release build for the requested platform. `build-for-testing` compiles the iOS and visionOS simulator test bundles in Release without starting a simulator. Use it when changing package boundaries or test access. Builds use local signing inside the VM. Distribution signing and the project's normal signing settings stay separate.

Each job copies tracked files and nonignored edits, including new source files. Native test jobs and `exec` stage cached host fixtures separately. The guest validates them against the catalog and uses them only to fill missing or corrupt cache entries. The `tools`, `all` and `exec` jobs also copy the App Store screenshots for validation. The runner skips Git history, signing inputs and release artifacts. The guest has its own working copy and build caches. Test results are logged under `build/vm-results/`, and the VM shuts down at the end of the job.

## iCloud sync

[ViewingStorage](Sources/PlayerSync/ViewingStorage.swift) saves all positions and Continue Viewing in one UserDefaults value. It encodes the current position and recent list separately inside that value, so ordinary page turns can reuse the bytes for older history. Switching collections or changing earlier entries rebuilds those bytes.

A local page turn saves the position and Continue Viewing together in one atomic update. During sync, the viewing store commits each record independently and sends one notification after applying a batch of changes. A failed write leaves other successful changes visible. Windows share a cached progress snapshot until the positions or recent list change.

The viewing and bookmark stores report committed local edits and repairs to [PlayerICloudSync](Sources/PlayerSync/PlayerICloudSync.swift), which schedules uploads, retries and foreground refreshes. [PlayerCloudSyncEngine](Sources/PlayerSync/PlayerCloudSyncEngine.swift) coordinates merges and conflict retries. [PlayerCloudRecords](Sources/PlayerSync/PlayerCloudRecords.swift) handles CloudKit requests and record validation.

On first use the player imports the original JSON records. It removes matching originals only after reading back the saved snapshot. If migration fails, the original positions remain readable. Damaged progress blocks edits and uploads until it can be read again. Collections and widget tokens can still open, and Continue Viewing can fall back to the position selected in the app.

[ViewingMerge](Sources/PlayerSync/ViewingMerge.swift) gives explicit collection edits priority over legacy empty lists. For each collection the newest edit wins, with removal winning a tie. Equal-time entries of the same kind sort by collection ID. The main list keeps the 20 most recent openings and 20 most recent removals. The optional `earlierEntries` and `earlierRemovals` maps preserve older edits so offline devices converge. The player restores quarantined entries before sorting the outgoing list.

[PlayerPersistenceUpdates](Sources/PlayerSync/PlayerPersistenceUpdates.swift) orders viewing progress and Continue Viewing together and saves bookmarks on a separate queue. Opening or restarting a collection waits only for pending viewing writes. The background sync coordinator waits for both queues to drain before syncing.

A restart captures its removal timestamp after those viewing writes finish. If a local opening finishes during preparation, the removal can tie that opening. A newer remote edit still wins. The first playable artwork saves its original position without reopening the collection and retries a failed removal. If a clock correction puts the first pages before the removal, their position and Continue Viewing updates use the next clock tick. Moving forward resumes ordinary updates.

The player fetches viewing progress, Continue Viewing, and the bookmark root together on launch and activation. If a sync is still running when the app returns to the foreground, the player fetches fresh records after it finishes. It uploads changed records and retries conflicts after merging server values. When CloudKit rejects a batch for size, the player splits the rejected records into smaller requests.

While the app stays active, idle checks back off from one minute to five minutes. Applying a remote change resets the interval, even if the same batch contains invalid timestamps. Local changes sync after 1.5 seconds without further edits. New edits never postpone a scheduled retry. Signing out pauses polling until activation or an iCloud account change.

### Bookmark storage and migration

[BookmarkDatabase](Sources/PlayerSync/BookmarkDatabase.swift) uses the system SQLite library. Each row is keyed by collection and token ID and holds the bookmark dates, deletion flag, rejected cloud versions and local pending flag. An ordinary edit writes that row and the library revision in one transaction. A stale writer cannot commit over a newer revision.

[PlayerBookmarksStore](Sources/PlayerSync/PlayerBookmarksStore.swift) shares one in-memory copy with the player controls. It updates the selected entry after a successful commit. It tracks the newest timestamp incrementally so normal edits avoid scanning history. Initial loading, clock repair and CloudKit reconciliation can examine the whole library. A merge writes only rows that changed.

[BookmarkStorage](Sources/PlayerSync/BookmarkStorage.swift) keeps `Bookmarks.sqlite` in Application Support on macOS, iOS and visionOS. [LegacyBookmarks](Sources/PlayerSync/LegacyBookmarks.swift) imports JSON, compressed defaults and older tvOS archives, including deletions and protected versions. The first save builds a database beside its destination. It checks that the source values and files are unchanged before installing SQLite, verifies the installed revision and retires only the originals it read. An unreadable database blocks edits and uploads without affecting viewing history.

#### CloudKit

[BookmarkMerge](Sources/PlayerSync/BookmarkMerge.swift) computes the local history, rejected versions, and upload plan from one snapshot. It resolves overlapping cloud copies before applying them to local edits. A future-dated value cannot replace a protected edit. After a partial read, an unseen version that was already plausible can still merge on retry unless a local edit succeeds. Rejections remain until a complete read covers the partition that could contain them.

[BookmarkPartitions](Sources/PlayerSync/BookmarkPartitions.swift) keeps small histories in the original version 1 record. A history over 128 KiB, or a multi-entry record rejected for size, splits into 16 children using a stable hash of collection and token IDs. Only overflowing children split further. New bookmarks must fit the 512 KiB single-entry limit, including both IDs and room for a later deletion. The CloudKit record type, field names, and deletion history stay intact.

[BookmarkPartitionSync](Sources/PlayerSync/BookmarkPartitionSync.swift) applies the readable parent first. It checks child zero for interrupted splits, including under unchanged leaves. A reader adopts a split only after validating every child. During a first upload, retries keep the local snapshot until a server root exists. A writer reserves missing intermediate parents, uploads changed leaves, then publishes version 2 routing markers from the bottom up. A broken published branch stops bookmark sync until the entire snapshot is readable. CloudKit change tags allow reuse of unchanged records.

#### tvOS storage

tvOS stores the bookmarks it knows about in SQLite under Caches. If tvOS clears the file while the player is running, the player can rebuild it from memory. After a cold start, [TVBookmarkRecovery](Sources/PlayerSync/TVBookmarkRecovery.swift) loads the saved edits and recent history from defaults. The next change creates a new database. CloudKit fills in older bookmarks as they arrive. Only an explicit deletion removes a bookmark.

[TVBookmarkOutbox](Sources/PlayerSync/TVBookmarkOutbox.swift) reserves space for the latest unconfirmed edit per bookmark, including deletions and the rejected cloud versions that protect those edits. A matching published version clears the edit. Staged partitions wait for publication of their routing markers. Ordinary toggles reuse the encoded history and update only the pending data.

The player checks the shared [defaults budget](Sources/PlayerSync/PlayerDefaultsBudget.swift) before committing SQLite, then publishes one recovery value. SQLite mirrors pending edits so the next launch can repair an interrupted write. Each payload is limited to 128 KiB after compression and the defaults domain stays below 1,000,000 bytes. Recent history uses the remaining room. If the edits alone cannot fit, the player leaves the previous save intact.

Legacy data is imported once. If installation fails and tvOS evicts the original file, the running player retries from memory. After verifying the replacement, the player removes the old defaults entry and uses the freed space for recent history. Without iCloud, a cold start after eviction can only restore the bookmarks retained in defaults.

**Compatibility** — Older clients skip migrated bookmark histories and keep their local edits until updated. The CloudKit record types and versions for viewing history stay the same. Older clients can read the Continue Viewing list but ignore earlier openings and removals and may discard them on upload. Update all devices for consistent sync. Downgrading the app leaves the new local bookmark and viewing stores unavailable to the older version.

## reference

- [Catalog and artwork](docs/catalog.md): metadata, compact manifests, imports, CDN assets, and test fixtures.
- [Releasing](docs/releasing.md): App Store metadata, validation, releases, and version bumps with asc 1.9.1 or later.
