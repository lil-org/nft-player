# nft-player

Requires iOS, iPadOS, macOS, visionOS, or tvOS 26.0 or later.

download on the [app store](https://player.lil.org)

![nft player on apple tv](https://github.com/user-attachments/assets/abe9fe36-fa9d-4a49-9567-c435d8da6c2a)

> [!IMPORTANT]  
> big thanks to [nouns](https://nouns.camp) for supporting nft player with a [garden round](https://prop.house/0x6c7f962819d04c5e95a1ca750e8f076c9735da2b/2) grant

## development

Open `nft-player.xcodeproj` in Xcode 27 or later. Xcode tracks files in synchronized folders. New files in `Shared` join all four apps by default. Check target membership for platform-specific files and widget code. The Swift package still lists its sources in `Package.swift`.

Install Node.js and an iOS 26 or later simulator runtime. Run the tooling, Swift package, and iOS tests from the repository root.

```sh
scripts/test.sh
```

The script verifies generated metadata, prepares artwork fixtures, and selects the first available iPhone simulator running iOS 26 or later. iOS tests run serially to avoid contention between WebKit renderers in simulator workers. Derived data defaults to the ignored `build/test-derived-data` directory. Override either setting when needed:

```sh
IOS_TEST_DESTINATION='platform=iOS Simulator,name=iPhone 18 Pro,OS=latest' \
TEST_DERIVED_DATA_PATH='build/custom-derived-data' \
scripts/test.sh
```

Before running iOS tests directly from Xcode, prepare their local fixtures:

```sh
node scripts/hydrate-artwork-test-sources.mjs
node scripts/hydrate-collection-test-manifests.mjs
```

Both hydrators support an offline `--check` mode. Rendering tests use the prepared fixtures; Swift package tests generate their own.

The macOS suite checks thumbnail handoff, WebKit retries, and Metal card presentation using local fixtures.

```sh
xcodebuild test -project nft-player.xcodeproj -scheme nft-player -destination 'platform=macOS'
```

The visionOS suite covers widget playback, the media cache, the media loader shared with tvOS, and the WebView dependency loader shared with macOS. The widget tests use an in-memory token manifest and isolated viewing progress. Run the suite with a visionOS simulator installed.

```sh
xcodebuild test -project nft-player.xcodeproj -scheme nft-player-vision \
  -destination 'platform=visionOS Simulator,name=Apple Vision Pro'
```

## iCloud sync

The player keeps all collection positions in one local progress record. A page change updates that record and Continue Viewing before notifying observers once and scheduling sync for the changed records.

The player fetches viewing progress, Continue Viewing, and bookmarks together on launch and activation. If a sync is still running when the app returns to the foreground, the player fetches fresh records after it finishes. The player uploads changed records together and retries conflicts after merging server values. When CloudKit rejects a batch for size, the player splits the rejected records into smaller requests. A record that exceeds the limit on its own stays pending while other records sync.

While the app stays active, idle checks back off from one minute to five minutes. Applying a remote change resets the interval, even if the same batch contains invalid timestamps. Local changes sync after 1.5 seconds without further edits. New edits never postpone a scheduled retry. Signing out pauses polling until activation or an iCloud account change.

## reference

- [Catalog and artwork](docs/catalog.md): metadata, compact manifests, imports, CDN assets, and test fixtures.
- [Releasing](docs/releasing.md): App Store metadata, validation, releases, and version bumps with asc 1.9.1 or later.
