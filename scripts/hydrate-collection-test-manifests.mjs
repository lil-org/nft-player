#!/usr/bin/env node

import crypto from "node:crypto";
import fs from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { catalog } from "../tools/catalog.mjs";
import { downloadCDNAsset } from "../tools/cdn-assets.mjs";

const repositoryRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const defaultItemsPath = path.join(repositoryRoot, "Suggested Items/items.json");
const defaultOutputDirectory = path.join(repositoryRoot, "build/test-collection-manifests/CollectionManifests");

export function collectionManifestDescriptors(items, args = []) {
  const input = Buffer.isBuffer(items) ? items : JSON.stringify(items);
  return JSON.parse(catalog("fixtures", args, input));
}

export async function seedCollectionTestManifests(items, directory, staging) {
  collectionManifestDescriptors(items, [
    "--manifest-directory", directory, "--staging-directory", staging, "--seed-only",
  ]);
}

export async function hydrateCollectionTestManifests({
  itemsPath = defaultItemsPath,
  outputDirectory = defaultOutputDirectory,
  stagingDirectory,
  check = false,
  transport = downloadCDNAsset,
} = {}) {
  const source = await fs.readFile(itemsPath);
  const items = JSON.parse(source);
  const args = ["--manifest-directory", outputDirectory];
  if (!check && stagingDirectory) args.push("--staging-directory", stagingDirectory);
  const descriptors = collectionManifestDescriptors(source, args);
  const bySlug = new Map(items.map(item => [item.internal_slug, item]));
  if (!check) await fs.mkdir(outputDirectory, { recursive: true });
  let next = 0;
  let cached = 0;
  let downloaded = 0;
  let failure;
  await Promise.all(Array.from({ length: Math.min(4, descriptors.length) }, async () => {
    while (next < descriptors.length && failure == null) {
      const descriptor = descriptors[next++];
      const destination = path.join(outputDirectory, descriptor.filename);
      try {
        if (descriptor.cached) {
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
        const staging = `${destination}.${crypto.randomUUID()}.partial`;
        try {
          await fs.writeFile(staging, Buffer.from(response.data), { flag: "wx" });
          collectionManifestDescriptors([bySlug.get(descriptor.slug)], ["--download", staging]);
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
