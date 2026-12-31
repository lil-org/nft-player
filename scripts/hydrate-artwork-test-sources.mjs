#!/usr/bin/env node

import crypto from "node:crypto";
import fs from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { catalog } from "../tools/catalog.mjs";
import { downloadCDNAsset } from "../tools/cdn-assets.mjs";

const repositoryRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const defaultItemsPath = path.join(repositoryRoot, "Suggested Items/items.json");
const defaultOutputDirectory = path.join(repositoryRoot, "build/test-artwork-sources/ArtworkScripts");

export function artworkSourceDescriptors(items) {
  const input = Buffer.isBuffer(items) ? items : JSON.stringify(items);
  return JSON.parse(catalog("artwork-sources", [], input));
}

function validateSource(data, descriptor) {
  if (data.length !== descriptor.expectedByteCount) {
    throw new Error(`${descriptor.slug}: expected ${descriptor.expectedByteCount} bytes, received ${data.length}.`);
  }
  if (crypto.createHash("sha256").update(data).digest("hex") !== descriptor.sha256) {
    throw new Error(`${descriptor.slug}: artwork source SHA-256 mismatch.`);
  }
  try { new TextDecoder("utf-8", { fatal: true }).decode(data); } catch {
    throw new Error(`${descriptor.slug}: artwork source is not valid UTF-8.`);
  }
}

export async function hasValidSource(filePath, descriptor) {
  let data;
  try { data = await fs.readFile(filePath); } catch (error) {
    if (error.code === "ENOENT") return false;
    throw error;
  }
  try { validateSource(data, descriptor); return true; } catch { return false; }
}

export async function hydrateArtworkTestSources({
  itemsPath = defaultItemsPath,
  outputDirectory = defaultOutputDirectory,
  check = false,
  transport = downloadCDNAsset,
} = {}) {
  const descriptors = artworkSourceDescriptors(await fs.readFile(itemsPath));
  const uniqueDescriptors = new Map(descriptors.map(source => [source.filename, source]));
  const sources = [...uniqueDescriptors.values()];
  if (!check) await fs.mkdir(outputDirectory, { recursive: true });
  let next = 0;
  let cached = 0;
  let downloaded = 0;
  let failure;
  await Promise.all(Array.from({ length: Math.min(4, sources.length) }, async () => {
    while (next < sources.length && failure == null) {
      const descriptor = sources[next++];
      const destination = path.join(outputDirectory, descriptor.filename);
      try {
        if (await hasValidSource(destination, descriptor)) {
          cached += 1;
          continue;
        }
        if (check) {
          throw new Error(`${descriptor.slug}: missing or corrupt test source; run node scripts/hydrate-artwork-test-sources.mjs.`);
        }
        const response = await transport(descriptor.url);
        if (response.statusCode !== 200) {
          throw new Error(`${descriptor.slug}: artwork source download returned HTTP ${response.statusCode}.`);
        }
        const data = Buffer.from(response.data);
        validateSource(data, descriptor);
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
  return { sources: sources.length, cached, downloaded };
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const flags = process.argv.slice(2);
  if (flags.some((flag) => flag !== "--check")) {
    console.error("Usage: node scripts/hydrate-artwork-test-sources.mjs [--check]");
    process.exitCode = 1;
  } else {
    hydrateArtworkTestSources({ check: flags.includes("--check") }).then(({ sources, cached, downloaded }) => {
      console.log(`Artwork test sources verified: ${sources} (${cached} cached, ${downloaded} downloaded).`);
    }).catch((error) => {
      console.error(error.message);
      process.exitCode = 1;
    });
  }
}
