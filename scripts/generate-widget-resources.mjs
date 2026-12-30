#!/usr/bin/env node

import { catalog, runCLI, suggestedItems } from "../tools/catalog.mjs";

export async function generateWidgetResources(directory, { check = false } = {}) {
  const args = ["--directory", directory];
  if (check) args.push("--check");
  catalog("widgets", args);
}

runCLI(import.meta.url, "widgets", { "--directory": suggestedItems });
