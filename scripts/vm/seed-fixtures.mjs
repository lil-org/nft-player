import fs from "node:fs/promises";
import path from "node:path";
import { artworkSourceDescriptors, hasValidSource, hydrateArtworkTestSources } from "../hydrate-artwork-test-sources.mjs";
import { hydrateCollectionTestManifests, seedCollectionTestManifests } from "../hydrate-collection-test-manifests.mjs";

async function seed(directory, descriptors, valid) {
  const staging = path.join(".vm-fixtures", directory);
  const files = new Map(descriptors.map(entry => [entry.filename, entry]));
  for (const filename of await fs.readdir(staging).catch(error => {
    if (error.code === "ENOENT") return [];
    throw error;
  })) {
    const descriptor = files.get(filename);
    const destination = path.join(directory, filename);
    const source = path.join(staging, filename);
    if (!descriptor || await valid(destination, descriptor) || !await valid(source, descriptor)) continue;
    await fs.mkdir(directory, { recursive: true });
    await fs.rename(source, destination);
  }
}

const itemsPath = "Suggested Items/items.json";
const items = JSON.parse(await fs.readFile(itemsPath, "utf8"));
const artwork = "build/test-artwork-sources/ArtworkScripts";
const outputDirectory = "build/test-collection-manifests/CollectionManifests";
const stagingDirectory = path.join(".vm-fixtures", outputDirectory);
await seed(artwork, artworkSourceDescriptors(items), hasValidSource);
if (process.argv.includes("--hydrate")) {
  const { sources, cached, downloaded } = await hydrateArtworkTestSources({ itemsPath, outputDirectory: artwork });
  console.log(`Artwork test sources verified: ${sources} (${cached} cached, ${downloaded} downloaded).`);
  const result = await hydrateCollectionTestManifests({ itemsPath, outputDirectory, stagingDirectory });
  console.log(`Collection test manifests and metadata verified: ${result.manifests} (${result.cached} cached, ${result.downloaded} downloaded).`);
} else {
  await seedCollectionTestManifests(items, outputDirectory, stagingDirectory);
}
