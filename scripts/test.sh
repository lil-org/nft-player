#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/.." && pwd)"
derived_data_path="${TEST_DERIVED_DATA_PATH:-$repo_root/build/test-derived-data}"

cd "$repo_root"

echo "Checking token tooling and generated catalog resources..."
node --test "$repo_root/scripts/asc-store.test.mjs" "$repo_root/scripts/token-manifest.test.mjs" "$repo_root/scripts/import-token-manifests.test.mjs" "$repo_root/scripts/update-token-metadata.test.mjs" "$repo_root/scripts/generate-widget-resources.test.mjs" "$repo_root/scripts/hydrate-collection-test-manifests.test.mjs" "$repo_root/scripts/hydrate-artwork-test-sources.test.mjs"
node "$repo_root/scripts/generate-widget-resources.mjs" --check

echo "Running Swift package tests..."
swift test --package-path "$repo_root"

echo "Preparing pinned artwork sources for offline iOS rendering tests..."
node "$repo_root/scripts/hydrate-artwork-test-sources.mjs"
node "$repo_root/scripts/hydrate-collection-test-manifests.mjs"
node "$repo_root/scripts/update-token-metadata.mjs" --manifest-directory "$repo_root/build/test-collection-manifests/CollectionManifests" --check

if [[ -n "${IOS_TEST_DESTINATION:-}" ]]; then
  ios_test_destination="$IOS_TEST_DESTINATION"
else
  if ! iphone_udid="$(xcrun simctl list devices available -j | node -e '
    const { devices } = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
    for (const [runtime, simulators] of Object.entries(devices)) {
      const version = runtime.match(/\.iOS-(\d+)/);
      if (!version || Number(version[1]) < 26) continue;
      const iphone = simulators.find(device =>
        device.deviceTypeIdentifier?.includes(".iPhone-") &&
        (device.state === "Booted" || device.state === "Shutdown")
      );
      if (iphone) {
        console.log(iphone.udid);
        break;
      }
    }
  ')"; then
    echo "Could not list available simulators. Open Xcode and install an iOS Simulator runtime." >&2
    exit 1
  fi

  if [[ -z "$iphone_udid" ]]; then
    echo "No available iPhone simulator found. Install an iOS 26 or later simulator runtime in Xcode." >&2
    exit 1
  fi

  ios_test_destination="platform=iOS Simulator,id=$iphone_udid"
fi

echo "Running iOS tests on $ios_test_destination..."
xcodebuild test -quiet \
  -project "$repo_root/nft-player.xcodeproj" \
  -scheme nft-player-ios \
  -configuration Debug \
  -destination "$ios_test_destination" \
  -derivedDataPath "$derived_data_path"
