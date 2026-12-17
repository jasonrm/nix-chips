import { randomBytes } from "node:crypto";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  readFileSync,
  rmSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { StrMap, VariableSpec } from "./types.ts";

const ESC: StrMap = { n: "\n", r: "\r", t: "\t", '"': '"', "\\": "\\" };

export function parseDotEnv(content: string): StrMap {
  const out: StrMap = {};
  for (const raw of content.split(/\r?\n/)) {
    const t = raw.trim();
    if (!t || t.startsWith("#")) continue;
    const line = t.startsWith("export ") ? t.slice(7).trim() : t;
    const eq = line.indexOf("=");
    if (eq <= 0) continue;
    const key = line.slice(0, eq).trim();
    let val = line.slice(eq + 1).trim();
    const q = val[0];
    if (val.length >= 2 && (q === '"' || q === "'") && val.endsWith(q)) {
      val = val.slice(1, -1);
      if (q === '"')
        val = val.replace(/\\([nrt"\\])/g, (_, c: string) => ESC[c] ?? c);
    }
    if (/^[A-Za-z_][A-Za-z0-9_]*$/.test(key)) out[key] = val;
  }
  return out;
}

export type DecryptFileFn = ((agePath: string) => Promise<string>) & {
  clear?: () => void;
};

const activeDirs = new Set<string>();
let bound = false;

function bindCleanup(): void {
  if (bound) return;
  bound = true;
  const onSig = (sig: unknown) => {
    for (const d of activeDirs) rmSync(d, { recursive: true, force: true });
    activeDirs.clear();
    process.exit(sig === "SIGINT" ? 130 : 143);
  };
  process.on("SIGINT", onSig);
  process.on("SIGTERM", onSig);
}

export function createArcanumDecryptor(identity?: string): DecryptFileFn {
  const cache = new Map<string, Promise<string>>();
  const decrypt: DecryptFileFn = (agePath: string) => {
    const hit = cache.get(agePath);
    if (hit) return hit;
    const p = (async () => {
      if (!existsSync(agePath)) {
        throw new Error(`arcanum ciphertext file does not exist: ${agePath}`);
      }
      bindCleanup();
      const id = randomBytes(6).toString("hex");
      const dir = join(tmpdir(), `chips-secret-${process.pid}-${id}`);
      mkdirSync(dir, { recursive: true, mode: 0o700 });
      chmodSync(dir, 0o700);
      activeDirs.add(dir);
      try {
        const out = join(dir, "plaintext");
        const idArgs = identity ? ["--identity", identity] : [];
        const proc = Bun.spawn(
          ["arcanum", "decrypt", ...idArgs, agePath, out],
          {
            stdout: "pipe",
            stderr: "pipe",
          },
        );
        const [, stderr, code] = await Promise.all([
          new Response(proc.stdout).text(),
          new Response(proc.stderr).text(),
          proc.exited,
        ]);
        if (code !== 0 || !existsSync(out)) {
          throw new Error(`arcanum decrypt failed (${code}): ${stderr.trim()}`);
        }
        chmodSync(out, 0o600);
        return readFileSync(out, "utf8");
      } finally {
        activeDirs.delete(dir);
        rmSync(dir, { recursive: true, force: true });
      }
    })();
    cache.set(agePath, p);
    return p;
  };
  decrypt.clear = () => cache.clear();
  return decrypt;
}

export async function resolveVariableItems(
  spec: VariableSpec,
  decryptFile: DecryptFileFn,
): Promise<StrMap> {
  const items: StrMap = {};
  const envCache = new Map<string, StrMap>();
  const load = async (p: string) => {
    const hit = envCache.get(p);
    if (hit) return hit;
    const parsed = parseDotEnv(await decryptFile(p));
    envCache.set(p, parsed);
    return parsed;
  };
  const files = [...(spec.baseFile ? [spec.baseFile] : []), ...spec.envFiles];
  for (const f of files) Object.assign(items, await load(f));
  for (const [k, p] of Object.entries(spec.rawFiles))
    items[k] = await decryptFile(p);
  for (const [outKey, b] of Object.entries(spec.bindings)) {
    const map = await load(b.source);
    const val = map[b.key];
    if (!Object.hasOwn(map, b.key) || val === undefined) {
      throw new Error(
        `Variable "${spec.path}": missing key "${b.key}" in ${b.source}.`,
      );
    }
    items[outKey] = val;
  }
  return Object.assign(items, spec.staticItems);
}

export const areVariableItemsEqual = (
  a: StrMap | null | undefined,
  b: StrMap,
) =>
  Boolean(a) &&
  Object.keys(a ?? {}).length === Object.keys(b).length &&
  Object.keys(b).every((k) => Object.hasOwn(a ?? {}, k) && a?.[k] === b[k]);
