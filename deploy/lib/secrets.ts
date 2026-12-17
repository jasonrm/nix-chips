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
import type { VariableSpec } from "./types.ts";

/**
 * Parse a .env file into key/value string pairs.
 * Supports comments, blank lines, optional `export ` prefix, and single/double quotes.
 */
export function parseDotEnv(content: string): Record<string, string> {
  const result: Record<string, string> = {};
  for (const rawLine of content.split(/\r?\n/)) {
    const trimmed = rawLine.trim();
    if (trimmed === "" || trimmed.startsWith("#")) {
      continue;
    }
    const line = trimmed.startsWith("export ")
      ? trimmed.slice("export ".length).trim()
      : trimmed;
    const eqIndex = line.indexOf("=");
    if (eqIndex <= 0) {
      continue;
    }
    const key = line.slice(0, eqIndex).trim();
    let value = line.slice(eqIndex + 1).trim();
    if (
      (value.startsWith('"') && value.endsWith('"') && value.length >= 2) ||
      (value.startsWith("'") && value.endsWith("'") && value.length >= 2)
    ) {
      const quote = value[0];
      value = value.slice(1, -1);
      if (quote === '"') {
        value = value
          .replace(/\\n/g, "\n")
          .replace(/\\r/g, "\r")
          .replace(/\\t/g, "\t")
          .replace(/\\"/g, '"')
          .replace(/\\\\/g, "\\");
      }
    }
    if (/^[A-Za-z_][A-Za-z0-9_]*$/.test(key)) {
      result[key] = value;
    }
  }
  return result;
}

export type DecryptFileFn = ((agePath: string) => Promise<string>) & {
  clear?: () => void;
};

const activeSecretDirs = new Set<string>();
let signalHandlersRegistered = false;

function cleanupActiveSecretDirs(): void {
  for (const dir of activeSecretDirs) {
    try {
      rmSync(dir, { recursive: true, force: true });
    } catch {
      // Best-effort cleanup on signal exit.
    }
  }
  activeSecretDirs.clear();
}

function ensureSignalCleanup(): void {
  if (signalHandlersRegistered) return;
  signalHandlersRegistered = true;
  const onSignal = (sig: unknown) => {
    cleanupActiveSecretDirs();
    const code = sig === "SIGINT" ? 130 : 143;
    process.exit(code);
  };
  process.on("SIGINT", onSignal);
  process.on("SIGTERM", onSignal);
}

export function createArcanumDecryptor(identity?: string): DecryptFileFn {
  const cache = new Map<string, Promise<string>>();

  const decrypt: DecryptFileFn = (agePath: string): Promise<string> => {
    const existing = cache.get(agePath);
    if (existing) {
      return existing;
    }

    const promise = (async () => {
      if (!existsSync(agePath)) {
        throw new Error(`arcanum ciphertext file does not exist: ${agePath}`);
      }
      ensureSignalCleanup();
      const dir = join(
        tmpdir(),
        `chips-deploy-secret-${process.pid}-${randomBytes(6).toString("hex")}`,
      );
      mkdirSync(dir, { recursive: true, mode: 0o700 });
      chmodSync(dir, 0o700);
      activeSecretDirs.add(dir);

      try {
        const outPath = join(dir, "plaintext");
        const args = ["arcanum", "decrypt"];
        if (identity) {
          args.push("--identity", identity);
        }
        args.push(agePath, outPath);

        const proc = Bun.spawn(args, {
          stdout: "pipe",
          stderr: "pipe",
        });
        const [_stdout, stderr, exitCode] = await Promise.all([
          new Response(proc.stdout).text(),
          new Response(proc.stderr).text(),
          proc.exited,
        ]);
        if (exitCode !== 0) {
          throw new Error(
            `arcanum decrypt failed for ${agePath} (exit ${exitCode}): ${stderr.trim()}`,
          );
        }
        if (!existsSync(outPath)) {
          const detail = stderr.trim();
          throw new Error(
            `arcanum decrypt produced no output for ${agePath}${detail ? `: ${detail}` : ""}`,
          );
        }
        chmodSync(outPath, 0o600);
        return readFileSync(outPath, "utf8");
      } finally {
        activeSecretDirs.delete(dir);
        rmSync(dir, { recursive: true, force: true });
      }
    })();

    cache.set(agePath, promise);
    return promise;
  };

  decrypt.clear = () => {
    cache.clear();
  };

  return decrypt;
}

/**
 * Resolve an Arcanum-backed VariableSpec into Nomad Variable items.
 * Never logs or includes decrypted values in error messages.
 */
export async function resolveVariableItems(
  spec: VariableSpec,
  decryptFile: DecryptFileFn,
): Promise<Record<string, string>> {
  const items: Record<string, string> = {};
  const parsedEnvCache = new Map<string, Record<string, string>>();

  const loadEnv = async (agePath: string): Promise<Record<string, string>> => {
    const cached = parsedEnvCache.get(agePath);
    if (cached) {
      return cached;
    }
    const parsed = parseDotEnv(await decryptFile(agePath));
    parsedEnvCache.set(agePath, parsed);
    return parsed;
  };

  if (spec.baseFile) {
    Object.assign(items, await loadEnv(spec.baseFile));
  }

  for (const envFile of spec.envFiles) {
    Object.assign(items, await loadEnv(envFile));
  }

  for (const [itemKey, agePath] of Object.entries(spec.rawFiles)) {
    items[itemKey] = await decryptFile(agePath);
  }

  for (const [outputKey, binding] of Object.entries(spec.bindings)) {
    const envMap = await loadEnv(binding.source);
    const val = envMap[binding.key];
    if (val === undefined || !Object.hasOwn(envMap, binding.key)) {
      throw new Error(
        `Nomad variable "${spec.path}": key "${binding.key}" (for "${outputKey}") not found in ${binding.source}.`,
      );
    }
    items[outputKey] = val;
  }

  for (const [k, v] of Object.entries(spec.staticItems)) {
    items[k] = v;
  }

  return items;
}

export function areVariableItemsEqual(
  a: Record<string, string> | null | undefined,
  b: Record<string, string>,
): boolean {
  if (!a) return false;
  const keysA = Object.keys(a);
  const keysB = Object.keys(b);
  if (keysA.length !== keysB.length) return false;
  for (const k of keysB) {
    if (!Object.hasOwn(a, k) || a[k] !== b[k]) {
      return false;
    }
  }
  return true;
}
