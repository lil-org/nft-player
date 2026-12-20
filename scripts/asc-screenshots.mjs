import { execFileSync, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const displayTypes = {
  ios: ["APP_IPHONE_67", "APP_IPAD_PRO_3GEN_129"],
  macos: ["APP_DESKTOP"],
  tvos: ["APP_APPLE_TV"],
  visionos: ["APP_APPLE_VISION_PRO"],
};
const imageName = /\.(png|jpe?g)$/i;

function screenshotFiles(dir) {
  const files = new Map();
  for (const relative of fs.readdirSync(dir, { recursive: true })) {
    if (!imageName.test(relative)) continue;
    const file = path.join(dir, relative);
    if (!fs.statSync(file).isFile()) continue;
    const name = path.basename(file);
    if (files.has(name)) throw new Error(`Duplicate screenshot filename ${name} in ${dir}`);
    files.set(name, file);
  }
  if (!files.size) throw new Error(`No PNG or JPEG screenshots found in ${dir}`);
  return [...files.keys()].sort().map(name => ({ name, file: files.get(name) }));
}

function localSets(platform) {
  const root = path.join("app_store/screenshots", platform);
  if (!fs.existsSync(root)) return [];
  const sets = [];
  for (const locale of fs.readdirSync(root, { withFileTypes: true })) {
    if (!locale.isDirectory()) continue;
    const folder = path.join(root, locale.name);
    for (const entry of fs.readdirSync(folder, { withFileTypes: true })) {
      const dir = path.join(folder, entry.name);
      if (!entry.isDirectory()) {
        if (imageName.test(entry.name)) throw new Error(`Missing display type directory for ${dir}`);
        continue;
      }
      if (!displayTypes[platform].includes(entry.name)) throw new Error(`Unexpected screenshot display type at ${dir}`);
      sets.push({ locale: locale.name, type: entry.name, dir, files: screenshotFiles(dir) });
    }
  }
  for (const type of displayTypes[platform]) {
    if (!sets.some(set => set.type === type)) throw new Error(`Missing screenshot directory for ${type} under ${root}`);
  }
  return sets;
}

function listScreenshots(target, locale) {
  const output = execFileSync("asc", ["screenshots", "list", ...target, "--locale", locale, "--output", "json"], {
    encoding: "utf8", stdio: ["ignore", "pipe", "inherit"],
  });
  const result = JSON.parse(output);
  if (result?.locale !== locale || !Array.isArray(result.sets)) {
    throw new Error(`Invalid screenshot list for ${locale}`);
  }
  const sets = new Map();
  for (const item of result.sets) {
    const type = item?.set?.attributes?.screenshotDisplayType;
    if (typeof type !== "string" || !type.trim() || sets.has(type) || !Array.isArray(item.screenshots)) {
      throw new Error(`Invalid or duplicate screenshot set for ${locale}`);
    }
    const assets = item.screenshots.map(screenshot => screenshot?.attributes);
    for (const asset of assets) {
      const fields = [asset?.fileName, asset?.assetDeliveryState?.state, asset?.sourceFileChecksum];
      if (fields.some(value => typeof value !== "string" || !value.trim()) || !/^[a-f0-9]{32}$/i.test(asset.sourceFileChecksum)) {
        throw new Error(`Incomplete screenshot data for ${locale} ${type}`);
      }
    }
    sets.set(type, assets);
  }
  return sets;
}

function matches(files, assets) {
  return assets?.length === files.length && files.every(({ name, file }, index) => {
    const asset = assets[index];
    return asset.assetDeliveryState.state === "COMPLETE" && asset.fileName === name &&
      asset.sourceFileChecksum.toLowerCase() === createHash("md5").update(fs.readFileSync(file)).digest("hex");
  });
}

function upload(target, { locale, type, dir, files }, flags) {
  let temp;
  try {
    if (files.some(({ file }) => path.dirname(file) !== dir)) {
      temp = fs.mkdtempSync(path.join(os.tmpdir(), "asc-screenshots-"));
      for (const { name, file } of files) fs.copyFileSync(file, path.join(temp, name), fs.constants.COPYFILE_EXCL);
    }
    execFileSync("asc", [
      "screenshots", "upload", ...target, "--locale", locale, "--device-type", type,
      "--path", temp ?? dir, "--replace", ...flags,
    ], { stdio: "inherit" });
  } finally {
    if (temp) fs.rmSync(temp, { recursive: true, force: true });
  }
}

function run([mode, platform, app, version, storePlatform]) {
  const sets = localSets(platform);
  if (mode === "validate" || !sets.length) return;
  if (!["preview", "upload"].includes(mode) || !app || !version || !storePlatform) {
    throw new Error("Expected a screenshot action, app, version and store platform");
  }

  const target = ["--app", app, "--version", version, "--platform", storePlatform];
  const remote = new Map();
  const changes = [];
  for (const set of sets) {
    const { locale, type, files } = set;
    if (!remote.has(locale)) remote.set(locale, listScreenshots(target, locale));
    if (matches(files, remote.get(locale).get(type))) {
      console.log(`Keeping verified ${locale} ${type} screenshots for ${platform} ${version}`);
    } else {
      changes.push(set);
    }
  }
  if (!changes.length) return;

  if (mode === "preview" || changes.length > 1) {
    for (const set of changes) upload(target, set, ["--dry-run"]);
    if (mode === "preview") return;
  }

  const help = spawnSync("asc", ["screenshots", "upload", "--help"], { encoding: "utf8" });
  if (help.status !== 0) throw new Error("Could not inspect asc screenshots upload flags");
  const flags = (help.stdout + help.stderr).includes("--confirm") ? ["--confirm"] : [];
  for (const set of changes) upload(target, set, flags);
}

try {
  run(process.argv.slice(2));
} catch (error) {
  console.error(error.message);
  process.exitCode = error.status || 1;
}
