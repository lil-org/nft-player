# Releasing

## Requirements and files

Use Xcode 27 or later for release builds. Install [asc](https://asccli.sh) **1.9.1 or later** and Node.js, then authenticate asc with App Store Connect. The helper checks the asc version before validation or release operations. No npm packages are required.

| Content | Location |
| --- | --- |
| App information | `app_store/metadata/<platform>/app-info` |
| Version metadata | `app_store/metadata/<platform>/version/<version>` |
| Screenshots | `app_store/screenshots/<platform>` |
| Release settings | `app_store/release/<platform>/settings.json` |
| Review details | `app_store/review/<platform>/details.json` |
| Workflows | `.asc/workflow.json` |

Platforms are `ios`, `macos`, `tvos`, and `visionos`. Release commands resolve the app from its bundle ID. All apps and widgets inherit `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` from the project settings in `nft-player.xcodeproj`.

Use `ASC_APP_ID`, `VERSION`, or `BUILD_NUMBER` only when an override is intentional. Use three numeric components for the version, such as `2.1.78`, and a positive integer for the build number, such as `318`.

## Validation and previews

The validation and release workflows run [catalog validation](catalog.md#updating-metadata) once before any store updates. The checks use the dedicated NFT Player VM. If you set `PROJECT` to an Xcode project in another checkout, validation uses that project's `scripts/test.sh` and `Suggested Items` directory. Inside the VM, the runner supplies the prebuilt `player-catalog` executable through `NFT_PLAYER_CATALOG`.

Shipping validation requires both built-in widget collections on all three widget platforms. It checks the preview settings and pinned library versions offline. The full VM test suite also checks preview selection against the local token manifests.

Run the following command to check the catalog, local metadata, screenshots, release settings and review details.

```sh
asc workflow run validate
```

Preview a release with:

```sh
DRY_RUN=1 scripts/asc-store.sh release all
```

Dry runs preview supported uploads, releases, and version bumps. Release previews may read App Store Connect state and require authentication. They pass `--dry-run` to asc upload commands and skip archives, submission, and local version changes.

## Release commands

```sh
asc workflow run release
asc workflow run release PLATFORMS:macos,tvos,visionos
asc workflow run release_ios
asc workflow run release_macos
asc workflow run release_tvos
asc workflow run release_visionos
```

A release validates local files, prepares the store version, updates metadata and settings, syncs screenshots, builds and uploads the app, then submits it for review. macOS uses a direct-upload export followed by `asc review submit --platform MAC_OS`.

If version creation returns an HTTP 5xx error or exceeds its deadline, the helper checks App Store Connect once. It continues only when exactly one version matches the app, platform, and version number in `PREPARE_FOR_SUBMISSION`. Otherwise it returns the original error without repeating the create request.

Keep screenshots under `app_store/screenshots/<platform>/<locale>/<display-type>/`. The helper includes nested PNGs and JPEGs and sorts them by filename. Give each file a unique name within its locale and display type. Use RGB PNGs without an alpha channel or JPEGs for new uploads.

Before uploading screenshots for a platform, the helper reads each locale once. A failed lookup or malformed response stops the upload. It skips each set whose files are all `COMPLETE` and match the local filenames, order, and checksums.

Preview changes with `DRY_RUN=1 scripts/asc-store.sh screenshots ios`. A live run replaces only the changed sets. If several sets changed, the helper previews each one before applying any of them. It passes `--confirm` for live replacements when supported, so App Store Connect can remove screenshots absent from the local set.

To upload only metadata or screenshots:

```sh
asc workflow run metadata
asc workflow run screenshots
```

The helper defaults `ASC_TIMEOUT` to `600s`. Override it explicitly when needed. If a submission request times out after App Store Connect accepts it, the helper checks the remote version state and continues when submission has already succeeded.

If `asc publish appstore` stops after uploading a build, check the version in App Store Connect before retrying. When asc reports a journal under `.asc/publish/journals/`, keep the exported IPA, resolve any submission errors, and run the `fix` command from the failed step in the repository root. It verifies completed steps and resumes with the same build.

Release settings are applied through asc commands. If the installed asc lacks `versions update --uses-idfa`, `usesIdfa: false` is skipped with a notice; `true` fails with an upgrade instruction. asc 1.9.1 does not expose this flag. The helper does not directly patch App Store Connect to apply it.

## Version bumps

Commit `project.xcproj` and the removal of `project.pbxproj` together before bumping. Keep the project file, `app_store/metadata`, and `app_store/release` clean. Each platform needs tracked metadata for the current version and a tracked `settings.json`. The helper checks all four platforms and previews each Git move before writing changes.

```sh
DRY_RUN=1 scripts/asc-store.sh bump
asc workflow run bump
```

The bump workflow increments the patch version and build number, renames the version metadata directories, updates release settings, then commits and pushes those files. Its dry run previews the new version without changing files or Git state. For an explicit version, run `scripts/asc-store.sh bump <version>`.

Run `scripts/asc-store.sh --help` for supported environment overrides and commands.
