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
| [PlayerCatalog](Sources/PlayerCatalog) | Compact manifests, token indexes, media URLs, platform availability and widget data | None |
| [PlayerMedia](Sources/PlayerMedia) | Media selection, artwork HTML, presentation, recovery, adjacent preloads, persistent dependencies and covers | PlayerCatalog |
| [PlayerPlayback](Sources/PlayerPlayback) | Page windows, restoration, zoom and browser layout, gestures and transitions | PlayerCatalog |
| [PlayerSync](Sources/PlayerSync) | Bookmarks, progress, session ordering and CloudKit | None |

The app targets supply views, renderers and adapters that need application resources or platform types. Xcode tracks their synchronized folders in `nft-player.xcodeproj`. The collection browser, collections grid and native cards use folder-level target membership under `Features`.

All four apps use [PlayerMediaFileResolver](Sources/PlayerMedia/PlayerMediaFileResolver.swift) for downloadable web media. The iOS pager relies on its playback window for downloads, and Mac previews only check the cache.

[PlayerMediaPlayback](Sources/PlayerMedia/PlayerMediaPlayback.swift) chooses between local and remote media. A cached file can replace a pending fallback. Once remote playback starts, it continues until a failure or sustained stall. Switching sources preserves the last reported position. Each fallback has an ID so callbacks from earlier pages cannot change the selection.

On tvOS and visionOS, a refresh, stream error or two seconds of buffering can request a missing video. The player checks that playback is still stalled before and after verifying the local file. If the file disappears, the player can request it once more. Joining a pending download preserves that retry. A navigation failure allows one automatic retry of the wrapper after remote playback starts. A media error rules out that copy until the file changes.

[DownloadableMediaCache](Shared/Services/DownloadableMediaCache.swift) rechecks indexed files on disk before satisfying queued requests. The disk store tracks one generation per path across all cache keys. Cleanup waits for leases to end and removes only the generation that failed decoding. If that copy cannot be removed, the image request completes with no result. A corrupt cached image gets one replacement attempt.

[PlayerMediaPresentation](Sources/PlayerMedia/PlayerMediaPresentation.swift) checks the artwork after its HTML wrapper loads. Each document gets one check at a time. Replacing a document cancels the old check. Local images must load successfully before the player preloads a neighbor or resets the limit of one automatic recovery attempt for a missing animated image. HTML and video can retry on a later refresh.

[PlayerMediaHTML](Sources/PlayerMedia/PlayerMediaHTML.swift) generates the image, video and protected document wrappers. If local playback fails, images and videos can use the remote source. HTML artwork stays inside the protected document viewer.

External displays request missing files directly. They show a cached preview or a loading indicator while waiting for playback. A pause or brief buffering interruption during startup keeps the preview in place until the same video resumes and advances. If a download fails, the preview stays visible until WebKit decodes the remote image or the video starts advancing. Playing animations and videos continue uninterrupted when the cached copy arrives.

If a local video fails during playback, the external display tries the stream at the same position and skips the failed file until it changes. If neither source works, the display keeps the preview or shows “Artwork unavailable.”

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
scripts/test.sh swift --filter BookmarkPartitionSyncTests
scripts/test.sh swift --filter CollectionPlatformAvailabilityTests
scripts/test.sh macos
scripts/test.sh ios nft-player-iosTests/ArtBlocksExternalDisplayTests
scripts/test.sh visionos
scripts/test.sh artblocks
scripts/test.sh build macos
scripts/test.sh build-for-testing
scripts/test.sh exec xcrun simctl list devices available
```

With no arguments, the runner executes tooling, Swift package, macOS, visionOS and iOS tests. Pass Xcode test identifiers after the platform to focus on a target, class or method. Test runs fail if no cases run or if any requested Xcode identifier or Swift package filter matches no cases.

The normal Mac suite renders six representative projects. `artblocks` checks all 292 projects at five token positions including a revisit. It starts a fresh test process for each of six batches so WebKit can release resources between batches. The `build` command makes a Release build for the requested platform. `build-for-testing` compiles the iOS and visionOS simulator test bundles in Release without starting a simulator. Use it when changing package boundaries or test access. Builds use local signing inside the VM. Distribution signing and the project's normal signing settings stay separate.

Each job copies tracked files and nonignored edits, including new source files. Native test jobs and `exec` stage cached host fixtures separately. The guest validates them against the catalog and uses them only to fill missing or corrupt cache entries. The `tools`, `all` and `exec` jobs also copy the App Store screenshots for validation. The runner skips Git history, signing inputs and release artifacts. The guest has its own working copy and build caches. Test results are logged under `build/vm-results/`, and the VM shuts down at the end of the job.

## iCloud sync

The player keeps all collection positions in one local progress record. A page change updates that record and Continue Viewing before notifying observers once and scheduling sync for the changed records.

The player fetches viewing progress, Continue Viewing, and the bookmark root together on launch and activation. If a sync is still running when the app returns to the foreground, the player fetches fresh records after it finishes. It uploads changed records and retries conflicts after merging server values. When CloudKit rejects a batch for size, the player splits the rejected records into smaller requests.

While the app stays active, idle checks back off from one minute to five minutes. Applying a remote change resets the interval, even if the same batch contains invalid timestamps. Local changes sync after 1.5 seconds without further edits. New edits never postpone a scheduled retry. Signing out pauses polling until activation or an iCloud account change.

### Bookmark migration

[BookmarkMerge](Sources/PlayerSync/BookmarkMerge.swift) computes the local history, rejected versions, and upload plan from one snapshot. It resolves overlapping cloud copies before applying them to local edits. A future-dated value cannot replace a protected edit. After a partial read, an unseen version that was already plausible can still merge on retry unless a local edit succeeds. Rejections remain until a complete read covers the partition that could contain them.

Inline saves store bookmarks and their rejected versions in one defaults value so an interruption cannot mix two edits.

[BookmarkPartitions](Sources/PlayerSync/BookmarkPartitions.swift) keeps small histories in the original version 1 record. A history over 128 KiB, or a multi-entry record rejected for size, splits into 16 children using a stable hash of collection and token IDs. Only overflowing children split further. New bookmarks must fit the 512 KiB single-entry limit, including both IDs and room for a later deletion. The CloudKit record type, field names, and deletion history stay intact.

[PlayerICloudSync](Sources/PlayerSync/PlayerICloudSync.swift) applies the readable parent first. It checks child zero for interrupted splits, including under unchanged leaves. A reader adopts a split only after validating every child. During a first upload, retries keep the local snapshot until a server root exists. A writer reserves missing intermediate parents, uploads changed leaves, then publishes version 2 routing markers from the bottom up. A broken published branch stops bookmark sync until the entire snapshot is readable. CloudKit change tags allow reuse of unchanged records.

#### tvOS storage

[BookmarkStorage](Sources/PlayerSync/BookmarkStorage.swift) keeps bookmarks and rejected versions together. To respect [tvOS defaults limits](https://developer.apple.com/documentation/foundation/userdefaults/sizelimitexceedednotification), it compresses each value above 128 KiB. If either still exceeds that budget, it writes the full archive atomically before replacing legacy defaults with recent edits and their matching rejections. Local revisions distinguish interrupted saves from obsolete files. The archive fingerprint identifies stale recovery data. A complete inline copy must survive a restart before the archive can be retired.

Local recovery runs before the iCloud account check. If the archive disappears, the player restores the last validated snapshot from memory even while offline. After a cold start with a missing file, the player uses the recovery subset and checks for a restored archive before syncing or editing. Older unsynced changes outside that subset can be lost. An unreadable or corrupt file blocks bookmark edits and sync while leaving progress and Continue Viewing available.

**Compatibility** — Older clients skip migrated bookmark histories and keep their local edits until updated. Update all devices before relying on cross-device bookmark sync. Progress and Continue Viewing keep their existing formats.

## reference

- [Catalog and artwork](docs/catalog.md): metadata, compact manifests, imports, CDN assets, and test fixtures.
- [Releasing](docs/releasing.md): App Store metadata, validation, releases, and version bumps with asc 1.9.1 or later.
