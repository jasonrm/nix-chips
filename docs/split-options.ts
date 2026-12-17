#!/usr/bin/env bun

import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";

const [
  optionsJsonPath,
  outputDir,
  moduleInventoryPath,
  mkFlakeOptionsPath,
  libTraefikPath,
  appsPath,
] = process.argv.slice(2);

if (!optionsJsonPath || !outputDir) {
  console.error(
    "Usage: split-options.ts <options.json> <output-dir> [module-inventory.json] [mk-flake-options.json] [lib-traefik.json] [apps.json]",
  );
  process.exit(1);
}

interface NixSpecial {
  _type: "special";
  kind: "function" | "derivation" | "complex" | "error";
  name?: string;
}

interface NixLiteral {
  _type: "literalExpression" | "literalMD";
  text?: string;
}

interface NixOption {
  declarations: string[];
  description?: string;
  type?: string;
  default?: NixSpecial | NixLiteral | unknown;
  defaultText?: NixSpecial | NixLiteral | unknown;
  example?: NixSpecial | NixLiteral | unknown;
  readOnly?: boolean;
  hasDefault?: boolean;
  loc?: string[];
}

interface SpecialEntry {
  name: string;
  type: string;
  description: string;
  example?: string;
  snippet?: string;
  readOnly?: boolean;
  declarations: string[];
}

interface ModuleOption {
  name: string;
  type: string;
  default?: string;
  defaultText?: string;
  description: string;
  example?: string;
  snippet?: string;
  required?: boolean;
  readOnly: boolean;
  declarations: string[];
}

interface ModuleData {
  modulePath: string;
  category: string;
  name: string;
  options: ModuleOption[];
}

interface IndexEntry {
  modulePath: string;
  category: string;
  name: string;
  optionCount: number;
  options: { name: string; type: string; description: string }[];
}

const rawOptions: Record<string, NixOption> = JSON.parse(
  readFileSync(optionsJsonPath, "utf-8"),
);
const moduleInventory: string[] = moduleInventoryPath
  ? JSON.parse(readFileSync(moduleInventoryPath, "utf-8"))
  : [];

function declarationToModulePath(decl: string): string | null {
  const match = decl.match(
    /^modules\/(chips|shared|nixos|nix-darwin|home-manager)\/(.+)\.nix$/,
  );
  if (match) {
    return `${match[1]}/${match[2]}`;
  }
  return null;
}

function extractCategory(modulePath: string): string {
  const parts = modulePath.split("/");
  if (parts[0] === "chips" && parts.length >= 2) {
    return `chips/${parts[1]}`;
  }
  return parts[0];
}

function extractModuleName(modulePath: string): string {
  const parts = modulePath.split("/");
  return parts[parts.length - 1] ?? modulePath;
}

function isSpecial(val: unknown): val is NixSpecial {
  return (
    typeof val === "object" &&
    val !== null &&
    "_type" in val &&
    (val as { _type: string })._type === "special"
  );
}

function isLiteral(val: unknown): val is NixLiteral {
  return (
    typeof val === "object" &&
    val !== null &&
    "_type" in val &&
    ((val as { _type: string })._type === "literalExpression" ||
      (val as { _type: string })._type === "literalMD")
  );
}

const SPECIAL_DISPLAY: Record<NixSpecial["kind"], string> = {
  function: "«function»",
  derivation: "«derivation»",
  complex: "«complex»",
  error: "«error»",
};

const SENTINEL_STRINGS = new Set([
  "«function»",
  "«derivation»",
  "«complex»",
  "«error»",
  "‹name›",
  "<value>",
]);

function escapeNixString(s: string): string {
  return `"${s
    .replace(/\\/g, "\\\\")
    .replace(/"/g, '\\"')
    .replace(/\$\{/g, "\\${")
    .replace(/\n/g, "\\n")
    .replace(/\r/g, "\\r")
    .replace(/\t/g, "\\t")}"`;
}

function formatNixAttrKey(key: string): string {
  return /^[A-Za-z_][A-Za-z0-9_'-]*$/.test(key) ? key : escapeNixString(key);
}

function toNixExpression(val: unknown, depth = 0): string | undefined {
  if (val === undefined) return undefined;
  if (val === null) return "null";
  if (typeof val === "boolean" || typeof val === "number") return String(val);

  if (typeof val === "string") {
    if (SENTINEL_STRINGS.has(val.trim())) return undefined;
    return escapeNixString(val);
  }

  if (isSpecial(val)) return undefined;

  if (isLiteral(val)) {
    if (val._type === "literalExpression" && val.text) {
      const trimmed = val.text.trim();
      return SENTINEL_STRINGS.has(trimmed) ? undefined : trimmed;
    }
    return undefined;
  }

  if (Array.isArray(val)) {
    if (val.length === 0) return "[]";
    const items: string[] = [];
    for (const item of val) {
      const expr = toNixExpression(item, depth + 1);
      if (expr === undefined) return undefined;
      items.push(expr);
    }
    const joined = `[ ${items.join(" ")} ]`;
    if (joined.length <= 72 || depth > 0) return joined;
    return `[\n${items.map((item) => `  ${item}`).join("\n")}\n]`;
  }

  if (typeof val === "object") {
    const entries = Object.entries(val as Record<string, unknown>);
    if (entries.length === 0) return "{}";
    const rendered: string[] = [];
    for (const [k, v] of entries) {
      const expr = toNixExpression(v, depth + 1);
      if (expr === undefined) return undefined;
      rendered.push(`${formatNixAttrKey(k)} = ${expr};`);
    }
    const inline = `{ ${rendered.join(" ")} }`;
    if (inline.length <= 72 || depth > 0) return inline;
    return `{\n${rendered.map((line) => `  ${line}`).join("\n")}\n}`;
  }

  return undefined;
}

function formatDisplayValue(val: unknown): string | undefined {
  if (val === undefined) return undefined;
  if (val === null) return "null";
  if (isSpecial(val)) {
    if (val.kind === "derivation" && val.name) {
      return `«derivation ${val.name}»`;
    }
    return SPECIAL_DISPLAY[val.kind];
  }
  if (isLiteral(val)) {
    if (!val.text) return undefined;
    return val._type === "literalMD"
      ? cleanDescription(val.text)
      : val.text.trim();
  }
  if (typeof val === "boolean" || typeof val === "number") return String(val);
  if (typeof val === "string") return val;

  const nixExpr = toNixExpression(val);
  if (nixExpr !== undefined) return nixExpr;

  try {
    return JSON.stringify(val);
  } catch {
    return undefined;
  }
}

function fallbackNixValueForType(typeStr: string): string {
  const t = typeStr.toLowerCase();
  if (t.startsWith("null or ")) return "null";
  if (t.includes("boolean")) return "true";
  if (t.includes("port") || t.includes("integer") || t.includes("number")) {
    return "0";
  }
  if (t.startsWith("list of ")) return "[]";
  if (t.startsWith("attribute set") || t.includes("submodule")) return "{}";
  if (t === "package") return "pkgs.hello";
  if (t.includes("one of ")) {
    const match = typeStr.match(/one of ("[^"]+")/);
    if (match?.[1]) return match[1];
  }
  if (t.includes("path")) return "./.";
  return '""';
}

function buildOptionSnippet(
  name: string,
  opt: NixOption,
  typeStr: string,
): string | undefined {
  if (opt.readOnly) return undefined;

  const pkgExpr =
    typeStr === "package" &&
    typeof opt.defaultText === "string" &&
    /^pkgs\.[A-Za-z0-9_.-]+$/.test(opt.defaultText.trim())
      ? opt.defaultText.trim()
      : undefined;

  const rhs =
    toNixExpression(opt.example) ??
    toNixExpression(opt.default) ??
    (isLiteral(opt.defaultText) && opt.defaultText._type === "literalExpression"
      ? toNixExpression(opt.defaultText)
      : undefined) ??
    pkgExpr ??
    fallbackNixValueForType(typeStr);

  return `${name} = ${rhs};`;
}

export function cleanDescription(desc?: string): string {
  if (!desc) return "";

  return desc
    .replace(
      /<citerefentry>\s*<refentrytitle>(.*?)<\/refentrytitle>\s*<manvolnum>(.*?)<\/manvolnum>\s*<\/citerefentry>/gs,
      "`$1($2)`",
    )
    .replace(
      /<link\s+xlink:href="([^"]+)"\s*>(.*?)<\/link>/gs,
      (_m, url: string, text: string) =>
        text.trim() ? `[${text.trim()}](${url})` : `<${url}>`,
    )
    .replace(/<link\s+xlink:href="([^"]+)"\s*\/>/g, "<$1>")
    .replace(
      /<ulink\s+url="([^"]+)"\s*>(.*?)<\/ulink>/gs,
      (_m, url: string, text: string) =>
        text.trim() ? `[${text.trim()}](${url})` : `<${url}>`,
    )
    .replace(/<(programlisting|screen)>(.*?)<\/\1>/gs, "\n```\n$2\n```\n")
    .replace(
      /<(literal|option|varname|filename|command|envar|package|function|replaceable)>(.*?)<\/\1>/gs,
      "`$2`",
    )
    .replace(/<emphasis\s+role="(?:strong|bold)">(.*?)<\/emphasis>/gs, "**$1**")
    .replace(/<emphasis>(.*?)<\/emphasis>/gs, "*$1*")
    .replace(/<listitem>(.*?)<\/listitem>/gs, (_m, body: string) => {
      const cleaned = body.replace(/<\/?para>/g, "").trim();
      return `- ${cleaned}\n`;
    })
    .replace(
      /<\/?(?:itemizedlist|orderedlist|note|warning|tip|important)>/g,
      "\n",
    )
    .replace(/<para>(.*?)<\/para>/gs, "$1\n\n")
    .replace(/<\/?para>/g, "\n\n")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
}

function toModuleOption(name: string, optionData: NixOption): ModuleOption {
  const typeStr = optionData.type || "unknown";
  const defaultText = formatDisplayValue(optionData.defaultText);
  const rawDefault = formatDisplayValue(optionData.default);
  const isSpecialDefault =
    optionData.default !== undefined && isSpecial(optionData.default);
  const resolvedDefault =
    rawDefault !== undefined && (!isSpecialDefault || defaultText === undefined)
      ? rawDefault
      : defaultText;

  return {
    name,
    type: typeStr,
    default: resolvedDefault,
    defaultText:
      defaultText !== undefined && defaultText !== resolvedDefault
        ? defaultText
        : undefined,
    description: cleanDescription(optionData.description),
    example: formatDisplayValue(optionData.example),
    snippet: buildOptionSnippet(name, optionData, typeStr),
    required: optionData.hasDefault === false ? true : undefined,
    readOnly: optionData.readOnly || false,
    declarations: optionData.declarations || [],
  };
}

// Group options by declaring module
const moduleMap = new Map<string, ModuleOption[]>();

for (const modulePath of [...new Set(moduleInventory)].sort()) {
  moduleMap.set(modulePath, []);
}

for (const [optionName, optionData] of Object.entries(rawOptions)) {
  let targetModule: string | null = null;

  for (const decl of optionData.declarations) {
    const modPath = declarationToModulePath(decl);
    if (modPath) {
      targetModule = modPath;
      break;
    }
  }

  if (!targetModule) continue;

  const option = toModuleOption(optionName, optionData);
  const bucket = moduleMap.get(targetModule);
  if (bucket) {
    bucket.push(option);
  } else {
    moduleMap.set(targetModule, [option]);
  }
}

for (const options of moduleMap.values()) {
  options.sort((a, b) => a.name.localeCompare(b.name));
}

const indexEntries: IndexEntry[] = [];

function writeModuleFiles(
  mod: ModuleData,
  options?: { sourceLabel?: string; intro?: string; title?: string },
) {
  const jsonPath = join(outputDir, `${mod.modulePath}.json`);
  mkdirSync(dirname(jsonPath), { recursive: true });
  writeFileSync(jsonPath, JSON.stringify(mod, null, 2));

  const mdPath = join(outputDir, `${mod.modulePath}.md`);
  writeFileSync(mdPath, generateMarkdown(mod, options));

  indexEntries.push({
    modulePath: mod.modulePath,
    category: mod.category,
    name: mod.name,
    optionCount: mod.options.length,
    options: mod.options.map((o) => ({
      name: o.name,
      type: o.type,
      description: o.description.slice(0, 200),
    })),
  });
}

for (const [modulePath, options] of moduleMap.entries()) {
  writeModuleFiles({
    modulePath,
    category: extractCategory(modulePath),
    name: extractModuleName(modulePath),
    options,
  });
}

// Generate lib/mkFlake
const resolvedMkFlakePath =
  mkFlakeOptionsPath ?? join(outputDir, "lib/mkFlake.json");
if (existsSync(resolvedMkFlakePath)) {
  const mkFlakeRaw = JSON.parse(readFileSync(resolvedMkFlakePath, "utf-8")) as
    | ModuleData
    | Record<string, NixOption>;

  let mkFlakeOptions: ModuleOption[];
  if ("options" in mkFlakeRaw && Array.isArray(mkFlakeRaw.options)) {
    mkFlakeOptions = mkFlakeRaw.options;
  } else {
    mkFlakeOptions = Object.entries(mkFlakeRaw as Record<string, NixOption>)
      .map(([name, info]) => toModuleOption(name, info))
      .sort((a, b) => {
        const aReq = Boolean(a.required);
        const bReq = Boolean(b.required);
        if (aReq !== bReq) return aReq ? -1 : 1;
        return a.name.localeCompare(b.name);
      });
  }

  writeModuleFiles(
    {
      modulePath: "lib/mkFlake",
      category: "lib",
      name: "mkFlake",
      options: mkFlakeOptions,
    },
    {
      title: "lib.mkFlake",
      sourceLabel: "lib/flakeOptions.nix",
      intro:
        "The `lib.mkFlake` function is the main entry point for nix-chips. It takes constructor context and typed configuration for your project's flake outputs.",
    },
  );
}

// Generate lib/traefik
if (libTraefikPath && existsSync(libTraefikPath)) {
  const entries: SpecialEntry[] = JSON.parse(
    readFileSync(libTraefikPath, "utf-8"),
  );
  const options: ModuleOption[] = entries
    .map((e) => ({
      name: e.name,
      type: e.type,
      description: cleanDescription(e.description),
      example: e.example,
      snippet: e.snippet,
      readOnly: e.readOnly ?? true,
      declarations: e.declarations,
    }))
    .sort((a, b) => a.name.localeCompare(b.name));

  writeModuleFiles(
    {
      modulePath: "lib/traefik",
      category: "lib",
      name: "traefik",
      options,
    },
    {
      title: "lib.traefik",
      sourceLabel: "lib/traefik.nix",
      intro:
        "Traefik routing helper functions exported on `chips.lib.traefik`.",
    },
  );
}

// Generate apps
if (appsPath && existsSync(appsPath)) {
  const entries: SpecialEntry[] = JSON.parse(readFileSync(appsPath, "utf-8"));
  const options: ModuleOption[] = entries
    .map((e) => ({
      name: e.name,
      type: e.type,
      description: cleanDescription(e.description),
      example: e.example,
      snippet: e.snippet,
      readOnly: e.readOnly ?? true,
      declarations: e.declarations,
    }))
    .sort((a, b) => a.name.localeCompare(b.name));

  writeModuleFiles(
    {
      modulePath: "apps",
      category: "apps",
      name: "apps",
      options,
    },
    {
      title: "apps",
      sourceLabel: "apps/*.nix",
      intro:
        "Runnable flake apps provided by nix-chips via `nix run github:jasonrm/nix-chips#<app>`.",
    },
  );
}

indexEntries.sort((a, b) => a.modulePath.localeCompare(b.modulePath));

writeFileSync(
  join(outputDir, "_index.json"),
  JSON.stringify(indexEntries, null, 2),
);
writeFileSync(
  join(outputDir, "_index.md"),
  generateIndexMarkdown(indexEntries),
);

console.log(`Generated ${indexEntries.length} module docs`);

function generateMarkdown(
  mod: ModuleData,
  opts?: { sourceLabel?: string; intro?: string; title?: string },
): string {
  const lines: string[] = [];
  lines.push(`# ${opts?.title ?? mod.modulePath}`);
  lines.push("");
  if (opts?.intro) {
    lines.push(opts.intro);
    lines.push("");
  }
  lines.push(
    `**Category:** ${mod.category} | **Source:** \`${opts?.sourceLabel ?? `modules/${mod.modulePath}.nix`}\``,
  );
  lines.push("");
  lines.push("## Options");
  lines.push("");

  for (const opt of mod.options) {
    lines.push(`### \`${opt.name}\``);
    lines.push("");
    lines.push(`- **Type:** ${opt.type}`);
    if (opt.required) {
      lines.push("- **Required**");
    }
    if (opt.default !== undefined) {
      lines.push(`- **Default:** \`${opt.default}\``);
    }
    if (opt.defaultText !== undefined) {
      lines.push(`- **Default text:** ${opt.defaultText}`);
    }
    if (opt.readOnly && !opt.required) {
      lines.push("- **Read only**");
    }
    if (opt.description) {
      lines.push(`- **Description:** ${opt.description}`);
    }
    if (opt.example !== undefined) {
      lines.push(`- **Example:** \`${opt.example}\``);
    }
    lines.push("");
  }

  return lines.join("\n");
}

function generateIndexMarkdown(entries: IndexEntry[]): string {
  const lines: string[] = [];
  lines.push("# nix-chips Module Reference");
  lines.push("");
  lines.push("Auto-generated documentation for all nix-chips modules.");
  lines.push("");

  const categories = new Map<string, IndexEntry[]>();
  for (const entry of entries) {
    const existing = categories.get(entry.category);
    if (existing) {
      existing.push(entry);
    } else {
      categories.set(entry.category, [entry]);
    }
  }

  for (const [category, mods] of categories.entries()) {
    lines.push(`## ${category}`);
    lines.push("");
    for (const mod of mods) {
      lines.push(
        `- [${mod.name}](${mod.modulePath}.md) (${mod.optionCount} options)`,
      );
    }
    lines.push("");
  }

  return lines.join("\n");
}
