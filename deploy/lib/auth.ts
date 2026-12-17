import { createHash, randomBytes } from "node:crypto";
import {
  chmodSync,
  mkdirSync,
  readFileSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";

export type NomadTlsConfig = {
  caCert?: string;
  clientCert?: string;
  clientKey?: string;
  skipVerify?: boolean;
};

export interface ResolveTokenOptions {
  explicitToken?: string;
  authMethod?: string;
  nomadAddr: string;
  tokenCache?: string;
  fetchImpl?: typeof fetch;
  tls?: NomadTlsConfig;
  now?: () => number;
}

const MARGIN_MS = 15 * 60 * 1000;
const REDIRECT_URI = "http://localhost:4649/oidc/callback";

export const isValidNomadSecret = (v: unknown): v is string =>
  typeof v === "string" && /^[\x21-\x7e]+$/.test(v);

export function buildBunTlsInit(tls?: NomadTlsConfig): RequestInit["tls"] {
  if (!tls) return undefined;
  const out: NonNullable<RequestInit["tls"]> = {};
  if (tls.caCert) out.ca = readFileSync(tls.caCert, "utf8");
  if (tls.clientCert) out.cert = readFileSync(tls.clientCert, "utf8");
  if (tls.clientKey) out.key = readFileSync(tls.clientKey, "utf8");
  if (tls.skipVerify) out.rejectUnauthorized = false;
  return Object.keys(out).length > 0 ? out : undefined;
}

export function readTlsConfigFromEnv(
  env: Record<string, string | undefined>,
): NomadTlsConfig | undefined {
  const cfg: NomadTlsConfig = {
    caCert: env.NOMAD_CACERT || undefined,
    clientCert: env.NOMAD_CLIENT_CERT || undefined,
    clientKey: env.NOMAD_CLIENT_KEY || undefined,
    skipVerify: /^(1|true|yes)$/i.test(env.NOMAD_SKIP_VERIFY ?? ""),
  };
  return cfg.caCert || cfg.clientCert || cfg.clientKey || cfg.skipVerify
    ? cfg
    : undefined;
}

export function resolveTokenCachePath(addr: string, cache?: string): string {
  const base =
    cache?.trim() || join(homedir(), ".cache", "nix-chips", "nomad-tokens");
  if (base.endsWith(".json")) return base;
  const h = createHash("sha256")
    .update(addr.replace(/\/+$/, ""))
    .digest("hex")
    .slice(0, 16);
  return join(base, `${h}.json`);
}

export async function resolveNomadToken(
  opts: ResolveTokenOptions,
): Promise<string | undefined> {
  if (opts.explicitToken) {
    if (!isValidNomadSecret(opts.explicitToken))
      throw new Error("Invalid NOMAD_TOKEN.");
    return opts.explicitToken;
  }
  const method = opts.authMethod ?? "none";
  if (method === "none") return undefined;
  if (method !== "tsidp")
    throw new Error(`Unsupported auth method "${method}".`);

  const base = opts.nomadAddr.replace(/\/+$/, "");
  const cacheFile = resolveTokenCachePath(base, opts.tokenCache);
  const fetchImpl = opts.fetchImpl ?? fetch;
  const tlsInit = buildBunTlsInit(opts.tls);
  const now = opts.now ?? (() => Date.now());

  const nFetch = (path: string, init: RequestInit) =>
    fetchImpl(`${base}${path}`, {
      ...init,
      redirect: "error",
      signal: AbortSignal.timeout(15_000),
      ...(tlsInit ? { tls: tlsInit } : {}),
    }).catch((e) => {
      throw new Error(
        `Nomad auth ${path} failed (${e instanceof Error ? e.name : "err"})`,
      );
    });

  const oidcPut = async <T>(path: string, body: unknown): Promise<T> => {
    const res = await nFetch(path, {
      method: "PUT",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
    });
    if (!res.ok) throw new Error(`Nomad OIDC ${path} failed (${res.status})`);
    return (await res.json()) as T;
  };

  try {
    const c = JSON.parse(readFileSync(cacheFile, "utf8")) as {
      SecretID?: unknown;
      ExpirationTime?: string;
    };
    const exp = c.ExpirationTime ? Date.parse(c.ExpirationTime) : Infinity;
    if (isValidNomadSecret(c.SecretID) && exp - now() > MARGIN_MS) {
      const r = await nFetch("/v1/acl/token/self", {
        method: "GET",
        headers: { "X-Nomad-Token": c.SecretID },
      });
      if (r.ok) return c.SecretID;
    }
  } catch {}

  const nonce = randomBytes(32).toString("hex");
  const { AuthURL } = await oidcPut<{ AuthURL?: string }>(
    "/v1/acl/oidc/auth-url",
    {
      AuthMethodName: "tsidp",
      RedirectURI: REDIRECT_URI,
      ClientNonce: nonce,
    },
  );
  if (!AuthURL) throw new Error("Nomad OIDC auth-url returned no AuthURL.");

  const oidcRes = await fetchImpl(AuthURL, {
    method: "GET",
    redirect: "manual",
    signal: AbortSignal.timeout(15_000),
  }).catch((e) => {
    throw new Error(`tsidp unreachable: ${e instanceof Error ? e.message : e}`);
  });
  const loc = oidcRes.headers.get("location") ?? "";
  if (!loc.startsWith(`${REDIRECT_URI}?`)) {
    throw new Error(`tsidp answered ${oidcRes.status}, expected OIDC redirect`);
  }
  const q = new URL(loc).searchParams;
  if (q.has("error")) throw new Error(`tsidp refused login: ${q.get("error")}`);

  const tok = await oidcPut<{ SecretID?: unknown; ExpirationTime?: string }>(
    "/v1/acl/oidc/complete-auth",
    {
      AuthMethodName: "tsidp",
      RedirectURI: REDIRECT_URI,
      ClientNonce: nonce,
      Code: q.get("code") ?? "",
      State: q.get("state") ?? "",
      Iss: q.get("iss") ?? "",
    },
  );
  if (!isValidNomadSecret(tok.SecretID))
    throw new Error("No valid SecretID from OIDC.");

  const dir = dirname(cacheFile);
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  chmodSync(dir, 0o700);
  const tmp = `${cacheFile}.${process.pid}.${randomBytes(4).toString("hex")}`;
  try {
    writeFileSync(
      tmp,
      JSON.stringify({
        SecretID: tok.SecretID,
        ExpirationTime: tok.ExpirationTime ?? null,
      }),
      { mode: 0o600 },
    );
    chmodSync(tmp, 0o600);
    renameSync(tmp, cacheFile);
  } catch (e) {
    rmSync(tmp, { force: true });
    throw e;
  }
  return tok.SecretID;
}
