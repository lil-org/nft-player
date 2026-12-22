#!/usr/bin/env node

import fs from "node:fs/promises";
import { mkdtempSync, rmSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";
import aspectRatios from "../tools/aspect_ratios.js";
import suggestedItems from "../tools/suggested_items.js";
import tokenManifest from "../tools/token_manifest.js";

const { normalizedRatio } = aspectRatios;
const { assertValidInternalSlugs } = suggestedItems;
const { decodeTokenManifest, serializeTokenManifest } = tokenManifest;
const repositoryRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const defaultItemsPath = path.join(repositoryRoot, "Suggested Items/items.json");
const metadataFields = ["manifestTokenCount", "hasUniformAspectRatio"];
let mediaValidator;

export function resolveMediaExclusions(manifests) {
  const collections = manifests.filter(({ item }) => item.tokenCount != null && item.generativeOnly !== true);
  if (collections.length === 0) return;
  if (!mediaValidator) {
    const temporaryDirectory = mkdtempSync(path.join(os.tmpdir(), "nft-media-validator-"));
    process.once("exit", () => rmSync(temporaryDirectory, { recursive: true, force: true }));
    const executable = path.join(temporaryDirectory, "validate-media");
    const compilation = spawnSync("xcrun", ["swiftc", "-O",
      path.join(repositoryRoot, "Sources/PlayerCatalog/ArtworkAssetPolicy.swift"),
      path.join(repositoryRoot, "Sources/PlayerCatalog/ArtworkMediaResolver.swift"),
      path.join(repositoryRoot, "scripts/count-downloadable-media.swift"), "-o", executable], { encoding: "utf8" });
    if (compilation.error) throw compilation.error;
    if (compilation.status !== 0) throw new Error(`Cannot compile downloadable media validator: ${compilation.stderr.trim()}`);
    mediaValidator = executable;
  }
  const result = spawnSync(mediaValidator, [], {
    input: JSON.stringify(collections.map(({ item, items }) => items.map(token => token.urlSuffix != null
      ? `${item.urlPrefix ?? ""}${token.urlSuffix}` : null))),
    encoding: "utf8",
    maxBuffer: 32 * 1024 * 1024,
  });
  if (result.error) throw result.error;
  if (result.status !== 0) throw new Error(`Cannot validate downloadable media: ${result.stderr.trim()}`);
  const excludedGroups = JSON.parse(result.stdout);
  collections.forEach((manifest, index) => {
    manifest.excludedMediaIndices = excludedGroups[index];
  });
}

export function canonicalManifest({ item, items, excludedMediaIndices }) {
  if (excludedMediaIndices != null) {
    const acceptedCount = items.length - excludedMediaIndices.length;
    if (item.tokenCount !== acceptedCount) {
      throw new Error(`${item.internal_slug}: tokenCount is ${item.tokenCount}, but ${acceptedCount} tokens have supported downloadable media. Update tokenCount before regenerating metadata.`);
    }
  }
  const expected = serializeTokenManifest(items, { excludedMediaIndices: excludedMediaIndices ?? [] });
  assert.deepEqual(decodeTokenManifest(JSON.parse(expected)).items,
    items, `${item.internal_slug}: compact conversion must preserve every ordered token value`);
  return expected;
}

export function requiresManifest(item) {
  return item.internal_slug !== "card_nft_2" || item.script?.kind !== "native.card-nft-2";
}

export function matchesTokenMetadata(item, metadata) {
  return metadataFields.every(field => Object.hasOwn(item, field) === Object.hasOwn(metadata, field)
    && item[field] === metadata[field]);
}

export function decodeManifest(collection, payload) {
  const slug = collection.internal_slug;
  let items;
  try {
    items = decodeTokenManifest(payload).items;
  } catch (error) {
    throw new Error(`${slug}: ${error.message}`, { cause: error });
  }
  const defaultRatio = collection.aspectRatio == null
    ? null
    : normalizedRatio(collection.aspectRatio, `${slug}: collection aspectRatio`);
  const hasUniformAspectRatio = items.length > 0 && defaultRatio != null && items.every(({ aspectRatio }) => {
    if (aspectRatio == null) return true;
    const [width, height] = normalizedRatio(aspectRatio);
    return width === defaultRatio[0] && height === defaultRatio[1];
  });
  return { items, metadata: { manifestTokenCount: items.length, hasUniformAspectRatio } };
}

export function tokenMetadata(collection, payload) {
  return decodeManifest(collection, payload).metadata;
}

export async function updateTokenMetadata({
  itemsPath = defaultItemsPath,
  manifestDirectory,
  check = false,
} = {}) {
  if (typeof manifestDirectory !== "string" || manifestDirectory.length === 0) {
    throw new Error("An external manifestDirectory is required; token manifests are hosted on the CDN.");
  }
  const items = JSON.parse(await fs.readFile(itemsPath, "utf8"));
  if (!Array.isArray(items)) throw new TypeError("items.json must contain an array.");
  assertValidInternalSlugs(items);
  const updatedItems = [];
  const staleSlugs = [];
  const manifests = [];
  let tokenFileCount = 0;
  let tokenCount = 0;
  for (const item of items) {
    const slug = item.internal_slug;
    const updated = { ...item };
    metadataFields.forEach((field) => { delete updated[field]; });
    if (requiresManifest(item)) {
      const tokenPath = path.join(manifestDirectory, `${slug}.json`);
      let payload;
      let source;
      try {
        source = await fs.readFile(tokenPath, "utf8");
        payload = JSON.parse(source);
      } catch (error) {
        throw new Error(`${slug}: cannot read token manifest ${tokenPath}: ${error.message}`, { cause: error });
      }
      const { items: tokens, metadata } = decodeManifest(item, payload);
      manifests.push({ item, slug, tokenPath, source, items: tokens });
      Object.assign(updated, metadata);
      tokenFileCount += 1;
      tokenCount += metadata.manifestTokenCount;
    }
    if (!matchesTokenMetadata(item, updated)) staleSlugs.push(slug);
    updatedItems.push(updated);
  }
  resolveMediaExclusions(manifests);
  const staleManifests = [];
  for (const manifest of manifests) {
    manifest.expected = canonicalManifest(manifest);
    if (manifest.source !== manifest.expected) staleManifests.push(manifest);
  }
  const changedSlugs = new Set([...staleSlugs, ...staleManifests.map(({ slug }) => slug)]);
  if (check && changedSlugs.size > 0) {
    throw new Error(`Generated token manifests or metadata are out of date; run node scripts/update-token-metadata.mjs --manifest-directory <directory>:\n${[...changedSlugs].join("\n")}`);
  }
  if (!check) {
    for (const { tokenPath, expected } of staleManifests) await fs.writeFile(tokenPath, expected);
    if (staleSlugs.length > 0) await fs.writeFile(itemsPath, `${JSON.stringify(updatedItems, null, 2)}\n`);
  }
  return { collections: tokenFileCount, tokens: tokenCount, updated: changedSlugs.size };
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const flags = process.argv.slice(2);
  const options = {};
  try {
    for (let index = 0; index < flags.length; index += 1) {
      const flag = flags[index];
      if (flag === "--check") {
        options.check = true;
      } else if (["--manifest-directory", "--items-path"].includes(flag)
          && flags[index + 1] && !flags[index + 1].startsWith("--")) {
        options[flag === "--manifest-directory" ? "manifestDirectory" : "itemsPath"] = path.resolve(flags[++index]);
      } else {
        throw new Error("Usage: node scripts/update-token-metadata.mjs --manifest-directory <directory> [--items-path <items.json>] [--check]");
      }
    }
    updateTokenMetadata(options).then(({ collections, tokens, updated }) => {
      console.log(`Token manifests and metadata verified: ${collections} collections, ${tokens} tokens, ${updated} updated.`);
    }).catch((error) => {
      console.error(error.message);
      process.exitCode = 1;
    });
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
