import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import {
  collectionManifestDescriptors, hydrateCollectionTestManifests, seedCollectionTestManifests,
} from "./hydrate-collection-test-manifests.mjs";
import { updateTokenMetadata } from "./update-token-metadata.mjs";

async function fixture(t) {
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), "nft-collection-manifests-"));
  t.after(() => fs.rm(directory, { recursive: true, force: true }));
  const itemsPath = path.join(directory, "items.json");
  const outputDirectory = path.join(directory, "CollectionManifests");
  await fs.writeFile(itemsPath, JSON.stringify([{ internal_slug: "sample", manifestTokenCount: 2, hasUniformAspectRatio: false }]));
  return { itemsPath, outputDirectory };
}

const validData = Buffer.from('{"version":2,"count":2,"firstId":"1"}\n');

test("descriptors use collection slugs and omit the native ranged collection", () => {
  assert.deepEqual(collectionManifestDescriptors([
    { internal_slug: "fidenza", manifestTokenCount: 1 },
    { internal_slug: "card_nft_2", script: { kind: "native.card-nft-2" } },
  ]), [{ slug: "fidenza", filename: "fidenza.json", url: "https://cdn.lil.org/player/collections/fidenza.json", count: 1 }]);
  for (const items of [{}, [{ internal_slug: "../sample", manifestTokenCount: 1 }],
    [{ internal_slug: "sample" }], [{ internal_slug: "sample", manifestTokenCount: -1 }]]) {
    assert.throws(() => collectionManifestDescriptors(items));
  }
});

test("descriptor output can exceed the default one MiB child process buffer", () => {
  const items = Array.from({ length: 3000 }, (_, index) => ({
    internal_slug: String(index).padStart(120, "x"), manifestTokenCount: 1,
  }));
  const descriptors = collectionManifestDescriptors(items);
  assert.deepEqual(descriptors.map(item => item.slug), items.map(item => item.internal_slug));
});

test("duplicate fields and a leading BOM are rejected before seeding or hydrating fixtures", async (t) => {
  const options = await fixture(t);
  const stagingDirectory = path.join(options.outputDirectory, "..", "seeds");
  await fs.mkdir(stagingDirectory);
  const seed = path.join(stagingDirectory, "sample.json");
  await fs.writeFile(seed, validData);
  const valid = await fs.readFile(options.itemsPath, "utf8");
  for (const [source, expected] of [
    [Buffer.from(valid.replace('"manifestTokenCount":2', '"manifestTokenCount":2,"manifestTokenCount":2')), /Duplicate/u],
    [Buffer.from("\uFEFF" + valid), SyntaxError],
  ]) {
    await fs.writeFile(options.itemsPath, source);
    await assert.rejects(seedCollectionTestManifests(source, options.outputDirectory, stagingDirectory));
    await assert.rejects(hydrateCollectionTestManifests({
      ...options, stagingDirectory, transport: async () => assert.fail("invalid catalogs must not download"),
    }), expected);
    await assert.rejects(fs.access(options.outputDirectory), { code: "ENOENT" });
    assert.deepEqual(await fs.readFile(seed), validData);
  }
});

test("native ranged collections cannot retain generated manifest metadata", async (t) => {
  const options = await fixture(t);
  const native = { internal_slug: "card_nft_2", script: { kind: "native.card-nft-2" } };
  for (const stale of [{ manifestTokenCount: 0 }, { hasUniformAspectRatio: false }]) {
    await fs.writeFile(options.itemsPath, JSON.stringify([{ ...native, ...stale }]));
    await assert.rejects(hydrateCollectionTestManifests(options), /card_nft_2: unexpected manifest metadata/u);
  }
});

test("an invalid later descriptor leaves staged and cached fixtures untouched", async (t) => {
  const options = await fixture(t);
  const stagingDirectory = path.join(options.outputDirectory, "..", "seeds");
  await fs.mkdir(stagingDirectory);
  const seed = path.join(stagingDirectory, "sample.json");
  await fs.writeFile(seed, validData);
  const transport = async () => assert.fail("invalid descriptors must not download");
  for (const manifestTokenCount of [false, 1_000_001]) {
    await fs.writeFile(options.itemsPath, JSON.stringify([
      { internal_slug: "sample", manifestTokenCount: 2, hasUniformAspectRatio: false },
      { internal_slug: "bad", manifestTokenCount },
    ]));
    await assert.rejects(hydrateCollectionTestManifests({
      ...options, stagingDirectory, transport,
    }), /bad: invalid manifestTokenCount/u);
    assert.deepEqual(await fs.readFile(seed), validData);
    await assert.rejects(fs.access(options.outputDirectory), { code: "ENOENT" });
  }
});

test("a stale range count fails before downloadable eligibility checks", async (t) => {
  const options = await fixture(t);
  await fs.writeFile(options.itemsPath, JSON.stringify([
    { internal_slug: "sample", manifestTokenCount: 2, hasUniformAspectRatio: false, tokenCount: 2 },
  ]));
  const data = Buffer.from('{"version":2,"count":3,"firstId":"1"}\n');
  await assert.rejects(hydrateCollectionTestManifests({
    ...options, transport: async () => ({ statusCode: 200, data }),
  }), /manifest metadata does not match/u);
  assert.deepEqual(await fs.readdir(options.outputDirectory), []);
});

test("hydration downloads once and remains usable with an offline transport", async (t) => {
  const options = await fixture(t);
  let calls = 0;
  const transport = async (url) => {
    calls += 1;
    assert.equal(url, "https://cdn.lil.org/player/collections/sample.json");
    return { statusCode: 200, data: validData };
  };
  assert.deepEqual(await hydrateCollectionTestManifests({ ...options, transport }), { manifests: 1, cached: 0, downloaded: 1 });
  const offline = async () => { throw new Error("offline"); };
  assert.deepEqual(await hydrateCollectionTestManifests({ ...options, transport: offline }), { manifests: 1, cached: 1, downloaded: 0 });
  await hydrateCollectionTestManifests({ ...options, check: true, transport: offline });
  assert.equal(calls, 1);
  assert.deepEqual(await fs.readFile(path.join(options.outputDirectory, "sample.json")), validData);
});

test("hydration accepts an ArrayBuffer from the transport", async (t) => {
  const options = await fixture(t);
  const transport = async () => ({ statusCode: 200, data: Uint8Array.from(validData).buffer });
  await hydrateCollectionTestManifests({ ...options, transport });
  assert.deepEqual(await fs.readFile(path.join(options.outputDirectory, "sample.json")), validData);
});

test("check is offline and read-only when fixtures are missing or corrupt", async (t) => {
  const options = await fixture(t);
  options.stagingDirectory = path.join(options.outputDirectory, "..", "seeds");
  await fs.mkdir(options.stagingDirectory);
  const seed = path.join(options.stagingDirectory, "sample.json");
  await fs.writeFile(seed, validData);
  const transport = async () => { assert.fail("check must not download"); };
  await assert.rejects(hydrateCollectionTestManifests({ ...options, check: true, transport }), /missing or corrupt/u);
  await assert.rejects(fs.access(options.outputDirectory), { code: "ENOENT" });
  await fs.mkdir(options.outputDirectory);
  const file = path.join(options.outputDirectory, "sample.json");
  await fs.writeFile(file, "corrupt");
  await assert.rejects(hydrateCollectionTestManifests({ ...options, check: true, transport }), /missing or corrupt/u);
  assert.equal(await fs.readFile(file, "utf8"), "corrupt");
  assert.deepEqual(await fs.readFile(seed), validData);
  await hydrateCollectionTestManifests({ ...options, transport });
  assert.deepEqual(await fs.readFile(file), validData);
});

test("invalid HTTP responses, schema, and counts never become fixtures", async (t) => {
  const options = await fixture(t);
  for (const response of [
    { statusCode: 404, data: validData },
    { statusCode: 200, data: Buffer.from("<html>error</html>") },
    { statusCode: 200, data: Buffer.from('{"items":[{"id":"1"},{"id":"2"}]}') },
    { statusCode: 200, data: Buffer.from('{"version":2,"count":1,"firstId":"1"}') },
    { statusCode: 200, data: Buffer.from('{"version":2,"count":2,"ids":[]}') },
  ]) {
    await assert.rejects(hydrateCollectionTestManifests({ ...options, transport: async () => response }));
    assert.deepEqual(await fs.readdir(options.outputDirectory), []);
  }
});

test("corrupt fixtures are replaced only after a valid download", async (t) => {
  const options = await fixture(t);
  await fs.mkdir(options.outputDirectory);
  const file = path.join(options.outputDirectory, "sample.json");
  await fs.writeFile(file, "corrupt");
  await assert.rejects(hydrateCollectionTestManifests({ ...options, transport: async () => ({ statusCode: 200, data: Buffer.from("{}")} ) }));
  assert.equal(await fs.readFile(file, "utf8"), "corrupt");
  await hydrateCollectionTestManifests({ ...options, transport: async () => ({ statusCode: 200, data: validData }) });
  assert.deepEqual(await fs.readFile(file), validData);
  assert.deepEqual(await fs.readdir(options.outputDirectory), ["sample.json"]);
});

test("same-count stale manifests fail offline checks and require valid replacement downloads", async (t) => {
  const options = await fixture(t);
  await fs.writeFile(options.itemsPath, JSON.stringify([{
    internal_slug: "sample", manifestTokenCount: 2, hasUniformAspectRatio: true, aspectRatio: [1, 1],
  }]));
  await fs.mkdir(options.outputDirectory);
  const file = path.join(options.outputDirectory, "sample.json");
  for (const stale of [
    Buffer.from(validData.toString().trim()),
    Buffer.from('{"version":2,"count":2,"firstId":"1","aspectRatio":[null,[1,2]]}\n'),
  ]) {
    await fs.writeFile(file, stale);
    await assert.rejects(hydrateCollectionTestManifests({ ...options, check: true,
      transport: async () => assert.fail("check must stay offline") }), /missing or corrupt/u);
    await assert.rejects(hydrateCollectionTestManifests({ ...options,
      transport: async () => ({ statusCode: 200, data: stale }) }), /noncanonical|metadata/u);
    assert.deepEqual(await fs.readFile(file), stale);
    const repaired = await hydrateCollectionTestManifests({ ...options,
      transport: async () => ({ statusCode: 200, data: validData }) });
    assert.equal(repaired.downloaded, 1);
    assert.deepEqual(await fs.readFile(file), validData);
  }
});

test("media exclusions must match the native resolver even when the count matches", async (t) => {
  const options = await fixture(t);
  await fs.writeFile(options.itemsPath, JSON.stringify([{
    internal_slug: "sample", manifestTokenCount: 2, hasUniformAspectRatio: false,
    tokenCount: 1, urlPrefix: "https://cdn.lil.org/",
  }]));
  const payload = { version: 2, count: 2, firstId: "1", urlSuffix: ["1.png", "2.txt"] };
  const data = index => Buffer.from(JSON.stringify({ ...payload, excludedMediaIndices: [index] }) + "\n");
  await fs.mkdir(options.outputDirectory);
  const file = path.join(options.outputDirectory, "sample.json");
  await fs.writeFile(file, data(0));
  const stagingDirectory = path.join(options.outputDirectory, "..", "seeds");
  await fs.mkdir(stagingDirectory);
  const seed = path.join(stagingDirectory, "sample.json");
  await fs.writeFile(seed, data(1));
  await hydrateCollectionTestManifests({ ...options, stagingDirectory,
    transport: async () => assert.fail("valid seeds must repair the cache offline") });
  assert.deepEqual(await fs.readFile(file), data(1));
  await fs.rm(file);
  await fs.writeFile(seed, data(0));
  const repaired = await hydrateCollectionTestManifests({ ...options, stagingDirectory,
    transport: async () => ({ statusCode: 200, data: data(1) }) });
  assert.equal(repaired.downloaded, 1);
  await updateTokenMetadata({ itemsPath: options.itemsPath, manifestDirectory: options.outputDirectory, check: true });
});
