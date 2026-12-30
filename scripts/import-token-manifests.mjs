#!/usr/bin/env node

import { catalog, runCLI } from "../tools/catalog.mjs";

export async function importTokenManifests({ inputDirectory, outputDirectory } = {}) {
  return JSON.parse(catalog("import", [
    "--input-directory", inputDirectory, "--output-directory", outputDirectory, "--json",
  ]));
}

runCLI(import.meta.url, "import");
