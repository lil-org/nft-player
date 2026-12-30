#!/usr/bin/env node

import path from "node:path";
import { fileURLToPath } from "node:url";
import { catalog, runCLI, suggestedItems } from "../tools/catalog.mjs";

const defaultItemsPath = path.join(suggestedItems, "items.json");

export async function updateTokenMetadata({ manifestDirectory, itemsPath = defaultItemsPath, check = false } = {}) {
  const catalogPath = itemsPath instanceof URL ? fileURLToPath(itemsPath) : itemsPath;
  const args = ["--items-path", catalogPath, "--manifest-directory", manifestDirectory, "--json"];
  if (check) args.push("--check");
  return JSON.parse(catalog("update", args));
}

runCLI(import.meta.url, "update", { "--items-path": defaultItemsPath });
