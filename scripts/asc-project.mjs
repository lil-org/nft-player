import fs from "node:fs";
import { isDeepStrictEqual } from "node:util";

function parseProject(source) {
  const tokens = [];
  const pattern = /"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|\/\/[^\r\n]*|\/\*.*?\*\/|[\w$.+-]+|\S/gs;
  for (const match of source.matchAll(pattern)) {
    let text = match[0];
    if (text.startsWith("//") || text.startsWith("/*")) continue;
    if (text.startsWith("'")) {
      const body = text.slice(1, -1).replace(/\\.|"/gs, part =>
        part === "\\'" ? "'" : part === '"' ? '\\"' : part);
      text = '"' + body + '"';
    }
    const previous = tokens.at(-1);
    if (text === ":" && previous && /^[a-zA-Z_$][\w$]*$/.test(previous.text)) {
      previous.text = JSON.stringify(previous.text);
    }
    if ((text === "]" || text === "}") && previous?.text === ",") {
      if (["[", "{"].includes(tokens.at(-2)?.text)) throw new Error("Unexpected comma in project");
      tokens.pop();
    }
    tokens.push({ text, start: match.index, end: match.index + match[0].length });
  }
  const project = JSON.parse(tokens.map(token => token.text).join(" "));
  return { project, tokens };
}

function readSetting(project, key) {
  function fieldsFor(scope) {
    const settings = scope["build-settings"] ?? {};
    return Object.keys(settings)
      .filter(name => name === key || name.startsWith(`${key}[`))
      .map(name => ({ settings, name }));
  }
  const defaults = fieldsFor(project);
  const bundleID = key === "PRODUCT_BUNDLE_IDENTIFIER";
  const fields = bundleID ? [] : [...defaults];
  for (const target of project.targets) {
    if (bundleID && target["product-type"] !== "application") continue;
    const own = fieldsFor(target).filter(({ settings, name }) =>
      !bundleID || !["$(inherited)", "${inherited}"].includes(settings[name]));
    if (bundleID && !own.some(field => field.name === key)) {
      if (!defaults.length && !own.length) throw new Error(`Could not read ${key} for ${target.name ?? "application"}`);
      fields.push(...defaults);
    }
    fields.push(...own);
  }
  const values = new Set(fields.map(({ settings, name }) => settings[name]));
  if (values.size > 1) throw new Error(`${key} has inconsistent values: ${[...values].join(", ")}`);
  const [value] = values;
  if (typeof value !== "string" || !value.trim()) throw new Error(`Could not read ${key}`);
  return { value, fields };
}

function setVersions(source, { project, tokens }, version, buildNumber) {
  const replacements = new Map();
  const versions = { MARKETING_VERSION: version, CURRENT_PROJECT_VERSION: buildNumber };
  for (const [key, value] of Object.entries(versions)) {
    if (!value) throw new Error(`Missing replacement for ${key}`);
    const { fields } = readSetting(project, key);
    for (const { settings, name } of fields) {
      settings[name] = value;
      replacements.set(name, JSON.stringify(value));
    }
  }

  let updated = source;
  for (let i = tokens.length - 2; i > 0; i--) {
    if (tokens[i].text !== ":") continue;
    let replacement = replacements.get(JSON.parse(tokens[i - 1].text));
    if (replacement === undefined) continue;
    const { start, end } = tokens[i + 1];
    if (source[start] === "'") replacement = "'" + replacement.slice(1, -1).replaceAll("'", "\\'") + "'";
    updated = updated.slice(0, start) + replacement + updated.slice(end);
  }
  if (!isDeepStrictEqual(parseProject(updated).project, project)) throw new Error("Could not safely update project versions.");
  return updated;
}

const [file, action, version, buildNumber] = process.argv.slice(2);
try {
  const source = fs.readFileSync(file, "utf8");
  const parsed = parseProject(source);
  if (action === "set-versions") {
    fs.writeFileSync(file, setVersions(source, parsed, version, buildNumber));
  } else {
    process.stdout.write(readSetting(parsed.project, action).value);
  }
} catch (error) {
  console.error(`${file}: ${error.message}`);
  process.exitCode = 1;
}
