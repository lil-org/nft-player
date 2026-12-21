# nft-player

Requires iOS, iPadOS, macOS, visionOS, or tvOS 26.0 or later.

download on the [app store](https://player.lil.org)

![nft player on apple tv](https://github.com/user-attachments/assets/abe9fe36-fa9d-4a49-9567-c435d8da6c2a)

> [!IMPORTANT]  
> big thanks to [nouns](https://nouns.camp) for supporting nft player with a [garden round](https://prop.house/0x6c7f962819d04c5e95a1ca750e8f076c9735da2b/2) grant

## development

Builds and tests run in a dedicated headless macOS VM on Apple silicon. The host compiles a small Virtualization.framework launcher, starts the VM and transfers files. Project builds, app windows, simulators and test processes stay in the guest. Xcode tracks synchronized folders in `nft-player.xcodeproj`. Check platform-specific target membership when adding files. The Swift package lists its sources in `Package.swift`.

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
scripts/test.sh swift --filter CollectionPlatformAvailabilityTests
scripts/test.sh macos
scripts/test.sh ios nft-player-iosTests/ArtBlocksExternalDisplayTests
scripts/test.sh visionos
scripts/test.sh artblocks
scripts/test.sh build macos
scripts/test.sh exec xcrun simctl list devices available
```

With no arguments, the runner executes tooling, Swift package, macOS, visionOS and iOS tests. Pass Xcode test identifiers after the platform to focus on a target, class or method. Test runs fail if no cases run or if any requested Xcode identifier or Swift package filter matches no cases.

The normal Mac suite renders six representative projects. `artblocks` checks all 292 projects at five token positions including a revisit. It starts a fresh test process for each of six batches so WebKit can release resources between batches. The `build` command makes a Release build for the requested platform. Builds use local signing inside the VM. Distribution signing and the project's normal signing settings stay separate.

Each job copies tracked files and nonignored edits, including new source files. Native test jobs and `exec` stage cached host fixtures separately. The guest validates them against the catalog and uses them only to fill missing or corrupt cache entries. The `tools`, `all` and `exec` jobs also copy the App Store screenshots for validation. The runner skips Git history, signing inputs and release artifacts. The guest has its own working copy and build caches. Test results are logged under `build/vm-results/`, and the VM shuts down at the end of the job.

## iCloud sync

The player keeps all collection positions in one local progress record. A page change updates that record and Continue Viewing before notifying observers once and scheduling sync for the changed records.

The player fetches viewing progress, Continue Viewing, and bookmarks together on launch and activation. If a sync is still running when the app returns to the foreground, the player fetches fresh records after it finishes. The player uploads changed records together and retries conflicts after merging server values. When CloudKit rejects a batch for size, the player splits the rejected records into smaller requests. A record that exceeds the limit on its own stays pending while other records sync.

While the app stays active, idle checks back off from one minute to five minutes. Applying a remote change resets the interval, even if the same batch contains invalid timestamps. Local changes sync after 1.5 seconds without further edits. New edits never postpone a scheduled retry. Signing out pauses polling until activation or an iCloud account change.

## reference

- [Catalog and artwork](docs/catalog.md): metadata, compact manifests, imports, CDN assets, and test fixtures.
- [Releasing](docs/releasing.md): App Store metadata, validation, releases, and version bumps with asc 1.9.1 or later.
