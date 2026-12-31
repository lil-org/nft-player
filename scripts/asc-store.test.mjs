import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

const repositoryRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

async function fixture(t, ascCases = "") {
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), "nft-release-test-"));
  t.after(() => fs.rm(directory, { recursive: true, force: true }));
  const log = path.join(directory, "calls.log");
  await fs.writeFile(log, "");
  await fs.writeFile(path.join(directory, "asc"), `#!/bin/bash
printf '%s\\n' "$*" >> "$ASC_TEST_LOG"
case "$*" in
  version) printf '%s\\n' "$ASC_TEST_VERSION" ;;
  'metadata validate --dir '*) ;;
  ${ascCases}
  *) exit 99 ;;
esac
`, { mode: 0o755 });
  return {
    log,
    run(version, command = "validate", overrides = {}) {
      return spawnSync("bash", ["scripts/asc-store.sh", command, "macos"], {
        cwd: repositoryRoot,
        encoding: "utf8",
        env: {
          ...process.env,
          VERSION: "",
          BUILD_NUMBER: "",
          ...overrides,
          PATH: `${directory}${path.delimiter}${process.env.PATH}`,
          ASC_TEST_LOG: log,
          ASC_TEST_VERSION: version,
        },
      });
    },
  };
}

test("version creation recovers from an ambiguous failure only for the exact draft", async t => {
  const { run, log } = await fixture(t, `
  'versions list '*)
    if grep -q '^versions create ' "$ASC_TEST_LOG"; then
      echo "$AFTER_CREATE"
      exit "$LOOKUP_STATUS"
    fi
    echo '{"data":[]}' ;;
  'versions create '*) echo "Error: versions create: $CREATE_ERROR" >&2; exit 60 ;;
  'apps info list '*) echo '{"data":[{"id":"info"}]}' ;;
  'metadata push '*) ;;
`);
  const { version } = JSON.parse(await fs.readFile(path.join(repositoryRoot, "app_store/release/macos/settings.json")));
  const draft = { id: "draft", attributes: { platform: "MAC_OS", versionString: version, appVersionState: "PREPARE_FOR_SUBMISSION" } };
  const serverError = "App Store Connect internal server error (status 500)";
  async function check(data, expectedStatus, error = serverError, lookupStatus = 0) {
    await fs.writeFile(log, "");
    const result = run("7.21.3", "metadata", {
      ASC_APP_ID: "123", DRY_RUN: "0", CREATE_ERROR: error,
      AFTER_CREATE: JSON.stringify({ data }), LOOKUP_STATUS: String(lookupStatus),
    });
    const calls = await fs.readFile(log, "utf8");
    assert.equal(result.status, expectedStatus, result.stderr);
    assert.equal(calls.match(/^versions create /gm)?.length, 1);
    assert.equal(calls.includes("metadata push "), expectedStatus === 0);
    if (expectedStatus === 0) {
      assert.match(result.stderr, /confirmed macos .* draft/);
    } else {
      assert.ok(result.stderr.includes(error), result.stderr);
    }
    return calls;
  }

  await check([draft], 0);
  await check([draft], 0, "context deadline exceeded");
  await check([], 60);
  await check([draft, draft], 60);
  await check([draft], 60, serverError, 1);
  for (const mismatch of [{ platform: "IOS" }, { versionString: "0.0.1" }, { appVersionState: "IN_REVIEW" }]) {
    await check([{ ...draft, attributes: { ...draft.attributes, ...mismatch } }], 60);
  }
  const rejected = await check([draft], 60, "invalid request (status 400)");
  assert.doesNotMatch(rejected, /versions create .*\nversions list /);
});

test("repository screenshots are present and valid for every platform", async () => {
  for (const platform of ["ios", "macos", "tvos", "visionos"]) {
    await fs.access(path.join(repositoryRoot, "app_store/screenshots", platform));
    execFileSync(process.execPath, ["scripts/asc-screenshots.mjs", "validate", platform], { cwd: repositoryRoot });
  }
});

test("release validation accepts the supported asc baseline and newer versions", async (t) => {
  const { run, log } = await fixture(t);
  for (const version of ["1.9.1 (commit: unknown, date: unknown)", "1.10.0", "2.0.0"]) {
    const result = run(version);
    assert.equal(result.status, 0, result.stderr);
  }
  const calls = (await fs.readFile(log, "utf8")).trim().split("\n");
  assert.deepEqual(calls, Array.from({ length: 3 }, () => [
    "version", "metadata validate --dir app_store/metadata/macos",
  ]).flat());
});

test("catalog checks follow the selected project and fail before any store operation", async (t) => {
  const { run, log } = await fixture(t);
  const directory = path.dirname(log);
  const checkout = path.join(directory, "other checkout");
  const project = path.join(checkout, "Player.xcodeproj");
  const alias = path.join(directory, "Linked Project.xcodeproj");
  await fs.mkdir(project, { recursive: true });
  await fs.writeFile(path.join(project, "project.xcproj"), projectSource);
  await fs.symlink(project, alias);
  await fs.mkdir(path.join(checkout, "scripts"));
  const validator = path.join(directory, "player-catalog");
  await fs.writeFile(validator, `#!/bin/bash
printf 'catalog <%s> <%s> <%s> <%s>\\n' "$@" >> "$ASC_TEST_LOG"
exit 42
`, { mode: 0o755 });
  await fs.writeFile(path.join(checkout, "scripts/test.sh"), `#!/bin/bash
printf 'runner %s\\n' "$*" >> "$ASC_TEST_LOG"
exit 43
`, { mode: 0o755 });

  const overrides = { PROJECT: alias, NFT_PLAYER_CATALOG: validator };
  for (const command of ["validate", "release"]) {
    const guest = run("1.9.1", command, overrides);
    assert.equal(guest.status, 42, guest.stderr);
    const host = run("1.9.1", command, { ...overrides, NFT_PLAYER_VM_ID: "" });
    assert.equal(host.status, 43, host.stderr);
  }
  const catalog = path.join(await fs.realpath(checkout), "Suggested Items");
  assert.equal(await fs.readFile(log, "utf8"),
    `version\ncatalog <validate> <--shipping> <--directory> <${catalog}>\nversion\nrunner exec player-catalog validate\n`.repeat(2));

  const missingTool = run("1.9.1", "release", { ...overrides, NFT_PLAYER_CATALOG: "" });
  assert.equal(missingTool.status, 1);
  assert.match(missingTool.stderr, /Catalog validation requires/u);
});

test("release commands reject old or unrecognized asc versions before other operations", async (t) => {
  const { run, log } = await fixture(t);
  const versions = ["1.9.0", "1.8.99", "0.99.99", "1.9.1-rc.1", "unknown"];
  for (const version of versions) {
    const result = run(version, "release");
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /asc 1\.9\.1 or later is required/);
  }
  assert.equal(await fs.readFile(log, "utf8"), "version\n".repeat(versions.length));
});

const invalidOverrides = [
  [{ VERSION: "2.1" }, /Invalid marketing version/],
  [{ VERSION: "2.1.4-beta" }, /Invalid marketing version/],
  [{ BUILD_NUMBER: "0" }, /Invalid build number/],
  [{ BUILD_NUMBER: "43.1" }, /Invalid build number/],
];

test("release rejects invalid overrides before calling asc", async t => {
  const { run, log } = await fixture(t);
  for (const [overrides, diagnostic] of invalidOverrides) {
    const result = run("1.9.1", "release", overrides);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, diagnostic);
  }
  assert.equal(await fs.readFile(log, "utf8"), "");
});

const projectSource = `{
  "targets": [
    {
      "product-type": "application",
      "build-settings": {
        "MARKETING_VERSION": "2.1.3",
        "CURRENT_PROJECT_VERSION": "42",
        "PRODUCT_BUNDLE_IDENTIFIER": "org.example.app",
      },
    }, {
      "product-type": "app-extension",
      "build-settings": {
        "MARKETING_VERSION[config=Release]": "2.1.3",
        "CURRENT_PROJECT_VERSION": "42",
        "PRODUCT_BUNDLE_IDENTIFIER": "org.example.app.widget",
      },
    },
  ],
  "build-settings": { "PRODUCT_BUNDLE_IDENTIFIER": "org.example.default", "OTHER_SETTING": "2.1.3" },
}
`;

async function projectFixture(t, source = projectSource) {
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), "nft-project-test-"));
  t.after(() => fs.rm(directory, { recursive: true, force: true }));
  const project = path.join(directory, "Test.xcodeproj");
  await fs.mkdir(project);
  const file = path.join(project, "project.xcproj");
  await fs.writeFile(file, source);
  return {
    directory, project, file,
    run(...args) {
      return spawnSync(process.execPath, ["scripts/asc-project.mjs", file, ...args], {
        cwd: repositoryRoot, encoding: "utf8", env: { ...process.env, PATH: "" },
      });
    },
  };
}

test("release settings read Xcode's project format and resolve only app bundle IDs", async t => {
  const { project, run } = await projectFixture(t);
  const result = spawnSync("bash", ["scripts/asc-store.sh", "version"], {
    cwd: repositoryRoot, encoding: "utf8", env: { ...process.env, PROJECT: project, VERSION: "", BUILD_NUMBER: "" },
  });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.stdout, "2.1.3 (42)\n");
  const bundleID = run("PRODUCT_BUNDLE_IDENTIFIER");
  assert.equal(bundleID.status, 0, bundleID.stderr);
  assert.equal(bundleID.stdout, "org.example.app");
});

test("version updates preserve Xcode formatting and unrelated settings", async t => {
  const { file, run } = await projectFixture(t);
  const result = run("set-versions", "2.1.4", "43");
  assert.equal(result.status, 0, result.stderr);
  const expected = projectSource.replaceAll('"2.1.3",', '"2.1.4",').replaceAll('"42",', '"43",');
  assert.equal(await fs.readFile(file, "utf8"), expected);
});

test("project reads and bumps handle unquoted keys and preserve quotes and comments without plutil", async t => {
  const source = (version, build) => String.raw`{
    targets: [{
      "product-type": "application",
      "build-settings": {
        // "MARKETING_VERSION": "1.2.0",
        MARKETING_VERSION /* active */ : '${version}',
        /* Disabled:
           "CURRENT_PROJECT_VERSION": "10",
        */
        'CURRENT_PROJECT_VERSION[config=Release]': /* active */ "${build}", // trailing comma
        "URL": 'https://example.com/a/*b*/c',
        "LABEL": 'Xcode\'s "Release" build',
        "TEXT": "Keep \"MARKETING_VERSION\": \"2.1.3\" and ,} here",
      },
    }, /* end of targets */ ],
  }`;
  const { file, run } = await projectFixture(t, source("2.1.3", "42"));
  const read = run("MARKETING_VERSION");
  assert.equal(read.status, 0, read.stderr);
  assert.equal(read.stdout, "2.1.3");
  const bump = run("set-versions", "2.1.100", "103");
  assert.equal(bump.status, 0, bump.stderr);
  assert.equal(await fs.readFile(file, "utf8"), source("2.1.100", "103"));
});

async function gitFixture(t, source) {
  const { directory, project, file } = await projectFixture(t, source);
  const env = {
    PATH: process.env.PATH, HOME: directory, PROJECT: project,
    GIT_CONFIG_NOSYSTEM: "1", GIT_CONFIG_GLOBAL: "/dev/null", GIT_ALLOW_PROTOCOL: "file",
  };
  const git = (...args) => execFileSync("git", args, { cwd: directory, env, encoding: "utf8" });
  const script = path.join(repositoryRoot, "scripts/asc-store.sh");
  const bump = (args = [], overrides = {}) => spawnSync("bash", [script, "bump", ...args], {
    cwd: directory, env: { ...env, ...overrides }, encoding: "utf8",
  });
  git("init", "--quiet");
  git("config", "user.name", "Release Test");
  git("config", "user.email", "release@example.com");
  return { directory, project, file, git, bump };
}

test("version bumps reject an incomplete project migration before changing files", async t => {
  const { project, file, git, bump } = await gitFixture(t);
  const legacy = path.join(project, "project.pbxproj");
  await fs.writeFile(legacy, "old project");
  git("add", legacy);
  git("commit", "-qm", "Original project");
  await fs.unlink(legacy);

  const untracked = bump();
  assert.notEqual(untracked.status, 0);
  assert.match(untracked.stderr, /project\.xcproj is not tracked/);

  git("add", file);
  const staged = bump();
  assert.notEqual(staged.status, 0);
  assert.match(staged.stderr, /have staged changes/);

  git("commit", "-qm", "Add only the new project file");
  git("add", "-u");
  const incomplete = bump();
  assert.notEqual(incomplete.status, 0);
  assert.match(incomplete.stderr, /project\.pbxproj/);
  assert.equal(await fs.readFile(file, "utf8"), projectSource);

  git("commit", "-qm", "Finish the migration");
  await fs.writeFile(legacy, "local copy");
  assert.match(bump().stderr, /project\.pbxproj/);
  await fs.unlink(legacy);
  const clean = bump();
  assert.match(clean.stderr, /Missing metadata directory/);
});

function projectWithSharedVersions(version, build) {
  return JSON.stringify({
    targets: [{ "product-type": "application" }, { "product-type": "app-extension" }],
    "build-settings": { MARKETING_VERSION: version, CURRENT_PROJECT_VERSION: build },
  }, null, 2);
}

const platforms = ["ios", "macos", "tvos", "visionos"];
const releaseSettings = { version: "2.1.3", copyright: "Test", primaryCategory: "UTILITIES", usesIdfa: false };

async function bumpFixture(t) {
  const { directory, file, git, bump } = await gitFixture(t, projectWithSharedVersions("2.1.3", "42"));
  for (const platform of platforms) {
    const metadata = path.join(directory, "app_store/metadata", platform, "version/2.1.3");
    const release = path.join(directory, "app_store/release", platform);
    await fs.mkdir(metadata, { recursive: true });
    await fs.mkdir(release, { recursive: true });
    await fs.writeFile(path.join(metadata, "en-US.json"), "{}");
    await fs.writeFile(path.join(release, "settings.json"), JSON.stringify(releaseSettings));
  }
  await fs.writeFile(path.join(directory, ".gitignore"), ".DS_Store\n");
  git("add", ".");
  git("commit", "-qm", "Release files");

  function assertRejected(diagnostic, args, overrides) {
    const status = () => git("status", "--porcelain=v2", "--branch", "--untracked-files=all");
    const before = status();
    const result = bump(args, overrides);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, diagnostic);
    assert.equal(status(), before);
  }
  return { directory, file, git, bump, assertRejected };
}

test("version bumps reject untracked files under metadata or release", async t => {
  const { directory, assertRejected } = await bumpFixture(t);
  for (const folder of ["metadata/ios/version/2.1.3", "release/tvos"]) {
    const local = path.join(directory, "app_store", folder, "local.json");
    await fs.writeFile(local, "local changes");
    assertRejected(/Untracked files/);
    assert.equal(await fs.readFile(local, "utf8"), "local changes");
    await fs.unlink(local);
  }
});

test("version bumps reject empty or ignored-only metadata before moving any platform", async t => {
  const { directory, git, assertRejected } = await bumpFixture(t);
  const metadata = path.join(directory, "app_store/metadata/visionos/version/2.1.3");
  await fs.unlink(path.join(metadata, "en-US.json"));
  git("commit", "-qam", "Remove visionOS metadata");
  const diagnostic = /No tracked files in metadata directory: .*visionos/;
  assertRejected(diagnostic);
  const ignored = path.join(metadata, ".DS_Store");
  await fs.writeFile(ignored, "local");
  assertRejected(diagnostic);
  assert.equal(await fs.readFile(ignored, "utf8"), "local");
});

test("version bumps validate all release settings before changing any files", async t => {
  const { directory, git, assertRejected } = await bumpFixture(t);
  const settings = path.join(directory, "app_store/release/visionos/settings.json");
  await fs.writeFile(settings, "{");
  git("commit", "-qam", "Malformed JSON");
  assertRejected(/Invalid JSON in app_store\/release\/visionos\/settings\.json/);
  await fs.writeFile(settings, JSON.stringify({ ...releaseSettings, usesIdfa: "false" }));
  git("commit", "-qam", "Invalid schema");
  assertRejected(/usesIdfa .* must be a boolean/);
  await fs.writeFile(settings, JSON.stringify({ ...releaseSettings, version: "2.1.2" }));
  git("commit", "-qam", "Stale settings");
  assertRejected(/Release settings version mismatch/);
  await fs.unlink(settings);
  git("commit", "-qam", "Missing settings");
  assertRejected(/Missing release settings for visionos/);
  await fs.appendFile(path.join(directory, ".git/info/exclude"), "/app_store/release/visionos/settings.json\n");
  await fs.writeFile(settings, JSON.stringify(releaseSettings));
  assertRejected(/visionos\/settings\.json is not tracked by Git/);
  assert.equal(await fs.readFile(settings, "utf8"), JSON.stringify(releaseSettings));
});

test("a build-only bump checks metadata and leaves release files untouched", async t => {
  const { file, git, bump, assertRejected } = await bumpFixture(t);
  git("config", "remote.origin.url", ".");
  git("config", "remote.origin.push", "HEAD:refs/heads/pushed");
  const result = bump(["2.1.3"], { BUILD_NUMBER: "50" });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(await fs.readFile(file, "utf8"), projectWithSharedVersions("2.1.3", "50"));
  assert.equal(git("diff", "--name-only", "HEAD~", "HEAD", "--", "app_store"), "");
  git("rm", "-qr", "app_store/metadata/ios");
  git("commit", "-qm", "Missing metadata");
  assertRejected(/Missing metadata directory for ios/, ["2.1.3"]);
});

test("version bumps reject invalid arguments and overrides before changing files", async t => {
  const { assertRejected } = await bumpFixture(t);
  assertRejected(/Usage: scripts\/asc-store.sh bump/, ["2.1.4", "extra"]);
  assertRejected(/Invalid marketing version/, [""]);
  assertRejected(/Invalid marketing version/, ["2.1.4/extra"]);
  assertRejected(/Invalid build number/, [], { BUILD_NUMBER: "abc", DRY_RUN: "1" });
  for (const [overrides, diagnostic] of invalidOverrides) {
    assertRejected(diagnostic, [], overrides);
  }
});

test("version bumps update project-level settings and all platforms while allowing ignored files", async t => {
  const { directory, file, git, bump } = await bumpFixture(t);
  git("config", "remote.origin.url", ".");
  git("config", "remote.origin.push", "HEAD:refs/heads/pushed");
  await fs.writeFile(path.join(directory, "app_store/release/.DS_Store"), "");
  const result = bump();
  assert.equal(result.status, 0, result.stderr);
  assert.equal(git("rev-parse", "pushed"), git("rev-parse", "HEAD"));
  assert.equal(git("status", "--porcelain"), "");
  assert.equal(await fs.readFile(file, "utf8"), projectWithSharedVersions("2.1.4", "43"));
  for (const platform of platforms) {
    const metadata = path.join(directory, "app_store/metadata", platform, "version");
    assert.deepEqual(await fs.readdir(metadata), ["2.1.4"]);
    const settings = path.join(directory, "app_store/release", platform, "settings.json");
    assert.deepEqual(JSON.parse(await fs.readFile(settings, "utf8")), { ...releaseSettings, version: "2.1.4" });
  }
});

test("mismatched versions across targets or configurations block changes", async t => {
  const source = projectSource.replace('"2.1.3"', '"2.1.2"');
  const { file, run } = await projectFixture(t, source);
  const result = run("set-versions", "2.1.4", "43");
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /MARKETING_VERSION has inconsistent values/);
  assert.equal(await fs.readFile(file, "utf8"), source);
});

test("each application without its own bundle ID inherits the project default", async t => {
  const source = projectSource.replace('"PRODUCT_BUNDLE_IDENTIFIER": "org.example.app",', "");
  const { run, file } = await projectFixture(t, source);
  const inherited = run("PRODUCT_BUNDLE_IDENTIFIER");
  assert.equal(inherited.status, 0, inherited.stderr);
  assert.equal(inherited.stdout, "org.example.default");
  await fs.writeFile(file, projectSource.replace("org.example.app", "$(inherited)"));
  assert.equal(run("PRODUCT_BUNDLE_IDENTIFIER").stdout, "org.example.default");
  await fs.writeFile(file, source.replace("app-extension", "application"));
  const mixed = run("PRODUCT_BUNDLE_IDENTIFIER");
  assert.notEqual(mixed.status, 0);
  assert.match(mixed.stderr, /PRODUCT_BUNDLE_IDENTIFIER has inconsistent values/);
});

test("release settings reject distinct app bundle IDs", async t => {
  const { run } = await projectFixture(t, projectSource.replace("app-extension", "application"));
  const result = run("PRODUCT_BUNDLE_IDENTIFIER");
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /PRODUCT_BUNDLE_IDENTIFIER has inconsistent values/);
});

test("screenshots replace only changed sets after checking every locale", async t => {
  const { log } = await fixture(t, `
  'versions list '*) echo '{"data":[{"id":"draft","attributes":{"versionString":"2.1.3","platform":"IOS","appVersionState":"PREPARE_FOR_SUBMISSION"}}]}' ;;
  'screenshots list '*)
    case "$*" in
      *'--locale en-GB'*) echo "$BRITISH" ;;
      *'--locale fr-FR'*) echo "$FRENCH"; exit "$LIST_STATUS" ;;
      *) exit 98 ;;
    esac ;;
  'screenshots upload --help') echo "$UPLOAD_HELP" ;;
  'screenshots upload '*)
    if [[ "$*" == *'--locale fr-FR'* && "$*" == *'--dry-run'* ]]; then
      exit "$FRENCH_PREVIEW_STATUS"
    fi
    if [[ "$NESTED" == 1 ]]; then
      while [[ $# -gt 0 && "$1" != --path ]]; do shift; done
      cd "$2" && [[ "$(echo *.png)" == "01.png 02.png 03.png" ]] || exit 97
    fi ;;
`);
  const directory = path.dirname(log);
  const release = path.join(directory, "app_store/release/ios");
  await fs.mkdir(release, { recursive: true });
  await fs.writeFile(path.join(release, "settings.json"), JSON.stringify(releaseSettings));

  const root = "app_store/screenshots/ios";
  const phone = "APP_IPHONE_67";
  const tablet = "APP_IPAD_PRO_3GEN_129";
  const sets = [];
  for (const screenshotDisplayType of [phone, tablet]) {
    const folder = path.join(directory, root, "en-GB", screenshotDisplayType);
    await fs.mkdir(folder, { recursive: true });
    const screenshots = [];
    for (const fileName of ["01.png", "02.png"]) {
      await fs.writeFile(path.join(folder, fileName), fileName);
      const sourceFileChecksum = createHash("md5").update(fileName).digest("hex");
      screenshots.push({ attributes: { fileName, sourceFileChecksum, assetDeliveryState: { state: "COMPLETE" } } });
    }
    sets.push({ set: { attributes: { screenshotDisplayType } }, screenshots });
  }
  await fs.cp(path.join(directory, root, "en-GB"), path.join(directory, root, "fr-FR"), { recursive: true });
  const french = JSON.stringify({ locale: "fr-FR", sets });

  async function runScreenshots({ live = false, status = 0, ...overrides } = {}) {
    await fs.writeFile(log, "");
    const result = spawnSync("bash", [path.join(repositoryRoot, "scripts/asc-store.sh"), "screenshots", "ios"], {
      cwd: directory, encoding: "utf8",
      env: {
        PATH: `${directory}${path.delimiter}${process.env.PATH}`, ASC_APP_ID: "123", DRY_RUN: live ? "0" : "1",
        ASC_TEST_LOG: log, ASC_TEST_VERSION: "7.21.3", VERSION: releaseSettings.version, BUILD_NUMBER: "42",
        BRITISH: JSON.stringify({ locale: "en-GB", sets }), FRENCH: french, LIST_STATUS: "0",
        UPLOAD_HELP: "--confirm Confirm deletions", FRENCH_PREVIEW_STATUS: "0", ...overrides,
      },
    });
    assert.equal(result.status, status, result.stderr);
    const calls = (await fs.readFile(log, "utf8")).trim().split("\n");
    return { calls, stderr: result.stderr };
  }

  async function checkUploads(device, options = {}) {
    const { calls } = await runScreenshots(options);
    const lists = calls.filter(call => call.startsWith("screenshots list "));
    assert.deepEqual(lists.map(call => call.match(/--locale (\S+)/)[1]).sort(), ["en-GB", "fr-FR"]);
    for (const call of lists) {
      for (const flag of ["--app 123", `--version ${releaseSettings.version}`, "--platform IOS", "--output json"]) {
        assert.ok(call.includes(flag), call);
      }
    }
    const uploads = calls.filter(call => call.startsWith("screenshots upload ") && !call.includes("--help"));
    assert.equal(uploads.length, device ? 1 : 0, uploads.join("\n"));
    if (!device) return;
    const [call] = uploads;
    assert.ok(call.includes(`--device-type ${device}`));
    assert.match(call, /--locale en-GB\b/);
    if (options.NESTED) {
      const staged = call.match(/--path (.+?) --replace/)[1];
      await assert.rejects(fs.stat(staged), { code: "ENOENT" });
    } else {
      assert.ok(call.includes(`--path ${root}/en-GB/${device}`));
    }
    assert.match(call, /--replace\b/);
    assert.equal(call.includes("--dry-run"), !options.live);
    assert.equal(call.includes("--confirm"), Boolean(options.live && !options.UPLOAD_HELP));
  }

  await checkUploads();
  await checkUploads(phone, { BRITISH: JSON.stringify({ locale: "en-GB", sets: [sets[1]] }) });
  sets[0].screenshots.reverse();
  await checkUploads(phone);
  sets[0].screenshots.reverse();
  const asset = sets[1].screenshots[0].attributes;
  asset.assetDeliveryState.state = "FAILED";
  await checkUploads(tablet);
  asset.assetDeliveryState.state = "COMPLETE";
  const checksum = asset.sourceFileChecksum;
  asset.sourceFileChecksum = "0".repeat(32);
  await checkUploads(tablet, { live: true });
  await checkUploads(tablet, { live: true, ASC_TEST_VERSION: "1.9.1", UPLOAD_HELP: "--replace" });
  await checkUploads(null, { live: true, status: 60, LIST_STATUS: "60" });
  for (const invalid of ["{", "{}", french.replace("fr-FR", "de-DE"), french.replace(checksum, "invalid")]) {
    await checkUploads(null, { live: true, status: 1, FRENCH: invalid });
  }
  const frenchChange = JSON.stringify({ locale: "fr-FR", sets });
  for (const status of [42, 0]) {
    const { calls } = await runScreenshots({
      live: true, status, FRENCH: frenchChange, FRENCH_PREVIEW_STATUS: String(status),
    });
    const uploads = calls.filter(call => call.startsWith("screenshots upload --app"));
    assert.deepEqual(uploads.map(call => call.match(/--locale (\S+)/)[1]), status
      ? ["en-GB", "fr-FR"] : ["en-GB", "fr-FR", "en-GB", "fr-FR"]);
    for (const [index, call] of uploads.entries()) {
      assert.equal(call.includes("--dry-run"), index < 2);
      assert.equal(call.includes("--confirm"), index >= 2);
    }
  }
  asset.sourceFileChecksum = checksum;

  const nested = path.join(directory, root, "en-GB", phone, "nested");
  await fs.mkdir(nested);
  await fs.writeFile(path.join(nested, "03.png"), "03.png");
  await checkUploads(phone, { NESTED: "1" });
  await fs.writeFile(path.join(nested, "01.png"), "duplicate");
  const duplicate = await runScreenshots({ live: true, status: 1 });
  assert.match(duplicate.stderr, /Duplicate screenshot filename 01\.png/);
  assert.deepEqual(duplicate.calls, ["version"]);
});
