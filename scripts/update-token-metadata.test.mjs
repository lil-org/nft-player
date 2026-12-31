import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath, pathToFileURL } from "node:url";
import test from "node:test";
import { updateTokenMetadata } from "./update-token-metadata.mjs";

const singleToken = { version: 2, count: 1, firstId: "1" };
const empty = { version: 2, count: 0, ids: [] };

async function fixture(t, items, manifests) {
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), "nft-token-metadata-"));
  t.after(() => fs.rm(directory, { recursive: true, force: true }));
  const manifestDirectory = path.join(directory, "manifests");
  await fs.mkdir(manifestDirectory);
  const itemsPath = path.join(directory, "items.json");
  await fs.writeFile(itemsPath, `${JSON.stringify(items, null, 2)}\n`);
  for (const [slug, payload] of Object.entries(manifests)) {
    await fs.writeFile(path.join(manifestDirectory, `${slug}.json`), `${JSON.stringify(payload)}\n`);
  }
  return { manifestDirectory, itemsPath };
}

test("invalid updater paths cannot select real files through argument coercion", async (t) => {
  const options = await fixture(t, [{ internal_slug: "sample" }], { sample: singleToken });
  const before = await fs.readFile(options.itemsPath);
  for (const key of ["manifestDirectory", "itemsPath"]) {
    for (const value of [false, 0, null, "", [options[key]], { toString: () => options[key] }]) {
      await assert.rejects(updateTokenMetadata({ ...options, [key]: value }), TypeError);
    }
  }
  await assert.rejects(updateTokenMetadata({ itemsPath: options.itemsPath }), TypeError);
  assert.deepEqual(await fs.readFile(options.itemsPath), before);
});

test("updates and checks a catalog supplied as a file URL", async (t) => {
  const fixturePaths = await fixture(t, [{ internal_slug: "sample" }], { sample: singleToken });
  const itemsPath = pathToFileURL(path.join(path.dirname(fixturePaths.itemsPath), "catalog #1.json"));
  await fs.rename(fixturePaths.itemsPath, itemsPath);
  const options = { ...fixturePaths, itemsPath };
  assert.deepEqual(await updateTokenMetadata(options), { collections: 1, tokens: 1, updated: 1 });
  assert.equal(JSON.parse(await fs.readFile(itemsPath, "utf8"))[0].manifestTokenCount, 1);
  assert.deepEqual(await updateTokenMetadata({ ...options, check: true }), { collections: 1, tokens: 1, updated: 0 });
});

test("counts rows and requires every effective ratio to match a collection default", async (t) => {
  const items = [
    { internal_slug: "inherited", aspectRatio: [8, 6] },
    { internal_slug: "mixed", aspectRatio: [4, 3] },
    { internal_slug: "unspecified" },
    { internal_slug: "token_only" },
    { internal_slug: "empty" },
    { internal_slug: "empty_with_default", aspectRatio: [1, 1] },
  ];
  const options = await fixture(t, items, {
    inherited: { version: 2, count: 3, ids: ["1", "7", "42"], aspectRatio: [null, [4, 3], null] },
    mixed: { version: 2, count: 2, firstId: "1", aspectRatio: [null, [1, 1]] },
    unspecified: singleToken,
    token_only: { ...singleToken, aspectRatio: [[4, 3]] },
    empty,
    empty_with_default: empty,
  });
  assert.deepEqual(await updateTokenMetadata(options), { collections: 6, tokens: 7, updated: 6 });
  assert.deepEqual(JSON.parse(await fs.readFile(options.itemsPath, "utf8")), [
    { ...items[0], manifestTokenCount: 3, hasUniformAspectRatio: true },
    { ...items[1], manifestTokenCount: 2, hasUniformAspectRatio: false },
    { ...items[2], manifestTokenCount: 1, hasUniformAspectRatio: false },
    { ...items[3], manifestTokenCount: 1, hasUniformAspectRatio: false },
    { ...items[4], manifestTokenCount: 0, hasUniformAspectRatio: false },
    { ...items[5], manifestTokenCount: 0, hasUniformAspectRatio: false },
  ]);
});

test("rejects invalid collection and token ratios even when no uniform fast path applies", async (t) => {
  for (const ratio of [[0, 1], [1, -1], [1.5, 2], [1], [1, 1, 1], "1:1", [Number.MAX_SAFE_INTEGER + 1, 1]]) {
    const collection = await fixture(t, [{ internal_slug: "sample", aspectRatio: ratio }], { sample: empty });
    await assert.rejects(updateTokenMetadata(collection), /integer pair/u, JSON.stringify(ratio));
    const tokens = await fixture(t, [{ internal_slug: "sample" }], {
      sample: { version: 2, count: 2, firstId: "1", aspectRatio: [null, ratio] },
    });
    await assert.rejects(updateTokenMetadata(tokens), /integer pair/u, JSON.stringify(ratio));
  }
});

test("rejects legacy and malformed manifests with collection context", async (t) => {
  for (const payload of [null, [], {}, { items: [] }, { version: 1, count: 0, ids: [] },
    { version: 2, count: 1, ids: [1] }, { version: 2, count: 1, ids: [""] },
    { version: 2, count: 1, firstId: "1", name: [1] },
    { version: 2, count: 1, firstId: "1", contractParameters: [{ count: 1 }] }]) {
    const options = await fixture(t, [{ internal_slug: "sample" }], { sample: payload });
    await assert.rejects(updateTokenMetadata(options), /sample:/u, JSON.stringify(payload));
  }
});

test("updates deterministically while preserving tokenCount values and absence", async (t) => {
  const items = [
    { internal_slug: "counted", chain: "ethereum", tokenCount: 2, urlPrefix: "https://cdn.lil.org/", aspectRatio: [8, 6] },
    { internal_slug: "uncounted" },
    { internal_slug: "zero", tokenCount: 0, aspectRatio: [1, 1] },
  ];
  const { manifestDirectory, itemsPath } = await fixture(t, items, {
    counted: { version: 2, count: 2, ids: ["5", "9"], urlSuffix: ["5.png", "9.png"], aspectRatio: [null, [4, 3]] },
    uncounted: singleToken,
    zero: empty,
  });
  const tokenPath = path.join(manifestDirectory, "counted.json");
  assert.deepEqual(await updateTokenMetadata({ manifestDirectory, itemsPath }), { collections: 3, tokens: 3, updated: 3 });
  const tokenBytes = '{"version":2,"count":2,"ids":["5","9"],"urlTemplate":{"value":"id","suffix":".png"},"aspectRatio":[null,[4,3]]}\n';
  assert.equal(await fs.readFile(tokenPath, "utf8"), tokenBytes);
  const generated = await fs.readFile(itemsPath, "utf8");
  assert.deepEqual(JSON.parse(generated), [
    { ...items[0], manifestTokenCount: 2, hasUniformAspectRatio: true },
    { ...items[1], manifestTokenCount: 1, hasUniformAspectRatio: false },
    { ...items[2], manifestTokenCount: 0, hasUniformAspectRatio: false },
  ]);
  assert.deepEqual(await updateTokenMetadata({ manifestDirectory, itemsPath }), { collections: 3, tokens: 3, updated: 0 });
  assert.equal(await fs.readFile(itemsPath, "utf8"), generated);
  await updateTokenMetadata({ manifestDirectory, itemsPath, check: true });
  assert.equal(await fs.readFile(tokenPath, "utf8"), tokenBytes);
});

test("repair preserves key order, escaped strings and nested metadata outside generated fields", async (t) => {
  const sample = {
    internal_slug: "sample",
    name: 'Title { "quoted": 1 } / 🎨',
    script: { kind: "js", settings: [{ z: 1, a: true }, { text: '"foo": { }' }] },
    "escaped\\key": { manifestTokenCount: "artist data" },
  };
  const options = await fixture(t, [
    { manifestTokenCount: [{ bad: {} }], ...sample, hasUniformAspectRatio: 0 },
    { internal_slug: "second", artists: [] },
  ], { sample: { ...singleToken, hash: ["abc"] }, second: empty });
  await updateTokenMetadata(options);
  const expected = [
    { ...sample, manifestTokenCount: 1, hasUniformAspectRatio: false },
    { internal_slug: "second", artists: [], manifestTokenCount: 0, hasUniformAspectRatio: false },
  ];
  assert.equal(await fs.readFile(options.itemsPath, "utf8"), JSON.stringify(expected, null, 2) + "\n");
});

test("numeric flags cannot bypass media validation or stand in for uniformity", async (t) => {
  const options = await fixture(t, [{ internal_slug: "sample", generativeOnly: 1, tokenCount: 1 }], { sample: singleToken });
  await assert.rejects(updateTokenMetadata(options), /tokenCount is 1, but 0 tokens/u);
  await fs.writeFile(options.itemsPath, JSON.stringify([
    { internal_slug: "sample", manifestTokenCount: 1, hasUniformAspectRatio: 0 },
  ]));
  await assert.rejects(updateTokenMetadata({ ...options, check: true }), /out of date/u);
});

test("rejects non-string URL prefixes before rewriting the catalog or manifests", async (t) => {
  const manifest = { version: 2, count: 1, ids: ["1"], urlSuffix: ["https://cdn.lil.org/1.png"] };
  for (const urlPrefix of [5, false, [], {}]) {
    const options = await fixture(t, [{ internal_slug: "sample", tokenCount: 1, urlPrefix }], { sample: manifest });
    const paths = [options.itemsPath, path.join(options.manifestDirectory, "sample.json")];
    const read = () => Promise.all(paths.map((file) => fs.readFile(file)));
    const before = await read();
    for (const check of [true, false]) {
      await assert.rejects(updateTokenMetadata({ ...options, check }), /sample: urlPrefix must be a string/u);
      assert.deepEqual(await read(), before);
    }
  }
});

test("missing, null and empty URL prefixes accept full token URLs", async (t) => {
  const manifest = { ...singleToken, urlSuffix: ["https://cdn.lil.org/1.png"] };
  const options = await fixture(t, [
    { internal_slug: "missing", tokenCount: 1 },
    { internal_slug: "nullable", tokenCount: 1, urlPrefix: null },
    { internal_slug: "empty", tokenCount: 1, urlPrefix: "" },
  ], { missing: manifest, nullable: manifest, empty: manifest });
  await updateTokenMetadata(options);
  await updateTokenMetadata({ ...options, check: true });
});

test("rejects stale downloadable counts in write and check modes without changing files", async (t) => {
  const item = { internal_slug: "sample", chain: "ethereum", tokenCount: 1, urlPrefix: "https://cdn.lil.org/", aspectRatio: [1, 1] };
  const { manifestDirectory, itemsPath } = await fixture(t, [item], {
    sample: { version: 2, count: 2, firstId: "1", urlTemplate: { value: "id", suffix: ".png" } },
  });
  const source = await fs.readFile(itemsPath, "utf8");
  for (const check of [false, true]) {
    await assert.rejects(updateTokenMetadata({ manifestDirectory, itemsPath, check }), /tokenCount is 1, but 2 tokens/u);
    assert.equal(await fs.readFile(itemsPath, "utf8"), source);
  }
});

test("validates filtered media counts using path extensions before the first query hint", async (t) => {
  const collection = { internal_slug: "sample", tokenCount: 4, urlPrefix: "https://cdn.lil.org/" };
  const suffixes = ["1.PNG", "2?ext=%20.HTML%20", "3?ext=jpg&ext=bad", "4%2Esvg", "5.txt?ext=png", "6?ext=&ext=png", "7?EXT=png", "8?ext=+png+"];
  const payload = { version: 2, count: suffixes.length, firstId: "0", urlSuffix: suffixes };
  const { manifestDirectory, itemsPath } = await fixture(t, [collection], { sample: payload });
  await updateTokenMetadata({ manifestDirectory, itemsPath });
  assert.equal(JSON.parse(await fs.readFile(itemsPath, "utf8"))[0].manifestTokenCount, 8);
  assert.deepEqual(JSON.parse(await fs.readFile(path.join(manifestDirectory, "sample.json"), "utf8")).excludedMediaIndices, [4, 5, 6, 7]);
  await fs.writeFile(itemsPath, JSON.stringify([{ ...collection, tokenCount: 8 }]));
  await assert.rejects(updateTokenMetadata({ manifestDirectory, itemsPath }), /but 4 tokens/u);
});

test("excludes missing URLs and external media while preserving CDN and Terraforms sources", async (t) => {
  const urls = [
    null,
    "https://cdn.lil.org/player/sample/1.png",
    "https://tokens.mathcastles.xyz/terraforms/token-html/42?ext=html",
    "https://media-proxy.artblocks.io/0xcontract/1.png",
    "https://cdn.lil.org.example.com/1.png",
    "http://cdn.lil.org/1.png",
    "https://tokens.mathcastles.xyz/other/42?ext=html",
    "https://tokens.mathcastles.xyz/terraforms/token-html/42?ext=png",
  ];
  const manifest = { version: 2, count: urls.length, firstId: "0", urlSuffix: urls };
  const { manifestDirectory, itemsPath } = await fixture(t, [{
    internal_slug: "sample", chain: "ethereum", tokenCount: 2,
  }], { sample: manifest });
  await updateTokenMetadata({ manifestDirectory, itemsPath });
  const payload = JSON.parse(await fs.readFile(path.join(manifestDirectory, "sample.json"), "utf8"));
  assert.deepEqual(payload, { ...manifest, excludedMediaIndices: [0, 3, 4, 5, 6, 7] });
  await updateTokenMetadata({ manifestDirectory, itemsPath, check: true });
});

test("matches Foundation for literal percent filenames and trailing path whitespace", async (t) => {
  const collection = { internal_slug: "sample", tokenCount: 1, urlPrefix: "https://cdn.lil.org/" };
  const { manifestDirectory, itemsPath } = await fixture(t, [collection], {
    sample: { ...singleToken, urlSuffix: ["artwork-50%.png"] },
  });
  await updateTokenMetadata({ manifestDirectory, itemsPath });
  await updateTokenMetadata({ manifestDirectory, itemsPath, check: true });
  const source = await fs.readFile(itemsPath, "utf8");
  for (const urlSuffix of ["artwork.png%20", "artwork.png ", "artwork.png/."]) {
    await fs.writeFile(path.join(manifestDirectory, "sample.json"), JSON.stringify({ ...singleToken, urlSuffix: [urlSuffix] }));
    for (const check of [false, true]) {
      await assert.rejects(updateTokenMetadata({ manifestDirectory, itemsPath, check }), /tokenCount is 1, but 0 tokens/u);
      assert.equal(await fs.readFile(itemsPath, "utf8"), source);
    }
  }
});

test("leaves counts on generative-only collections independent of downloadable media", async (t) => {
  const { manifestDirectory, itemsPath } = await fixture(t, [{
    internal_slug: "sample", generativeOnly: true, tokenCount: 900,
  }], { sample: singleToken });
  await updateTokenMetadata({ manifestDirectory, itemsPath });
  assert.equal(JSON.parse(await fs.readFile(itemsPath, "utf8"))[0].manifestTokenCount, 1);
});

test("check detects missing fields, count drift, and ratio drift without writing", async (t) => {
  const item = { internal_slug: "sample", aspectRatio: [1, 1] };
  const { manifestDirectory, itemsPath } = await fixture(t, [item], { sample: singleToken });
  for (const metadata of [{}, { manifestTokenCount: 1 }, { hasUniformAspectRatio: true },
    { manifestTokenCount: 2, hasUniformAspectRatio: true },
    { manifestTokenCount: 1, hasUniformAspectRatio: false }]) {
    const source = JSON.stringify([{ ...item, ...metadata }]);
    await fs.writeFile(itemsPath, source);
    await assert.rejects(updateTokenMetadata({ manifestDirectory, itemsPath, check: true }), /out of date.*\nsample/su);
    assert.equal(await fs.readFile(itemsPath, "utf8"), source);
  }
  await updateTokenMetadata({ manifestDirectory, itemsPath });
  const source = await fs.readFile(itemsPath, "utf8");
  await fs.writeFile(path.join(manifestDirectory, "sample.json"), `${JSON.stringify({ ...singleToken, aspectRatio: [[4, 3]] })}\n`);
  await assert.rejects(updateTokenMetadata({ manifestDirectory, itemsPath, check: true }), /out of date/u);
  assert.equal(await fs.readFile(itemsPath, "utf8"), source);
});

test("check detects a noncanonical manifest independently of catalog changes", async (t) => {
  const options = await fixture(t, [
    { internal_slug: "sample", manifestTokenCount: 1, hasUniformAspectRatio: false },
  ], { sample: { version: 2, count: 1, ids: ["1"] } });
  const tokenPath = path.join(options.manifestDirectory, "sample.json");
  const source = await fs.readFile(tokenPath, "utf8");
  await assert.rejects(updateTokenMetadata({ ...options, check: true }), /out of date.*\nsample/su);
  assert.equal(await fs.readFile(tokenPath, "utf8"), source);
  assert.deepEqual(await updateTokenMetadata(options), { collections: 1, tokens: 1, updated: 1 });
  assert.equal(await fs.readFile(tokenPath, "utf8"), '{"version":2,"count":1,"firstId":"1"}\n');
  assert.deepEqual(await updateTokenMetadata({ ...options, check: true }), { collections: 1, tokens: 1, updated: 0 });
});

test("fails missing expected manifests before updating any catalog entries", async (t) => {
  const { manifestDirectory, itemsPath } = await fixture(t, [
    { internal_slug: "present" }, { internal_slug: "missing" },
  ], { present: singleToken });
  const source = await fs.readFile(itemsPath, "utf8");
  for (const check of [false, true]) {
    await assert.rejects(updateTokenMetadata({ manifestDirectory, itemsPath, check }), /missing: cannot read token manifest/u);
    assert.equal(await fs.readFile(itemsPath, "utf8"), source);
  }
});

test("native ranged card collection omits metadata and requires no token file", async (t) => {
  const native = { internal_slug: "card_nft_2", script: { kind: "native.card-nft-2" } };
  const { manifestDirectory, itemsPath } = await fixture(t, [{
    ...native, manifestTokenCount: 0, hasUniformAspectRatio: false,
  }], {});
  await assert.rejects(updateTokenMetadata({ manifestDirectory, itemsPath, check: true }), /out of date/u);
  assert.deepEqual(await updateTokenMetadata({ manifestDirectory, itemsPath }), { collections: 0, tokens: 0, updated: 1 });
  assert.deepEqual(JSON.parse(await fs.readFile(itemsPath, "utf8")), [native]);
  await updateTokenMetadata({ manifestDirectory, itemsPath, check: true });
  await fs.writeFile(itemsPath, JSON.stringify([{ internal_slug: "card_nft_2", script: { kind: "js" } }]));
  await assert.rejects(updateTokenMetadata({ manifestDirectory, itemsPath }), /cannot read token manifest/u);
});

test("rejects malformed catalog and token JSON without writing", async (t) => {
  const { manifestDirectory, itemsPath } = await fixture(t, [{ internal_slug: "sample" }], {
    sample: singleToken,
  });
  const source = await fs.readFile(itemsPath, "utf8");
  const tokenPath = path.join(manifestDirectory, "sample.json");
  await fs.writeFile(tokenPath, "{");
  await assert.rejects(updateTokenMetadata({ manifestDirectory, itemsPath }), /sample: cannot read token manifest/u);
  assert.equal(await fs.readFile(itemsPath, "utf8"), source);
  const prefixed = "\uFEFF" + JSON.stringify(singleToken);
  await fs.writeFile(tokenPath, prefixed);
  await assert.rejects(updateTokenMetadata({ manifestDirectory, itemsPath }), /sample:/u);
  assert.equal(await fs.readFile(tokenPath, "utf8"), prefixed);
  assert.equal(await fs.readFile(itemsPath, "utf8"), source);
  await fs.writeFile(tokenPath, `${JSON.stringify(singleToken)}\n`);
  for (const invalid of ["\uFEFF" + source, "{", "{}", "[{}]", '[{"internal_slug":"../sample"}]',
    '[{"internal_slug":"sample"},{"internal_slug":"sample"}]']) {
    await fs.writeFile(itemsPath, invalid);
    await assert.rejects(updateTokenMetadata({ manifestDirectory, itemsPath }));
    assert.equal(await fs.readFile(itemsPath, "utf8"), invalid);
  }
});

test("preserves mixed records, duplicate IDs, and source positions while computing exclusions", async (t) => {
  const manifest = {
    version: 2, count: 4, ids: ["same", "same", "third", "last"], urlSuffix: ["0.txt", "1.png", "2.svg", "3.bin"],
  };
  const { manifestDirectory, itemsPath } = await fixture(t, [{
    internal_slug: "sample", tokenCount: 2, urlPrefix: "https://cdn.lil.org/",
  }], { sample: manifest });
  await updateTokenMetadata({ manifestDirectory, itemsPath });
  const payload = JSON.parse(await fs.readFile(path.join(manifestDirectory, "sample.json"), "utf8"));
  assert.deepEqual(payload, { ...manifest, excludedMediaIndices: [0, 3] });
  await updateTokenMetadata({ manifestDirectory, itemsPath, check: true });
});

test("check recomputes eligibility after collection URL changes without writing", async (t) => {
  const item = { internal_slug: "sample", tokenCount: 1, urlPrefix: "https://cdn.lil.org/" };
  const { manifestDirectory, itemsPath } = await fixture(t, [item], {
    sample: { version: 2, count: 2, firstId: "1", urlSuffix: ["1.png", "2"] },
  });
  await updateTokenMetadata({ manifestDirectory, itemsPath });
  const tokenPath = path.join(manifestDirectory, "sample.json");
  const tokenBytes = await fs.readFile(tokenPath, "utf8");
  const catalog = JSON.parse(await fs.readFile(itemsPath, "utf8"));
  catalog[0].urlPrefix = "https://cdn.lil.org/file.png?token=";
  catalog[0].tokenCount = 2;
  const catalogBytes = JSON.stringify(catalog);
  await fs.writeFile(itemsPath, catalogBytes);
  await assert.rejects(updateTokenMetadata({ manifestDirectory, itemsPath, check: true }), /out of date/u);
  assert.equal(await fs.readFile(itemsPath, "utf8"), catalogBytes);
  assert.equal(await fs.readFile(tokenPath, "utf8"), tokenBytes);
  await updateTokenMetadata({ manifestDirectory, itemsPath });
  assert.equal(JSON.parse(await fs.readFile(tokenPath, "utf8")).excludedMediaIndices, undefined);
  await updateTokenMetadata({ manifestDirectory, itemsPath, check: true });
});

test("ambiguous keys and trailing commas leave catalog and manifests intact", async (t) => {
  const options = await fixture(t, [{ internal_slug: "sample" }], { sample: singleToken });
  const manifest = path.join(options.manifestDirectory, "sample.json");
  const catalog = '[{"internal_slug":"sample"}]';
  for (const [items, source] of [
    [catalog, '{"version":2,"count":1,"firstId":"1","contractParameters":[{"é":"one","e\\u0301":"two"}]}'],
    [catalog, '{"version":2,"count":1,"firstId":"1","name":["first"],"name":["second"]}'],
    [catalog, '{"version":2,"count":1,"firstId":"1",}'],
    ['[{"internal_slug":"sample","internal_slug":"sample"}]', JSON.stringify(singleToken)],
    ['[{"internal_slug":"sample"},\n]', JSON.stringify(singleToken)],
  ]) {
    await fs.writeFile(options.itemsPath, items);
    await fs.writeFile(manifest, source);
    for (const check of [false, true]) {
      await assert.rejects(updateTokenMetadata({ ...options, check }), /Duplicate|Trailing comma/u);
      assert.equal(await fs.readFile(options.itemsPath, "utf8"), items);
      assert.equal(await fs.readFile(manifest, "utf8"), source);
    }
  }
});

test("validates later inputs before rewriting earlier noncanonical v2 manifests", async (t) => {
  const { manifestDirectory, itemsPath } = await fixture(t, [
    { internal_slug: "first" }, { internal_slug: "bad" },
  ], { first: { version: 2, count: 1, ids: ["1"] }, bad: { version: 2, count: 2, ids: ["1"] } });
  const tokenPath = path.join(manifestDirectory, "first.json");
  const before = await Promise.all([fs.readFile(itemsPath, "utf8"), fs.readFile(tokenPath, "utf8")]);
  await assert.rejects(updateTokenMetadata({ manifestDirectory, itemsPath }), /bad:/u);
  assert.deepEqual(await Promise.all([fs.readFile(itemsPath, "utf8"), fs.readFile(tokenPath, "utf8")]), before);
});

test("legacy imports require the explicit importer and never change files", async (t) => {
  const { manifestDirectory, itemsPath } = await fixture(t, [
    { internal_slug: "first" }, { internal_slug: "legacy" },
  ], { first: { version: 2, count: 1, firstId: "1" }, legacy: { items: [{ id: "2" }] } });
  const paths = [itemsPath, path.join(manifestDirectory, "first.json"), path.join(manifestDirectory, "legacy.json")];
  const before = await Promise.all(paths.map((file) => fs.readFile(file, "utf8")));
  for (const check of [false, true]) {
    await assert.rejects(updateTokenMetadata({ manifestDirectory, itemsPath, check }), /legacy: Unsupported token manifest version/u);
    assert.deepEqual(await Promise.all(paths.map((file) => fs.readFile(file, "utf8"))), before);
  }
});

test("CLI requires a manifest directory and checks the supplied catalog without writing", async (t) => {
  const script = fileURLToPath(new URL("./update-token-metadata.mjs", import.meta.url));
  const { manifestDirectory, itemsPath } = await fixture(t, [{ internal_slug: "sample" }], { sample: singleToken });
  const run = (...flags) => spawnSync(process.execPath, [script, ...flags], { encoding: "utf8" });
  const paths = ["--manifest-directory", manifestDirectory, "--items-path", itemsPath];
  for (const flags of [[], ["--items-path", itemsPath], ["--manifest-directory", "--check"],
    ["--manifest-directory", manifestDirectory, "--items-path"], [...paths, "--unknown"]]) {
    const result = run(...flags);
    assert.equal(result.status, 1, JSON.stringify(flags));
    assert.match(result.stderr, /Usage:|manifestDirectory|--manifest-directory/u);
  }
  const source = await fs.readFile(itemsPath, "utf8");
  const stale = run(...paths, "--check");
  assert.equal(stale.status, 1);
  assert.match(stale.stderr, /out of date.*\nsample/su);
  assert.equal(await fs.readFile(itemsPath, "utf8"), source);
  const write = run(...paths);
  assert.equal(write.status, 0, write.stderr);
  assert.match(write.stdout, /1 collections, 1 tokens, 1 updated/u);
  const verified = run("--check", ...paths);
  assert.equal(verified.status, 0, verified.stderr);
  assert.match(verified.stdout, /1 collections, 1 tokens, 0 updated/u);
});
