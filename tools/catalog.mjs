import { spawnSync } from "node:child_process";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../", import.meta.url));
export const suggestedItems = path.join(root, "Suggested Items");

export function catalog(command, args, input) {
  for (const [index, value] of args.entries()) {
    if (typeof value !== "string" || value.length === 0) {
      throw new TypeError(`${args[index - 1] ?? command} requires a non-empty string.`);
    }
  }
  const binary = process.env.NFT_PLAYER_CATALOG;
  const prefix = binary ? [] : ["run", "--package-path", root, "-c", "release", "player-catalog"];
  const maxBuffer = Math.max(1024 ** 2, 4 * Buffer.byteLength(input ?? ""));
  const result = spawnSync(binary || "swift", [...prefix, command, ...args], { encoding: "utf8", input, maxBuffer });
  if (result.error) throw result.error;
  if (result.status !== 0) throw new Error(result.stderr.trim() || "player-catalog failed");
  return result.stdout;
}

export function runCLI(url, command, defaults = {}) {
  if (!process.argv[1] || path.resolve(process.argv[1]) !== fileURLToPath(url)) return;
  const args = process.argv.slice(2);
  for (const [flag, value] of Object.entries(defaults)) {
    if (!args.includes(flag)) args.push(flag, value);
  }
  try {
    process.stdout.write(catalog(command, args));
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
