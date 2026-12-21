#!/usr/bin/env node

import crypto from "node:crypto";
import fs from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import suggestedItems from "../tools/suggested_items.js";
import { downloadCDNAsset } from "../tools/cdn-assets.mjs";
import {
  canonicalManifest, decodeManifest, matchesTokenMetadata, requiresManifest, resolveMediaExclusions,
} from "./update-token-metadata.mjs";

const { assertValidInternalSlugs } = suggestedItems;
const repositoryRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const defaultItemsPath = path.join(repositoryRoot, "Suggested Items/items.json");
const defaultOutputDirectory = path.join(repositoryRoot, "build/test-collection-manifests/CollectionManifests");

export function collectionManifestDescriptors(items) {
  if (!Array.isArray(items)) throw new Error("items.json must contain an array.");
  assertValidInternalSlugs(items);
  return items.flatMap((item) => {
    if (!requiresManifest(item)) {
      if (!matchesTokenMetadata(item, {})) throw new Error(`${item.internal_slug}: unexpected manifest metadata.`);
      return [];
    }
    if (!Number.isSafeInteger(item.manifestTokenCount) || item.manifestTokenCount < 0) {
      throw new Error(`${item.internal_slug}: invalid manifestTokenCount.`);
    }
    return [{
      slug: item.internal_slug,
      filename: `${item.internal_slug}.json`,
      url: `https://cdn.lil.org/player/collections/${item.internal_slug}.json`,
      count: item.manifestTokenCount,
    }];
  });
}

function manifestFixtures(items) {
  const descriptors = collectionManifestDescriptors(items);
  const catalog = new Map(items.map(item => [item.internal_slug, item]));
  return descriptors.map(descriptor => ({ ...descriptor, item: catalog.get(descriptor.slug) }));
}

function prepareManifest(data, { item, slug }) {
  const payload = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(data));
  const { items, metadata } = decodeManifest(item, payload);
  if (!matchesTokenMetadata(item, metadata)) {
    throw new Error(`${slug}: manifest metadata does not match the catalog.`);
  }
  return { item, items, data };
}

function validateCanonical(manifest) {
  if (!manifest.data.equals(Buffer.from(canonicalManifest(manifest)))) {
    throw new Error(`${manifest.item.internal_slug}: noncanonical test manifest or stale media exclusions.`);
  }
}

async function readFixture(filePath) {
  try { return await fs.readFile(filePath); } catch (error) {
    if (error.code === "ENOENT") return null;
    throw error;
  }
}

function validFiles(candidates) {
  const manifests = [];
  for (const { file, data, descriptor } of candidates) {
    if (!data) continue;
    try { manifests.push({ file, ...prepareManifest(data, descriptor) }); } catch { continue; }
  }
  resolveMediaExclusions(manifests);
  const valid = new Set();
  for (const manifest of manifests) {
    try { validateCanonical(manifest); } catch { continue; }
    valid.add(manifest.file);
  }
  return valid;
}

async function prepareLocalManifests(descriptors, directory, staging, { seedOnly = false } = {}) {
  const candidates = [];
  const seeds = [];
  for (const descriptor of descriptors) {
    const source = staging && path.join(staging, descriptor.filename);
    const seed = source && await readFixture(source);
    if (seedOnly && !seed) continue;
    const destination = path.join(directory, descriptor.filename);
    const cached = await readFixture(destination);
    if (seed && !cached?.equals(seed)) seeds.push({ file: source, data: seed, descriptor, destination });
    else if (seedOnly) continue;
    candidates.push({ file: destination, data: cached, descriptor });
  }
  const valid = validFiles(candidates);
  const replacements = seeds.filter(({ destination }) => !valid.has(destination));
  const validSeeds = validFiles(replacements);
  for (const { file, destination } of replacements) {
    if (!validSeeds.has(file)) continue;
    await fs.mkdir(directory, { recursive: true });
    await fs.rename(file, destination);
    valid.add(destination);
  }
  return valid;
}

export async function seedCollectionTestManifests(items, directory, staging) {
  await prepareLocalManifests(manifestFixtures(items), directory, staging, { seedOnly: true });
}

export async function hydrateCollectionTestManifests({
  itemsPath = defaultItemsPath,
  outputDirectory = defaultOutputDirectory,
  stagingDirectory,
  check = false,
  transport = downloadCDNAsset,
} = {}) {
  const descriptors = manifestFixtures(JSON.parse(await fs.readFile(itemsPath, "utf8")));
  if (!check) await fs.mkdir(outputDirectory, { recursive: true });
  const valid = await prepareLocalManifests(descriptors, outputDirectory, check ? undefined : stagingDirectory);
  let next = 0;
  let cached = 0;
  let downloaded = 0;
  let failure;
  await Promise.all(Array.from({ length: Math.min(4, descriptors.length) }, async () => {
    while (next < descriptors.length && failure == null) {
      const descriptor = descriptors[next++];
      const destination = path.join(outputDirectory, descriptor.filename);
      try {
        if (valid.has(destination)) {
          cached += 1;
          continue;
        }
        if (check) {
          throw new Error(`${descriptor.slug}: missing or corrupt test manifest; run node scripts/hydrate-collection-test-manifests.mjs.`);
        }
        const response = await transport(descriptor.url);
        if (response.statusCode !== 200) {
          throw new Error(`${descriptor.slug}: collection manifest download returned HTTP ${response.statusCode}.`);
        }
        const data = Buffer.from(response.data);
        const manifest = prepareManifest(data, descriptor);
        resolveMediaExclusions([manifest]);
        validateCanonical(manifest);
        const staging = `${destination}.${crypto.randomUUID()}.partial`;
        try {
          await fs.writeFile(staging, data, { flag: "wx" });
          await fs.rename(staging, destination);
        } finally {
          await fs.rm(staging, { force: true });
        }
        downloaded += 1;
      } catch (error) {
        failure ??= error;
      }
    }
  }));
  if (failure) throw failure;
  return { manifests: descriptors.length, cached, downloaded };
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const flags = process.argv.slice(2);
  if (flags.some((flag) => flag !== "--check")) {
    console.error("Usage: node scripts/hydrate-collection-test-manifests.mjs [--check]");
    process.exitCode = 1;
  } else {
    hydrateCollectionTestManifests({ check: flags.includes("--check") }).then(({ manifests, cached, downloaded }) => {
      console.log(`Collection test manifests verified: ${manifests} (${cached} cached, ${downloaded} downloaded).`);
    }).catch((error) => {
      console.error(error.message);
      process.exitCode = 1;
    });
  }
}
