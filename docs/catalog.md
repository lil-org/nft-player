# Catalog and artwork

## Catalog metadata

Collection metadata lives in `Suggested Items/items.json`, keyed by required, unique `internal_slug` values. Artist metadata lives in `Suggested Items/artists.json`. Both files are included directly in app resources. `Suggested Items/widget-eligible-collections.json` selects records for the generated `Suggested Items/widget-items.json` widget resource.

[CatalogCollection](../Sources/PlayerCatalog/CatalogCollection.swift) defines collection identity and metadata. A collection ID is its address followed by `abId` when present, otherwise `collectionId` when present. Both the ID and slug must be unique. Each collection's `artists` list and each artist's `collections` list must agree. The app displays artists in the collection's declared order. [CatalogScript](../Sources/PlayerCatalog/CatalogScript.swift) supplies the renderer, source file extension, URL, byte count and digest used by both playback and test fixture downloads.

Every published collection needs a playback source. A collection without a script must declare `tokenCount`. A generative-only collection must declare a renderer in `script.kind`. When a collection declares both a web script and `tokenCount`, the app, widget and metadata updater use downloadable media unless `generativeOnly` is true. A hash alone cannot make a row playable in download mode.

Renderers that need a JavaScript library and any `script.additionalLibraries` must use [library versions available to the player](../Sources/PlayerCatalog/CatalogJavaScriptLibrary.swift). Artist scripts, shared libraries and the Hypertype dependency share the same checks. The player and fixture tools resolve literal and percent-encoded `.` and `..` path segments before comparing pins or downloading files. Each resolved source URL must have a single SHA-256 digest, and identical digests must have the same byte count.

At runtime, [CatalogSnapshot](../Sources/PlayerCatalog/CatalogSnapshot.swift) keeps valid records in order and logs the file and field for rejected records. An invalid artist link is omitted without hiding the artist. The widget applies the same record-level recovery to its compact catalog. An unreadable file or malformed JSON document can still make that resource unavailable.

Collections marked with both `iosOnly` and `generativeOnly` are available on iOS and iPadOS. The macOS app also accepts these collections when `script.renderingProfile` is `artBlocks`. The Mac widget, tvOS, and visionOS retain the restriction. The app grid includes every collection available on the platform, including generative-only Solana and Tezos collections.

Downloadable media URLs concatenate the collection's `urlPrefix` and each token's `urlSuffix`; an empty or absent prefix allows full URLs in suffixes. Missing suffixes and URLs outside the asset policy are unsupported downloadable media. Media resolution uses the URL path extension first, then the first `ext` query parameter when the path has no extension, such as `1?ext=html`. Extension values are trimmed and lowercased; empty or unsupported values remain unclassified. Generative artwork and CDN previews use their separate rendering conventions.

The collection's `aspectRatio` supplies the default for browser layout and fitted playback. Ratios are positive-integer `[width, height]` pairs. Tokens inherit the default when their ratio column is absent or their entry is `null`. A token ratio can also exist without a collection default. If neither exists, the player uses its sizing fallback. `hasMid` defaults to `true` when absent or null; `false` uses original static images for the large browse tier.

Every manifest-backed collection requires generated catalog fields that support layout before a manifest loads:

- `manifestTokenCount` includes every source row. Apps and widgets check this count before saving or reusing a manifest. For downloadable collections, `tokenCount` counts only supported media.
- `hasUniformAspectRatio` is true only for a nonempty manifest whose effective token ratios all equal the normalized collection default. It is false when the default is missing or the manifest is empty.

The native ranged `card_nft_2` collection has no manifest and omits these generated fields. Collection destinations open before loading finishes. They show static placeholders only when catalog metadata guarantees a uniform ratio; otherwise the content area stays empty. Failed loads offer Retry, Back cancels the opening, and playback and saved-position restoration begin once the manifest is ready.

## Compact token manifests

Apps, widgets, and the metadata updater accept compact JSON version 2. Each file contains:

- `version: 2` and `count`.
- Exactly one ID representation: `firstId` for consecutive canonical nonnegative decimal strings ending at or below `Int64.max`, or an `ids` string array for other sequences.
- Optional `name`, `hash`, `urlSuffix`, `aspectRatio`, and `contractParameters` columns with exactly `count` entries. Missing values are `null`; entirely absent columns are omitted. Contract parameters are string-to-string objects.
- Optional sorted `excludedMediaIndices` identifying source rows to omit from the downloadable collection. Omission keeps all rows in that collection. Playback skips any remaining unsupported URLs without renumbering the rows.

Complete predictable URL suffix columns use `urlTemplate: {value, suffix}` instead. `value` is `id`, `index0`, or `index1`, followed by the literal `suffix`. Index templates use the source position before downloadable filtering. Templates are chosen only when they reconstruct every suffix exactly. For example:

```json
{"version":2,"count":10000,"firstId":"0","urlTemplate":{"value":"id","suffix":".png"}}
```

This describes IDs 0–9999 with matching PNG suffixes. Serialized files are deterministically minified with a trailing newline.

### Runtime access

Windows opening the same collection share a prepared copy of the compact manifest and its playable rows. Other collections can load independently. Playback sessions, browser snapshots and playback windows keep their prepared copy available while they need it. The app keeps the eight most recently used collections in memory and can reuse any others still held by a window. Reopening an evicted collection reads the on-disk manifest, including when offline. The ranged native collection needs no manifest.

Launch prewarming and browser thumbnails use the identity of each prepared copy to keep cache entries separate without keeping the copy alive. A thumbnail request made before the manifest is ready can retry once it loads. Media previews and Mac exports use the selected token’s original file, even if another copy of the collection has since loaded.

The player creates individual tokens on demand. [CollectionTokenIndex](../Sources/PlayerCatalog/CollectionTokens.swift) builds the ID index and aspect-ratio profile independently in the background, on first use. Concurrent readers share the work, even if one cancels. The results live with the prepared collection. Consecutive IDs use arithmetic lookup, and collections without ratio overrides use the default ratio directly.

Restoration and launch prewarming prefer a playable saved row. If they need an ID lookup, they use the first matching row. Widget links follow matching duplicates until they find a playable row. Downloads skip excluded rows while URL templates still use their original positions.

On iOS and macOS, sessions with a collection browser resolve the aspect-ratio profile before presentation. Browser snapshots carry that profile through scrolling, grid changes and widget handoff. If any included row lacks both an override and a default, the browser can sample nearby artwork instead. Prewarming, tvOS and visionOS skip browser profile preparation.

Each generated token carries a downloadable media descriptor, a native card type, or a web source. Every web generative manifest needs at least one nonblank token hash. Rows with missing or blank hashes are unavailable for playback. Native cards and downloadable artwork can omit hashes.

During background preparation, the app indexes rows with usable hashes or supported download URLs. It checks explicit suffixes with the collection’s URL prefix and the same media policy used for playback. Numeric templates under a directory share one check and one range. Templates that use arbitrary token IDs are checked per row. Download indices use the filtered collection order. Navigation and the Mac pager jump over gaps, while skipped rows still count toward the prefetch distance.

Native card manifests use decimal IDs starting at `"1"` in consecutive order. The browser uses each row's one-based position to load the card image. The app and widget reject manifests whose IDs disagree with those positions.

For generative artwork, the player captures the selected manifest row alongside the collection ID, token index and pinned script digest. Rendering uses that row’s hash and contract parameters even if the collection is later evicted or reopened. The resolver verifies the script pin before loading any code. A reference without a captured row also requires a matching token ID at the requested index in the catalog. Downloadable tokens build their fallback HTML only when a renderer requests it.

Collection preparation and playback share an immutable rendering plan for each verified script version. It selects the library references and their formats, startup calibration, and artist-specific hooks once. The plan retains no artist source, library bytes or token data. Each request still uses its own dependency cache and download policy. Scripts constructed from arbitrary strings get independent plans based on their actual source.

On Mac and iOS, [ArtBlocksCalibration](../Sources/PlayerMedia/ArtBlocksCalibration.swift) chooses the initial page zoom and evaluates canvas measurements. A visible canvas can move while the player measures its resolution, provided its bitmap size, displayed size and pixel density stay stable. The player can try up to two corrections. Each must increase the original canvas's bitmap size while keeping its displayed size stable, even when another layer now needs more pixels. If correction stops helping, the renderer restores the preferred zoom. Artwork with intentional sampling can appear without a resolution report.

[ArtBlocksRenderScale](../Services/ArtBlocksRenderScale.swift) keeps learned zooms separate by collection, token, display scale and viewport size. On iOS, artworks with a startup profile use [saved calibrations](../nft-player-ios/ArtBlocksStartupCalibration.swift) that also account for the profile revision, device idiom and OS version. Each renderer checks the document generation and viewport before applying a queued correction.

On iOS, a resize that interrupts startup invalidates the document’s calibration. Once the viewport settles, the player starts again from the prepared HTML using the normal calibration path. Artwork with a startup profile stays covered until it is ready. If it was already on screen and the original viewport returns, the player can reveal the same document immediately. External displays also check the viewport when they reappear.

For the pinned LeWitt Generator Generator script, macOS and the iOS simulator periodically drain the WebGL draw queue during setup. This prevents virtual GPUs from losing the context between tokens. The wrapper restores the original drawing methods after setup. Physical iOS devices use the original script without this wrapper.

[CollectionOpeningCoordinator](../Shared/Models/CollectionOpeningCoordinator.swift) prepares the selected collection, waits for pending viewing writes and reads the latest progress on every attempt. Retry keeps the selected collection or widget token. If another device updates progress during the download, playback resumes at the newer position. Shuffle prefers unfinished collections and starts at the beginning if the selected collection is now complete.

On all four platforms the coordinator reserves a timestamp before resolving the saved position and preparing browser dimensions. The first matching presentation saves the opening position and Continue Viewing together only if the stored progress still matches what the coordinator read. This protects page turns in other windows and sync updates that arrive during preparation. A widget opening saves its anchor under the same condition. The player and browser share one session, so reporting the same initial position during layout or showing the player again does not repeat the write.

If the final artwork is playable and visible on the first browser layout, the player can mark the saved visit complete once. It keeps the visit’s timestamp and skips the update if the opening was rejected or a newer visit took its place. After a clock correction, the store can use the previous timestamp to recognize the same visit.

On iOS and macOS, the pager accepts a browser selection before the player records it. The player saves the selected artwork once, including whether the browser showed the end of the collection. This works even when the artwork was already focused and another window's page turn prevented the automatic save. The browser remembers the selection so returning to the same view preserves any progress another window saved in the meantime. Scrolling, turning a page or restarting the collection also resumes ordinary progress updates.

Page changes and completion updates that arrive before presentation wait behind the opening write. If a backward clock correction invalidates the opening timestamp, the clock reserves the first corrected timestamp for the opening so later page turns keep their order. Back or a new selection discards all pending updates for an unseen player. If history is unreadable or the saved position cannot be restored, the player displays a fallback without recording it. This protects history even if it becomes readable before the player appears. Navigating to an artwork resumes normal saves.

On macOS, a new selection, including a widget link, cancels the old opening before bringing the window forward. If you hide the app or minimize the window while a collection loads, it stays hidden or minimized when loading finishes. Restoring the window confirms the opening only if the same player is still current. Closing the window discards any unconfirmed updates. In the collection browser, media and block explorer actions follow the focused artwork and are disabled when that row is unavailable.

[PlayerPlaybackConfiguration](../Shared/Models/PlayerPlaybackConfiguration.swift) binds one prepared collection to a start, resume or widget request. Shuffle selects the collection before this step. A manifest-backed collection needs its token data, while the ranged native collection can generate tokens directly. The configuration resolves the initial artwork before the player opens. A prewarmed token must match both the prepared collection and the resolved index. An unavailable initial token leaves the opening screen in place with Retry and saves no viewing history.

[PlayerPageOrder](../Sources/PlayerPlayback/PlayerPageOrder.swift) places the opening artwork at page zero. On a widget launch the inserted artwork occupies page zero, the saved anchor occupies page one, and the row before the anchor occupies page minus one. The inserted artwork also keeps its ordinary position in the collection. Navigation skips the inserted page when its catalog row falls outside the requested range. If the anchor lies outside that range, navigation jumps directly between the widget and the nearest eligible row. The pager and media cache use this same mapping, including after network changes.

[PlayerPlaybackSession](../Shared/Models/PlayerPlaybackSession.swift) resolves a page into a snapshot of the token, catalog index, navigation destinations, completion state and bookmark target. The session reuses its latest page for rendering, sizing and progress updates. Looking up an unavailable row preserves that page. A snapshot belongs to one session, even when two windows share an opening configuration. Switching from widget order to catalog order invalidates earlier snapshots. An unavailable page returns no token. Forward and Back skip unavailable rows while preserving each artwork’s original index and the collection count. At the last playable artwork, View Again restarts at the first playable artwork. If only one artwork can play, View Again resets zoom and restarts the artwork in place. Ordinary display updates and cancelled restarts preserve zoom.

On macOS and iOS, the collection browser requires a playable final row to record completion. Saving that row as the viewing position marks the collection complete even if its cell is only partly visible. With an earlier row in focus, the browser also records completion when the final cell is fully visible. If the cell is taller than the viewport, scrolling to the end with the cell’s bottom edge in view is enough.

Missing rows at the end remain unviewed in saved history even when View Again is available. A playable artwork can count while its thumbnail is still loading. On iOS, tapping an unavailable row leaves the browser focus and saved position unchanged.

The player reads a viewing position to display the page, preview a neighbor or show completion controls. These reads cannot advance the sync clock or accept a fallback after a failed restoration. A committed viewing event captures its timestamp before queued persistence. On iOS a cancelled swipe or browser transition leaves the last settled page in place.

When opening a widget token, the store reads saved progress and reserves one timestamp for the anchor and Continue Viewing together. The anchor is the saved artwork if available, otherwise the first playable artwork. If a saved position cannot be restored, returning directly from the widget to the browser shows the fallback without overwriting the saved position. Scrolling or selecting an artwork resumes progress updates. Presentation saves a resolved anchor only if the stored progress is still unchanged. Displaying or revisiting the inserted page never writes that snapshot again. Navigating to a real collection page records a fresh viewing event, even when the token also appears on the inserted page. View Again removes the inserted page when the restart commits. Cancelling a restart preserves the existing page order.

On macOS, collections with more than 1,000 logical pages keep up to 300 renderable neighbors on either side of the selected page. An inserted widget page has its own position even when its underlying token also appears in the window.

## Updating metadata

The [player-catalog](../Sources/PlayerCatalogTool) SwiftPM executable shares the app's manifest decoder, aspect ratios, media resolver and widget model. Keep manifests in a separate directory, named `<internal_slug>.json`. The VM puts the executable on the guest path. Check the bundled catalog, committed widget resources and cached manifests offline with

```sh
scripts/test.sh exec player-catalog validate --manifest-directory build/test-collection-manifests/CollectionManifests
scripts/test.sh exec player-catalog update --manifest-directory build/test-collection-manifests/CollectionManifests --check
```

For publication, use a checkout with `player-catalog` on the path and run the following commands from its root. Paths must be available in the environment running the tool. A VM job uses its own copy of the checkout and leaves the working Mac's files unchanged.

```sh
player-catalog update --manifest-directory /path/to/collections
player-catalog widgets
player-catalog validate --manifest-directory /path/to/collections
```

The updater defaults to `Suggested Items/items.json`. Use `--items-path` for another catalog and `--directory` with `widgets` or `validate` for another resource directory. The Node commands launch the executable through SwiftPM when a prebuilt binary is unavailable.

`update` can repair missing or stale generated fields in partial catalogs. The tools check JSON syntax even in unused custom fields. `validate` reads the complete collection and artist files, checks script descriptors and cross-references, and verifies the exact widget output against the eligibility list. Each widget selection needs a nonempty manifest and a supported preview configuration. Downloadable collections need a positive playable token count. Mid previews for downloads require standard thumbnail paths. A custom thumbnail base must point to a `thumbs` directory on the supported HTTPS CDN.

The shipping catalog must include both Tojiba CPU Corp and the default selected collection on iOS, macOS and visionOS. Running `validate` in the project root checks both. When validating a different directory, use `--shipping` to enforce both IDs even if they are absent from the source catalog. Custom catalogs can omit built-in collections, but those they include must remain eligible.

With `--manifest-directory`, validation checks local manifests for all web generative collections, manifest-backed native cards and widget selections. It checks JSON syntax, compact schema, row limits and the recorded count. The validator, updater and fixture tools all check web hashes and native card IDs. For widget selections, validation also verifies that the widget can construct a preview URL without fetching images. The full VM suite runs this check after preparing its fixtures.

Validation fails on diagnostics and never rewrites resources. It runs offline during `scripts/test.sh tools` and `scripts/test.sh build`. The separate manifest check compares metadata to the actual token files.

The catalog tool accepts up to 1,000,000 rows per manifest. It checks that limit before expanding ranges, preparing fixtures or generating widget resources. Use UTF-8 JSON without a byte order mark. The tool rejects trailing commas and duplicate keys, including distinct spellings that Swift treats as the same Unicode string. Rename colliding keys before importing so both parameter values survive. A collection's `urlPrefix` must be a string, null or absent.

The updater processes one manifest at a time and stages changed files on disk until every input passes validation. It checks that canonical encoding preserves ordered token values, keeps the original aspect-ratio pairs and recomputes media exclusions. It preserves `tokenCount` and rejects missing manifests, malformed data, or downloadable counts that differ from supported media records. Update an intentionally changed `tokenCount` before regenerating.

When generated metadata changes, the updater rewrites the whole catalog. Foundation may change the spelling of decimal numbers in custom fields, for example from `9.99` to `9.9900000000000002`. Use `--check` to detect stale metadata without rewriting the file.

Catalog, manifest and widget updates follow symlinks and replace ordinary files atomically. Files with multiple hard links are written in place so all linked paths see the update. An interruption during an in-place write can leave a partial file. Widget generation and checks reject a `widget-items.json` that points to either `items.json` or `widget-eligible-collections.json`.

Collections can share a manifest through symlinks or hard links when they require identical file contents. The updater writes that file once and computes each collection's metadata separately. If the required contents differ, both update and check report the conflicting slugs before publication. Give those collections separate manifest files.

The updater's `--check` mode writes nothing and detects stale metadata, exclusions, and noncanonical formatting. Widget generation needs only the catalog and eligibility list; its check detects missing or stale `widget-items.json`.

Convert row-based sources shaped like `{"items":[{"id":"1","urlSuffix":"1.png","name":"Artwork"}]}` before running the updater.

```sh
player-catalog import \
  --input-directory /path/to/imports \
  --output-directory /path/to/collections
```

The importer reads flat `.json` files and also accepts version 2 files, so mixed source directories are supported. It preserves token order, values, and any sorted `excludedMediaIndices`. Input and output directories must be separate. The importer validates every source and existing output before writing files. It skips identical outputs and rejects conflicting files and dangling output symlinks. Then run the metadata commands above to compute catalog fields and media exclusions for publication.

## CDN sources and caching

Artwork sources live at `https://cdn.lil.org/player/scripts/<internal_slug>.<extension>` and are not committed or included in app bundles. The catalog's `script` object contains renderer metadata plus `expectedByteCount` and `sha256` for web artwork. Extensions are `.html` for HTML, `.pde` for Processing, and `.js` otherwise. Native renderers have no source descriptor.

Publish immutable source URLs before updating pins. Use an absolute HTTPS `script.sourceURL` override on `cdn.lil.org` for a new version so existing app releases retain access to their pinned bytes. The app caches each downloaded version on disk without expiry. tvOS may purge its system cache.

Prewarming and rendering share verified artist scripts and libraries across tokens. Each dependency cache keeps up to 32 recently used versions in memory, with a 16 MiB budget for source bytes and formatted strings. A warm renderer can reuse its verified copy even if the disk file disappears. On a memory miss the player validates the file again and can download a missing or corrupt copy when downloads are allowed.

Token manifests live at `https://cdn.lil.org/player/collections/<internal_slug>.json`. The repository and the app and widget bundles exclude them. CDN collection paths are immutable once shipped. Apps and widgets download collections on demand and share validated files through the `group.org.lil.nft-folder` App Group. Files persist in Application Support without expiry or scheduled refresh. Concurrent requests share downloads, including across app and widget processes. tvOS uses its purgeable system cache. First use requires a network connection. Cached collections work offline.

Only missing or corrupt manifests need another download. A file can have the expected row count yet lack playable artwork. If that prevents opening a collection, Retry checks the in-memory and on-disk copies before downloading a replacement. A fresh start requires a playable first row. A resume or widget request can also use a manifest that supplies the saved position or requested widget artwork. When a check depends on the saved position, Retry waits for queued saves before reading progress, including after a download. A downloadable row qualifies only if its media type is supported and the downloader accepts the original URL. A failed repair leaves both caches intact. After the disk operation succeeds, the app reuses the collection and indexes that passed validation. It replaces only the failed copy in memory. Existing sessions keep their original data.

Remote artwork assets and redirects must use HTTPS on `cdn.lil.org`. Terraforms HTML at `https://tokens.mathcastles.xyz/terraforms/token-html/<numeric-token-id>?ext=html` is the sole external exception. Artwork HTML's Content Security Policy restricts remote dependencies to the CDN while supporting locally cached, inline, data, and blob content. Emoji render natively. Artist websites, block explorers, and other user-opened links are unaffected.

### Prefetching and offline playback

Collection grids load visible covers first and prefetch nearby rows from the platform's catalog. Previously cached covers stay available offline. A cover outside the visited rows may need a connection on first display. If connectivity returns while the iOS grid is offscreen, the grid checks missing covers when it reappears.

All four apps validate completed cover downloads before saving the original bytes on disk. Active readers share those bytes even if the disk write fails. Matching sizes share one decode. A visible grid cover can decode while a smaller thumbnail of the same asset is being prefetched. When the last reader cancels a queued size, the decoder drops that work.

The decoder respects orientation and retries with a slightly larger size if ImageIO rounds the short edge below the requested pixel count. When a SwiftUI cover changes size, it keeps the existing image visible and waits 100 ms for the size to settle before decoding a replacement. Cache hits and first loads skip this delay. The memory cache targets 64 MiB and 320 images. Disk reads return the decoded image directly, even when it exceeds the cache budget.

On iOS and macOS, native card pages on the same Metal device share a pipeline and a texture cache with a 64 MiB budget. Card faces and effects load independently. Replacing an asset invalidates its texture through a new generation ID. Small pointer and motion changes accumulate until they differ enough from the last drawn frame to trigger a redraw. If the latest frame fails, including a clear between cards, the renderer retries once immediately and allows the next motion sample to trigger another draw.

During playback the player adjusts lookahead using recent transfer speed, connection cost and paging speed. It uses the smallest budget until it confirms an unrestricted connection. Changes in connectivity or network cost update the active playback window even if the user stays on the same page. Each playback window can prefetch one to three additional videos. Reaching the video limit still allows nearby images to load in both directions. On tvOS and visionOS the player protects nearby files from its own eviction even when the download budget is smaller. The system can still purge cached files.

Overlapping prefetch windows reuse disk checks for neighboring files for up to ten seconds after a hit and one second after a miss. The current file always gets a fresh check. Downloads and removals invalidate cached checks. When a window discovers files on disk, one notification identifies the affected media keys and token indices.

When the current artwork needs a download, the player gives it the next available slot and lowers the priority of useful prefetches. If all four slots are busy, it can interrupt one low-priority transfer to make room. Requests with active consumers and files held by a player are protected.

The cache tracks image requests, file requests, leases, downloads and decodes together for each media key. The first user of a file protects it and its metadata from pruning. The last release ends that protection. A playback window can also protect files independently. Cancelling all downloads ends pending image requests but lets leased file requests finish. If decoding fails while a lease is active, cleanup waits for the last lease to end.

The player looks for the next playable artwork in the direction of travel within the current preload budget. It skips unavailable rows and follows widget page order. If that artwork is a video or HTML document, image preloading stops there. macOS previews and swipe transitions use the same budget without counting a preview as a page turn. The iOS external display uses the focused page’s neighbor and skips preloading when there is no window.

On iOS, View Again records a fresh viewing position even when the page stays the same. It also restarts the artwork on a connected display showing that session. Ordinary updates and cancelled restarts preserve playback.

The player can display the current artwork before reading the neighbor’s metadata. Local WebKit images must decode before the player starts the adjacent image preload. Neighbor changes update the preload in place. Local WebKit images use the same versioned URL for preloading and display. The version includes the cache generation, file size and modification time when available. A cache replacement at the same path gets a new generation even if the size and timestamp match. File access, zoom measurements and video playback use the original path.

On macOS, a remote fallback can keep loading while the player prepares a cached replacement. If that file disappears during preparation, the player keeps the remote page and retries the local request.

On tvOS and visionOS, the player holds a cache lease on the current animated image through loading and display. Other windows can still evict neighboring files. Each replacement document gets its own web view. The player checks for the image up to four times. Once WebKit reports that decoding is underway, the player makes up to three further checks for the result. On tvOS, video and inline document checks can continue for up to eight seconds. Replacing the document cancels any remaining checks.

Overlapping failure reports for the same page share one disk check. The player requests a missing file once. If the replacement disappears before WebKit loads the image, or the file is present but unreadable, the player falls back to the remote image. A successful image load or a new selection allows another recovery.

On all four platforms, nearby static images use previews targeting 1,572,864 pixels and up to 2,560 pixels on the long edge. The selected page shows an available preview while requesting the original. A separate foreground decoder can start immediately while a different image is being prefetched. Requests for the same file share work. If a preview is already decoding when its page becomes active, the player can display it as soon as it arrives and then upgrade to full resolution.

The iOS player and external display share one loading path. They show the widest decoded image available while requesting the original. If a preview is already visible, the standard thumbnail is read only from the local cache. Otherwise the player can download it. Sharper images replace the preview without resetting zoom.

On tvOS and visionOS, file eviction checks the active collection. The cache looks for files left over from interrupted deletions once in the background at startup. On iOS and macOS, disk pruning waits for that cleanup before measuring free space. Foreground lookups can continue during cleanup. Later evictions and disk prunes retry only the specific deletions that failed.

The collection browser prioritizes visible items nearest the focus, breaking ties in the direction of travel. It fills any remaining decode slots with nearby items, then prefetches additional files. Cached images stay protected from disk pruning without taking up download or decode slots.

On iOS, grids with three or more columns request images sized to the cell in display pixels, rounded up to a 32-pixel bucket. An available 260-pixel thumbnail can satisfy a 140-pixel request when switching from five columns to nine. During a transition to three columns, temporary cells need the standard thumbnail. Once the grid settles it can reuse the large image.

When a cell widens and the original file is no longer cached, a sharper thumbnail can replace the smaller image. The iOS and macOS browsers plan thumbnail requests off the main actor and cache up to 512 recent entries per browser, plus any visible entries still needed.

When connectivity returns, the player retries transport failures for media it still needs, including requests that fail after the connection changes. The current artwork can replace its thumbnail or web fallback with the recovered image. Navigating away cancels that replacement.

## Widgets

Widgets use the same manifests and retain source IDs for deep links and URL suffixes for media. They skip excluded downloads and web generative rows with missing or blank hashes, even if a preview URL is available. When several artworks share an ID, the widget preview and its link both use the first playable row for that ID. If a sampled preview repeats an earlier ID, the widget indexes the first playable row for each ID once and reuses that lookup for the rest of the refresh.

Widgets check cached and downloaded manifests against the catalog row count. Web generative collections need at least one nonblank hash. Downloadable collections need at least one nonexcluded row with a supported media type and an allowed original URL. If a cached manifest fails these checks, the next refresh requests a replacement and saves it only after validation. A missing preview alone does not trigger a manifest download.

Within the same widget process, overlapping refreshes for the same manifest and validation rules share one request, including its failure. Cancelling one refresh leaves the request running for the remaining readers.

The generated widget catalog includes identity, name, `manifestTokenCount`, media settings, availability flags, and the script kind. Only scripted collections that play downloads retain `tokenCount` in the widget catalog.

Widgets display mid WebP images, including static previews of video and animated artwork, or original static images when `hasMid` is `false`. Mid filenames preserve the original source stem, including zero padding. For web generative collections without token URL suffixes, widgets use `https://cdn.lil.org/player/<internal_slug>/mid/<zero-based-manifest-index>.webp`.

If an image cannot load, widgets retain an image cached under the current policy or show a black placeholder and retry after 30 minutes. Web generative collections use version 3 preview records so images cached before hash validation are ignored. Native and downloadable collections keep their existing version 2 records. Downloaded artwork is resized and cached locally as PNG. Widget choices and daily rotation follow platform availability rules. Each refresh resolves randomly sampled entries until it finds a supported image, without retaining arrays of token objects or image URLs. The shared manifest remains cached on disk.

## Test fixtures

iOS tests load [collection fixtures](../nft-player-iosTests/CollectionTokenFixtures.swift) on demand. Use `prepareCollectionFixture(_:)` with a slug or collection ID when a test needs catalog lookups. The test retains the prepared collection until teardown. Use `preparePlaybackFixture(_:)` when the selection can include the ranged native collection. For raw manifest checks, `CollectionTokenFixtures.tokens(collectionId:)` decodes one collection without installing it in the app cache.

The VM retains valid artwork and collection fixtures across jobs. Before native tests or `exec` commands, the guest can repair missing or invalid fixtures using validated copies from the host cache. To check the resulting files offline in the guest, use

```sh
scripts/test.sh exec node scripts/hydrate-artwork-test-sources.mjs --check
scripts/test.sh exec node scripts/hydrate-collection-test-manifests.mjs --check
```

The artwork hydrator verifies byte counts and SHA-256 pins. The collection hydrator and VM seeder verify canonical manifest formatting, token counts, aspect-ratio metadata and media exclusions using the same rules as the metadata updater. Both hydrators download only missing or invalid files, with at most four requests at a time. Their `--check` modes stay offline and leave fixture files unchanged.

Fixtures live in ignored `build/test-artwork-sources/ArtworkScripts/<sha256>.<extension>` and `build/test-collection-manifests/CollectionManifests/<internal_slug>.json` directories and are copied only into the test bundle. Rendering tests inject these files and never download sources or manifests. Swift package tests use generated fixtures and require neither cache.
