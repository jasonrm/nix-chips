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

export interface NomadTlsConfig {
  caCert?: string;
  clientCert?: string;
  clientKey?: string;
  skipVerify?: boolean;
}

export interface ResolveTokenOptions {
  explicitToken?: string;
  authMethod?: string;
  nomadAddr: string;
  tokenCache?: string;
  fetchImpl?: typeof fetch;
  tls?: NomadTlsConfig;
  now?: () => number;
}

interface CachedTokenRecord {
  SecretID: string;
  ExpirationTime?: string;
}

const TOKEN_MARGIN_MS = 15 * 60 * 1000;
const REDIRECT_URI = "http://localhost:4649/oidc/callback";

export function isValidNomadSecret(value: unknown): value is string {
  return typeof value === "string" && /^[\x21-\x7e]+$/.test(value);
}

export function buildBunTlsInit(tls?: NomadTlsConfig): RequestInit["tls"] {
  if (!tls) return undefined;
  const out: NonNullable<RequestInit["tls"]> = {};
  let hasAny = false;
  if (tls.caCert) {
    out.ca = readFileSync(tls.caCert, "utf8");
    hasAny = true;
  }
  if (tls.clientCert) {
    out.cert = readFileSync(tls.clientCert, "utf8");
    hasAny = true;
  }
  if (tls.clientKey) {
    out.key = readFileSync(tls.clientKey, "utf8");
    hasAny = true;
  }
  if (tls.skipVerify) {
    out.rejectUnauthorized = false;
    hasAny = true;
  }
  return hasAny ? out : undefined;
}

export function readTlsConfigFromEnv(
  env: Record<string, string | undefined>,
): NomadTlsConfig | undefined {
  const caCert = env.NOMAD_CACERT || undefined;
  const clientCert = env.NOMAD_CLIENT_CERT || undefined;
  const clientKey = env.NOMAD_CLIENT_KEY || undefined;
  const skipVerifyRaw = (env.NOMAD_SKIP_VERIFY ?? "").toLowerCase();
  const skipVerify =
    skipVerifyRaw === "1" ||
    skipVerifyRaw === "true" ||
    skipVerifyRaw === "yes";

  if (!caCert && !clientCert && !clientKey && !skipVerify) {
    return undefined;
  }
  return { caCert, clientCert, clientKey, skipVerify };
}

export function resolveTokenCachePath(
  nomadAddr: string,
  tokenCache?: string,
): string {
  const normalizedAddr = nomadAddr.replace(/\/+$/, "");
  const base =
    tokenCache && tokenCache.trim() !== ""
      ? tokenCache.trim()
      : join(homedir(), ".cache", "nix-chips", "nomad-tokens");
  if (base.endsWith(".json")) {
    return base;
  }
  const hash = createHash("sha256")
    .update(normalizedAddr)
    .digest("hex")
    .slice(0, 16);
  return join(base, `${hash}.json`);
}

async function safeNomadAuthFetch(
  fetchImpl: typeof fetch,
  url: string,
  init: RequestInit,
  tlsInit?: RequestInit["tls"],
): Promise<Response> {
  try {
    return await fetchImpl(url, {
      ...init,
      redirect: init.redirect ?? "error",
      signal: init.signal ?? AbortSignal.timeout(15_000),
      ...(tlsInit ? { tls: tlsInit } : {}),
    });
  } catch (error) {
    const label = url.split("?")[0];
    const msg = error instanceof Error ? error.name : "FetchError";
    throw new Error(`Nomad auth request ${label} failed (${msg})`);
  }
}

async function verifyCachedToken(
  baseUrl: string,
  cacheFile: string,
  fetchImpl: typeof fetch,
  now: () => number,
  tlsInit?: RequestInit["tls"],
): Promise<string | null> {
  let cached: CachedTokenRecord;
  try {
    cached = JSON.parse(readFileSync(cacheFile, "utf8")) as CachedTokenRecord;
  } catch {
    return null;
  }

  if (!isValidNomadSecret(cached?.SecretID)) {
    return null;
  }

  if (cached.ExpirationTime) {
    const expiresAt = Date.parse(cached.ExpirationTime);
    if (!Number.isFinite(expiresAt) || expiresAt - now() <= TOKEN_MARGIN_MS) {
      return null;
    }
  }

  const res = await safeNomadAuthFetch(
    fetchImpl,
    `${baseUrl}/v1/acl/token/self`,
    {
      method: "GET",
      headers: { "X-Nomad-Token": cached.SecretID },
      redirect: "error",
    },
    tlsInit,
  );
  return res.ok ? cached.SecretID : null;
}

async function loginWithTsidp(
  baseUrl: string,
  cacheFile: string,
  fetchImpl: typeof fetch,
  tlsInit?: RequestInit["tls"],
): Promise<string> {
  const nonce = randomBytes(32).toString("hex");
  const authUrlRes = await safeNomadAuthFetch(
    fetchImpl,
    `${baseUrl}/v1/acl/oidc/auth-url`,
    {
      method: "PUT",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        AuthMethodName: "tsidp",
        RedirectURI: REDIRECT_URI,
        ClientNonce: nonce,
      }),
      redirect: "error",
    },
    tlsInit,
  );
  if (!authUrlRes.ok) {
    const text = (await authUrlRes.text()).trim();
    throw new Error(
      `Nomad OIDC auth-url failed (${authUrlRes.status}): ${text || authUrlRes.statusText}`,
    );
  }
  const { AuthURL } = (await authUrlRes.json()) as { AuthURL?: string };
  if (!AuthURL) {
    throw new Error("Nomad OIDC auth-url returned no AuthURL.");
  }

  let oidcRes: Response;
  try {
    oidcRes = await fetchImpl(AuthURL, {
      method: "GET",
      redirect: "manual",
      signal: AbortSignal.timeout(15_000),
    });
  } catch (error) {
    const msg = error instanceof Error ? error.message : String(error);
    throw new Error(`tsidp unreachable: ${msg}`);
  }

  const location = oidcRes.headers.get("location") ?? "";
  if (!location.startsWith(`${REDIRECT_URI}?`)) {
    throw new Error(
      `tsidp answered ${oidcRes.status} instead of a login redirect; ensure this host can reach tsidp over the tailnet.`,
    );
  }

  const query = new URL(location).searchParams;
  if (query.has("error")) {
    throw new Error(`tsidp refused login: ${query.get("error")}`);
  }

  const completeRes = await safeNomadAuthFetch(
    fetchImpl,
    `${baseUrl}/v1/acl/oidc/complete-auth`,
    {
      method: "PUT",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        AuthMethodName: "tsidp",
        RedirectURI: REDIRECT_URI,
        ClientNonce: nonce,
        Code: query.get("code") ?? "",
        State: query.get("state") ?? "",
        Iss: query.get("iss") ?? "",
      }),
      redirect: "error",
    },
    tlsInit,
  );
  if (!completeRes.ok) {
    const text = (await completeRes.text()).trim();
    throw new Error(
      `Nomad OIDC complete-auth failed (${completeRes.status}): ${text || completeRes.statusText}`,
    );
  }

  const token = (await completeRes.json()) as CachedTokenRecord;
  if (!isValidNomadSecret(token?.SecretID)) {
    throw new Error("Nomad OIDC complete-auth returned no valid SecretID.");
  }

  const dir = dirname(cacheFile);
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  chmodSync(dir, 0o700);
  const tmpFile = `${cacheFile}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
  try {
    writeFileSync(
      tmpFile,
      JSON.stringify({
        SecretID: token.SecretID,
        ExpirationTime: token.ExpirationTime ?? null,
      }),
      { mode: 0o600 },
    );
    chmodSync(tmpFile, 0o600);
    renameSync(tmpFile, cacheFile);
  } catch (err) {
    rmSync(tmpFile, { force: true });
    throw err;
  }

  return token.SecretID;
}

export async function resolveNomadToken(
  options: ResolveTokenOptions,
): Promise<string | undefined> {
  if (options.explicitToken !== undefined && options.explicitToken !== "") {
    if (!isValidNomadSecret(options.explicitToken)) {
      throw new Error("NOMAD_TOKEN contains invalid characters.");
    }
    return options.explicitToken;
  }

  const method = options.authMethod ?? "none";
  if (method === "none") {
    return undefined;
  }
  if (method !== "tsidp") {
    throw new Error(
      `Unsupported auth method "${method}". Expected "none" or "tsidp".`,
    );
  }

  const baseUrl = options.nomadAddr.replace(/\/+$/, "");
  const cacheFile = resolveTokenCachePath(baseUrl, options.tokenCache);
  const fetchImpl = options.fetchImpl ?? fetch;
  const now = options.now ?? (() => Date.now());
  const tlsInit = buildBunTlsInit(options.tls);

  const cached = await verifyCachedToken(
    baseUrl,
    cacheFile,
    fetchImpl,
    now,
    tlsInit,
  );
  if (cached) {
    return cached;
  }

  return loginWithTsidp(baseUrl, cacheFile, fetchImpl, tlsInit);
}
