#!/usr/bin/env bun

import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";

const [inputPath, outDir] = process.argv.slice(2);
if (!inputPath || !outDir) {
  console.error("Usage: split-options.ts <docs-input.json> <output-dir>");
  process.exit(1);
}

type NixOpt = {
  declarations: string[];
  description?: string;
  type?: string;
  default?: unknown;
  defaultText?: unknown;
  example?: unknown;
  readOnly?: boolean;
  hasDefault?: boolean;
};
type Opt = ReturnType<typeof toOpt>;
type Doc = {
  modulePath: string;
  category: string;
  name: string;
  options: Opt[];
  title?: string;
  sourceLabel?: string;
  intro?: string;
};
type Input = {
  options: Record<string, NixOpt>;
  moduleInventory: string[];
  mkFlake: Record<string, NixOpt>;
  specialDocs: Doc[];
};

const SENTINELS = new Set(
  "«function»,«derivation»,«complex»,«error»,‹name›,<value>".split(","),
);
const IDENT = /^[A-Za-z_][A-Za-z0-9_'-]*$/;
const tag = (v: unknown) =>
  v && typeof v === "object" ? (v as { _type?: string })._type : "";
const isSpec = (v: unknown): v is { kind: string; name?: string } =>
  tag(v) === "special";
const isLit = (v: unknown): v is { _type: string; text?: string } =>
  tag(v) === "literalExpression" || tag(v) === "literalMD";
const escNix = (s: string) => JSON.stringify(s).replace(/\$\{/g, "\\${");
const wrap = (o: string, c: string, xs: string[], d: number) => {
  if (!xs.length) return o + c;
  const flat = `${o} ${xs.join(" ")} ${c}`;
  return flat.length <= 72 || d > 0
    ? flat
    : `${o}\n${xs.map((x) => `  ${x}`).join("\n")}\n${c}`;
};

function toNix(v: unknown, d = 0): string | undefined {
  if (v === undefined || isSpec(v)) return undefined;
  if (v === null || typeof v === "boolean" || typeof v === "number")
    return String(v);
  if (typeof v === "string")
    return SENTINELS.has(v.trim()) ? undefined : escNix(v);
  if (isLit(v)) {
    const t = v._type === "literalExpression" ? v.text?.trim() : undefined;
    return t && !SENTINELS.has(t) ? t : undefined;
  }
  if (Array.isArray(v)) {
    const xs = v.map((x) => toNix(x, d + 1));
    return xs.includes(undefined)
      ? undefined
      : wrap("[", "]", xs as string[], d);
  }
  if (typeof v === "object") {
    const ls: string[] = [];
    for (const [k, val] of Object.entries(v as Record<string, unknown>)) {
      const e = toNix(val, d + 1);
      if (e === undefined) return undefined;
      ls.push(`${IDENT.test(k) ? k : escNix(k)} = ${e};`);
    }
    return wrap("{", "}", ls, d);
  }
  return undefined;
}

function fmtVal(v: unknown): string | undefined {
  if (v === undefined) return undefined;
  if (v === null || typeof v !== "object") return String(v);
  if (isSpec(v))
    return v.kind === "derivation" && v.name
      ? `«derivation ${v.name}»`
      : `«${v.kind}»`;
  if (isLit(v)) {
    if (!v.text) return undefined;
    return v._type === "literalMD" ? cleanDescription(v.text) : v.text.trim();
  }
  return toNix(v) ?? JSON.stringify(v);
}

function fallbackVal(raw: string): string {
  const t = raw.toLowerCase();
  if (t.startsWith("null or ")) return "null";
  if (t.includes("boolean")) return "true";
  if (/port|integer|number/.test(t)) return "0";
  if (t.startsWith("list of ")) return "[]";
  if (t.startsWith("attribute set") || t.includes("submodule")) return "{}";
  if (t === "package") return "pkgs.hello";
  if (t.includes("one of ")) return raw.match(/one of ("[^"]+")/)?.[1] ?? '""';
  return t.includes("path") ? "./." : '""';
}

export function cleanDescription(desc?: string): string {
  if (!desc) return "";
  return desc
    .replace(
      /<citerefentry>\s*<refentrytitle>(.*?)<\/refentrytitle>\s*<manvolnum>(.*?)<\/manvolnum>\s*<\/citerefentry>/gs,
      "`$1($2)`",
    )
    .replace(
      /<(?:link\s+xlink:href|ulink\s+url)="([^"]+)"\s*>(.*?)<\/(?:link|ulink)>/gs,
      (_, u: string, t: string) =>
        t.trim() ? `[${t.trim()}](${u})` : `<${u}>`,
    )
    .replace(/<link\s+xlink:href="([^"]+)"\s*\/>/g, "<$1>")
    .replace(/<(programlisting|screen)>(.*?)<\/\1>/gs, "\n```\n$2\n```\n")
    .replace(
      /<(literal|option|varname|filename|command|envar|package|function|replaceable)>(.*?)<\/\1>/gs,
      "`$2`",
    )
    .replace(/<emphasis\s+role="(?:strong|bold)">(.*?)<\/emphasis>/gs, "**$1**")
    .replace(/<emphasis>(.*?)<\/emphasis>/gs, "*$1*")
    .replace(
      /<listitem>(.*?)<\/listitem>/gs,
      (_, b: string) => `- ${b.replace(/<\/?para>/g, "").trim()}\n`,
    )
    .replace(
      /<\/?(?:itemizedlist|orderedlist|note|warning|tip|important)>/g,
      "\n",
    )
    .replace(/<\/?para>/g, "\n\n")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
}

function toOpt(name: string, o: NixOpt) {
  const type = o.type || "unknown";
  const dt = fmtVal(o.defaultText);
  const raw = fmtVal(o.default);
  const def = raw !== undefined && (!isSpec(o.default) || !dt) ? raw : dt;
  const s = typeof o.defaultText === "string" ? o.defaultText.trim() : "";
  const pkg =
    type === "package" && /^pkgs\.[A-Za-z0-9_.-]+$/.test(s) ? s : undefined;
  const lit = isLit(o.defaultText) ? toNix(o.defaultText) : undefined;
  const rhs =
    toNix(o.example) ?? toNix(o.default) ?? lit ?? pkg ?? fallbackVal(type);
  return {
    name,
    type,
    default: def,
    defaultText: dt !== def ? dt : undefined,
    description: cleanDescription(o.description),
    example: fmtVal(o.example),
    snippet: o.readOnly ? undefined : `${name} = ${rhs};`,
    required: o.hasDefault === false ? true : undefined,
    readOnly: Boolean(o.readOnly),
    declarations: o.declarations || [],
  };
}

const optMd = (o: Opt) =>
  [
    `### \`${o.name}\`\n\n- **Type:** ${o.type}`,
    o.required && "- **Required**",
    o.default !== undefined && `- **Default:** \`${o.default}\``,
    o.defaultText !== undefined && `- **Default text:** ${o.defaultText}`,
    o.readOnly && !o.required && "- **Read only**",
    o.description && `- **Description:** ${o.description}`,
    o.example !== undefined && `- **Example:** \`${o.example}\``,
  ]
    .filter(Boolean)
    .join("\n");

const byName = (a: Opt, b: Opt) => a.name.localeCompare(b.name);
const input = JSON.parse(readFileSync(inputPath, "utf-8")) as Input;
const toIdx = ({ modulePath, category, name, options }: Doc) => ({
  modulePath,
  category,
  name,
  optionCount: options.length,
  options: options.map((o) => ({
    name: o.name,
    type: o.type,
    description: o.description.slice(0, 200),
  })),
});
const index: ReturnType<typeof toIdx>[] = [];

function writeMod(d: Doc) {
  const base = join(outDir, d.modulePath);
  mkdirSync(dirname(base), { recursive: true });
  writeFileSync(`${base}.json`, JSON.stringify(d, null, 2));
  const src = d.sourceLabel ?? `modules/${d.modulePath}.nix`;
  const pre = `# ${d.title ?? d.modulePath}${d.intro ? `\n\n${d.intro}` : ""}`;
  const body = d.options.map(optMd).join("\n\n");
  writeFileSync(
    `${base}.md`,
    `${pre}\n\n**Category:** ${d.category} | **Source:** \`${src}\`\n\n## Options\n\n${body}\n`,
  );
  index.push(toIdx(d));
}

const modMap = new Map<string, Opt[]>(
  [...new Set(input.moduleInventory)].sort().map((m) => [m, []]),
);
const declRe =
  /^modules\/(chips|shared|nixos|nix-darwin|home-manager)\/(.+)\.nix$/;
for (const [k, v] of Object.entries(input.options)) {
  const m = v.declarations.map((d) => d.match(declRe)).find(Boolean);
  if (!m) continue;
  const p = `${m[1]}/${m[2]}`;
  const b = modMap.get(p) ?? [];
  b.push(toOpt(k, v));
  modMap.set(p, b);
}
for (const [modulePath, opts] of modMap) {
  const p = modulePath.split("/");
  const category = p[0] === "chips" && p.length >= 2 ? `chips/${p[1]}` : p[0];
  writeMod({
    modulePath,
    category,
    name: p.at(-1) ?? modulePath,
    options: opts.sort(byName),
  });
}

const mkOpts = Object.entries(input.mkFlake)
  .map(([n, o]) => toOpt(n, o))
  .sort(
    (a, b) =>
      Number(Boolean(b.required)) - Number(Boolean(a.required)) || byName(a, b),
  );
writeMod({
  modulePath: "lib/mkFlake",
  category: "lib",
  name: "mkFlake",
  title: "lib.mkFlake",
  sourceLabel: "lib/flakeOptions.nix",
  intro:
    "The `lib.mkFlake` function is the main entry point for nix-chips. It takes constructor context and typed configuration for your project's flake outputs.",
  options: mkOpts,
});
for (const d of input.specialDocs) {
  const options = d.options
    .map((e) => ({ ...e, description: cleanDescription(e.description) }))
    .sort(byName);
  writeMod({ ...d, options });
}

index.sort((a, b) => a.modulePath.localeCompare(b.modulePath));
writeFileSync(join(outDir, "_index.json"), JSON.stringify(index, null, 2));
const cats = [...new Set(index.map((e) => e.category))];
const catMd = (c: string) =>
  `## ${c}\n\n${index
    .filter((m) => m.category === c)
    .map((m) => `- [${m.name}](${m.modulePath}.md) (${m.optionCount} options)`)
    .join("\n")}`;
const head =
  "# nix-chips Module Reference\n\nAuto-generated documentation for all nix-chips modules.\n\n";
writeFileSync(
  join(outDir, "_index.md"),
  `${head}${cats.map(catMd).join("\n\n")}\n`,
);
console.log(`Generated ${index.length} module docs`);
