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

The visionOS suite covers widget playback, the media cache, the media loader shared with tvOS, and the WebView dependency loader shared with macOS. The widget tests use an in-memory token manifest and isolated viewing progress. Run the suite with a visionOS simulator installed.

```sh
xcodebuild test -project nft-player.xcodeproj -scheme nft-player-vision \
  -destination 'platform=visionOS Simulator,name=Apple Vision Pro'
```

## reference

- [Catalog and artwork](docs/catalog.md): metadata, compact manifests, imports, CDN assets, and test fixtures.
- [Releasing](docs/releasing.md): App Store metadata, validation, releases, and version bumps with asc 1.9.1 or later.
