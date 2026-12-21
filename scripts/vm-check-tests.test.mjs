import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import test from "node:test";
import { fileURLToPath } from "node:url";

const checker = fileURLToPath(new URL("./vm/CheckTests.swift", import.meta.url));

function check(kind, input, args, error) {
  const result = spawnSync("swift", [checker, kind, ...args], { input, encoding: "utf8" });
  assert.equal(result.status, error ? 1 : 0, result.stderr);
  if (error) assert.match(result.stderr, error);
}

test("XCTest requires an actual case for every requested target, class and method", () => {
  const results = JSON.stringify({
    testNodes: [{
      nodeType: "Unit test bundle", name: "nft-playerTests",
      children: [{
        nodeType: "Test Suite", name: "PlaybackTests",
        children: [{
          nodeType: "Test Case", name: "testResize()", nodeIdentifier: "PlaybackTests/testResize()", result: "Passed",
        }],
      }],
    }],
  });
  const suite = "nft-playerTests/PlaybackTests";
  check("xcode", results, ["nft-playerTests", suite, suite + "/testResize"]);
  check("xcode", results, [suite + "/testResize", suite + "/testRes"], /No XCTest cases matched nft-playerTests\/PlaybackTests\/testRes\b/);
  check("xcode", '{"testNodes":[]}', [], /No XCTest cases ran/);
});

test("SwiftPM checks each filter against serial and parallel XCTest output", () => {
  const serial = "Test Case '-[CoreTests.PlaybackTests testResize]' passed (0.001 seconds).\n";
  const parallel = "[1/1] Testing CoreTests.PlaybackTests/testResize\n";
  check("swift", serial, ["--filter", "PlaybackTests/testResize$"]);
  check("swift", parallel, ["--parallel", "--filter=PlaybackTests"]);
  check("swift", serial, ["--filter", "PlaybackTests", "--filter=Unknown"], /No Swift package tests matched Unknown/);
  check("swift", "warning: No matching test cases were run\n", ["--filter", "Unknown"], /No Swift package tests ran/);
});
