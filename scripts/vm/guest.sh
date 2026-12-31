#!/bin/bash
set -euo pipefail

[[ $(/usr/sbin/sysctl -n hw.model) == VirtualMac* && -n ${NFT_PLAYER_VM_ID:-} &&
   $(cat "$HOME/.nft-player/identity") == "$NFT_PLAYER_VM_ID" && $(stat -f %Su /dev/console) == "$(id -un)" ]] ||
    { echo 'The dedicated NFT Player VM desktop session is required.' >&2; exit 1; }

export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
work="$HOME/.nft-player"
cd "$work/source"
echo "NFT Player guest $(sw_vers -productVersion) · $(sysctl -n hw.model) · $(sysctl -n hw.ncpu) CPUs"
xcodebuild -version

prepare_xcode() {
    if ! xcrun --no-cache metal --version >/dev/null 2>&1; then
        echo "Installing the Metal toolchain in the guest…"
        xcodebuild -downloadComponent MetalToolchain
        xcrun --kill-cache
        for _ in {1..30}; do
            if xcrun --no-cache metal --version >/dev/null 2>&1; then return; fi
            sleep 1
        done
        xcrun metal --version
    fi
}

fixtures() {
    node scripts/vm/seed-fixtures.mjs --hydrate
}

seed_fixtures() {
    if [[ -d .vm-fixtures ]]; then node scripts/vm/seed-fixtures.mjs; fi
}

simulator() {
    xcrun simctl list devices available -j | node -e '
        const { devices } = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
        const prefix = "com.apple.CoreSimulator.SimRuntime." + process.argv[1] + "-";
        for (const [runtime, entries] of Object.entries(devices)) {
            if (!runtime.startsWith(prefix) || !(parseInt(runtime.slice(prefix.length), 10) >= 26)) continue;
            const device = entries.find(d => d.deviceTypeIdentifier?.includes(process.argv[2]));
            if (device) { console.log(device.udid); process.exit(0); }
        }
        throw Error("No available " + process.argv[1] + " simulator in this guest");
    ' "$@"
}

native() {
    prepare_xcode
    local platform=$1 action=$2 scheme destination id runtime device
    shift 2
    case "$platform" in
        macos) scheme=nft-player; destination=platform=macOS ;;
        ios) scheme=nft-player-ios; runtime=iOS; device=iPhone; destination="platform=iOS Simulator" ;;
        visionos) scheme=nft-player-vision; runtime=xrOS; device=Vision; destination="platform=visionOS Simulator" ;;
        tvos) scheme=nft-player-tvos; destination='generic/platform=tvOS Simulator' ;;
        *) echo "Unknown platform $platform" >&2; exit 2 ;;
    esac
    if [[ -n ${runtime:-} ]]; then
        if [[ "$action" == build-for-testing ]]; then
            destination="generic/$destination"
        else
            id=$(simulator "$runtime" "$device")
            destination="$destination,id=$id"
        fi
    fi
    local common=(-project nft-player.xcodeproj -scheme "$scheme" -destination "$destination"
        -derivedDataPath "$work/DerivedData/$scheme" CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual
        DEVELOPMENT_TEAM= PROVISIONING_PROFILE= PROVISIONING_PROFILE_SPECIFIER= CODE_SIGNING_ALLOWED=YES)
    if [[ "$platform" == macos ]]; then
        common+=(CODE_SIGN_ENTITLEMENTS= ENABLE_APP_SANDBOX=NO ENABLE_HARDENED_RUNTIME=NO REGISTER_APP_GROUPS=NO)
    fi
    local args=() bundle="$work/$scheme.xcresult"
    if [[ "$action" == test ]]; then
        if [[ -n ${id:-} ]]; then
            echo "Building $scheme before starting the simulator"
            xcodebuild build-for-testing "${common[@]}" -configuration Debug
            echo "Booting $platform simulator in the guest"
            xcrun simctl bootstatus "$id" -b
            action=test-without-building
        fi
        rm -rf "$bundle"
        args+=(-configuration Debug -parallel-testing-enabled NO -collect-test-diagnostics never -resultBundlePath "$bundle")
        for selector in "$@"; do args+=("-only-testing:$selector"); done
    else
        args+=(-configuration Release)
    fi
    echo "Running $scheme $action in the guest"
    local result=0
    xcodebuild "$action" "${common[@]}" "${args[@]}" || result=$?
    if [[ -n ${id:-} ]]; then xcrun simctl shutdown "$id" || true; fi
    if [[ $result -ne 0 ]]; then return "$result"; fi
    if [[ "$action" == test* ]]; then
        xcrun xcresulttool get test-results tests --path "$bundle" | swift scripts/vm/CheckTests.swift xcode "$@"
    fi
}

package_tests() {
    swift test --scratch-path "$work/swift-build" "$@" 2>&1 | tee "$work/swift.log"
    swift scripts/vm/CheckTests.swift swift "$@" < "$work/swift.log"
}

prepare_catalog() {
    swift build --scratch-path "$work/swift-build" -c release --product player-catalog || return 1
    export NFT_PLAYER_CATALOG="$work/swift-build/release/player-catalog"
    export PATH="$work/swift-build/release:$PATH"
}

tooling() {
    /usr/bin/python3 -B scripts/vm/test_runner.py
    node --test scripts/*.test.mjs
    player-catalog validate
}

suite=$1
shift
case "$suite" in
    all|tools|macos|ios|visionos|artblocks|build|build-for-testing) prepare_catalog ;;
esac
case "$suite" in
    setup)
        prepare_xcode
        node --version
        simulator iOS iPhone
        simulator xrOS Vision
        xcrun simctl list runtimes
        ;;
    all)
        tooling
        package_tests
        fixtures
        player-catalog validate --manifest-directory build/test-collection-manifests/CollectionManifests
        native macos test
        native visionos test
        native ios test
        ;;
    macos|ios|visionos) fixtures; native "$suite" test "$@" ;;
    artblocks)
        fixtures
        export TEST_RUNNER_MAC_ART_BLOCKS_ALL=1
        batches=6
        for ((batch=1; batch<=batches; batch++)); do
            export TEST_RUNNER_MAC_ART_BLOCKS_BATCH="$batch/$batches"
            echo "Running Art Blocks batch $batch/$batches in a fresh test process"
            native macos test nft-playerTests/MacArtBlocksRenderingTests
        done
        ;;
    tools) tooling ;;
    swift) package_tests "$@" ;;
    build)
        player-catalog validate
        native "${1:-macos}" build
        ;;
    build-for-testing)
        fixtures
        native ios build-for-testing
        native visionos build-for-testing
        ;;
    exec)
        prepare_catalog && seed_fixtures || echo "Warning: could not seed guest fixtures. Continuing with the existing cache." >&2
        exec "$@"
        ;;
    *) exit 2 ;;
esac
