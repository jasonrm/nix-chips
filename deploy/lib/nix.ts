import type { DeployJobMeta, StrMap } from "./types.ts";

export type NixDeployEnv = {
  NIX_CHIPS_DEPLOY_ENV: string;
  NIX_CHIPS_DEPLOY_NAMESPACE: string;
  NIX_CHIPS_DEPLOY_BASE_DOMAIN: string;
  NIX_CHIPS_DEPLOY_SRC: string;
  NIX_CHIPS_DEPLOY_TARGET_SYSTEM: string;
  NIX_CHIPS_DEPLOY_REV: string;
};

export type EvalJobResult = { jobAttr: string; meta: DeployJobMeta };

export interface NixRunner {
  evalJob(
    ref: string,
    sys: string,
    job: string | undefined,
    env: NixDeployEnv,
  ): Promise<EvalJobResult>;
  buildLocal(
    ref: string,
    sys: string,
    job: string,
    names: string[],
    env: NixDeployEnv,
    drvs?: string[],
  ): Promise<void>;
  copyToTarget(host: string, paths: string[]): Promise<void>;
  findMissingTargetPaths?(host: string, paths: string[]): Promise<string[]>;
  realizeTarget(
    ref: string,
    sys: string,
    job: string,
    host: string,
    attrs: string[],
    env: NixDeployEnv,
    drvs?: string[],
  ): Promise<void>;
}

const ALLOWED = new Set([
  "PATH",
  "HOME",
  "USER",
  "NIX_SSL_CERT_FILE",
  "SSL_CERT_FILE",
  "SSH_AUTH_SOCK",
  "NIX_SSHOPTS",
  "TMPDIR",
]);

export function buildAllowedNixEnv(
  base: Record<string, string | undefined>,
  extra: Partial<StrMap> = {},
): StrMap {
  const out: StrMap = {};
  for (const src of [base, extra]) {
    for (const [k, v] of Object.entries(src)) {
      if (
        v !== undefined &&
        (ALLOWED.has(k) || k.startsWith("NIX_CHIPS_DEPLOY_"))
      ) {
        out[k] = v;
      }
    }
  }
  return out;
}

async function runNix(
  args: string[],
  extra: Partial<StrMap> = {},
  capture = false,
) {
  const p = Bun.spawn(["nix", ...args], {
    stdout: capture ? "pipe" : "inherit",
    stderr: capture ? "pipe" : "inherit",
    env: buildAllowedNixEnv(process.env, extra),
  });
  if (!capture) {
    const code = await p.exited;
    if (code !== 0)
      throw new Error(`nix ${args.slice(0, 3).join(" ")} failed (${code})`);
    return "";
  }
  const [stdout, stderr, code] = await Promise.all([
    new Response(p.stdout).text(),
    new Response(p.stderr).text(),
    p.exited,
  ]);
  if (code !== 0)
    throw new Error(`nix ${args[0]} failed (${code}):\n${stderr.trim()}`);
  return stdout;
}

export function parseMissingTargetPathsOutput(
  stdout: string,
  paths: string[],
): string[] | null {
  const t = stdout.trim();
  if (!t) return null;
  let parsed: unknown;
  try {
    parsed = JSON.parse(t);
  } catch {
    return null;
  }
  if (Array.isArray(parsed)) {
    const ok = new Set<string>();
    for (const i of parsed as Array<{
      path?: unknown;
      valid?: boolean;
    } | null>) {
      if (i && i.valid !== false && typeof i.path === "string") ok.add(i.path);
    }
    return paths.filter((p) => !ok.has(p));
  }
  if (parsed && typeof parsed === "object") {
    const r = parsed as Record<string, unknown>;
    const info =
      r.info && typeof r.info === "object" && !Array.isArray(r.info)
        ? (r.info as Record<string, unknown>)
        : r;
    return paths.filter((p) => info[p] == null);
  }
  return null;
}

const impure = (e: NixDeployEnv) =>
  e.NIX_CHIPS_DEPLOY_SRC ? ["--impure"] : [];

async function buildTargets(
  drvs: string[],
  pfx: string,
  names: string[],
  extra: string[],
  env: NixDeployEnv,
) {
  if (drvs.length > 0) {
    await runNix(
      ["build", ...extra, "--no-link", ...drvs.map((d) => `${d}^*`)],
      env,
    );
  } else if (names.length > 0) {
    const targets = names.map((n) => `${pfx}.${n}`);
    await runNix(
      ["build", ...impure(env), ...extra, "--no-link", ...targets],
      env,
    );
  }
}

export function createNixRunner(): NixRunner {
  return {
    async evalJob(ref, sys, job, env) {
      const ctx = `{ env = ${JSON.stringify(env.NIX_CHIPS_DEPLOY_ENV)}; namespace = ${JSON.stringify(env.NIX_CHIPS_DEPLOY_NAMESPACE)}; baseDomain = ${JSON.stringify(env.NIX_CHIPS_DEPLOY_BASE_DOMAIN)}; targetSystem = ${JSON.stringify(env.NIX_CHIPS_DEPLOY_TARGET_SYSTEM)}; rev = ${JSON.stringify(env.NIX_CHIPS_DEPLOY_REV)}; }`;
      const render = `o = jobs.\${name}; r = if o ? withContext then o.withContext ${ctx} else o; in { jobAttr = name; meta = r.meta; }`;
      const apply = job
        ? `jobs: let name = ${JSON.stringify(job)}; in if !(jobs ? \${name}) then { error = "unknown"; available = builtins.attrNames jobs; } else let ${render}`
        : `jobs: let ns = builtins.attrNames jobs; in if builtins.length ns == 0 then { error = "none"; available = []; } else if builtins.length ns > 1 then { error = "multiple"; available = ns; } else let name = builtins.head ns; ${render}`;
      const attr = `${ref}#legacyPackages.${sys}.nomadJobs`;
      const out = await runNix(
        ["eval", ...impure(env), "--json", attr, "--apply", apply],
        env,
        true,
      );
      const res = JSON.parse(out) as
        | { error: string; available: string[] }
        | EvalJobResult;
      if ("error" in res) {
        if (res.error === "none")
          throw new Error(`No nomadJobs in ${ref} (${sys}).`);
        const avail = res.available.join(", ") || "none";
        throw new Error(
          res.error === "unknown"
            ? `Unknown nomadJob "${job}" (${avail}).`
            : `Multiple nomadJobs (${avail}); pass --job.`,
        );
      }
      return res;
    },
    buildLocal(ref, sys, job, names, env, drvs = []) {
      return buildTargets(
        drvs,
        `${ref}#legacyPackages.${sys}.nomadJobs.${job}.localArtifacts`,
        names,
        [],
        env,
      );
    },
    async copyToTarget(host, paths) {
      if (paths.length > 0)
        await runNix(["copy", "--to", host, "--no-check-sigs", ...paths]);
    },
    async findMissingTargetPaths(host, paths) {
      if (paths.length === 0) return [];
      const p = Bun.spawn(
        ["nix", "path-info", "--store", host, "--json", ...paths],
        {
          stdout: "pipe",
          stderr: "pipe",
          env: buildAllowedNixEnv(process.env),
        },
      );
      const [stdout] = await Promise.all([
        new Response(p.stdout).text(),
        new Response(p.stderr).text(),
        p.exited,
      ]);
      return parseMissingTargetPathsOutput(stdout, paths) ?? paths;
    },
    realizeTarget(ref, sys, job, host, attrs, env, drvs = []) {
      const store = ["--eval-store", "auto", "--store", host];
      return buildTargets(
        drvs,
        `${ref}#legacyPackages.${sys}.nomadJobs.${job}.targetPackages`,
        attrs,
        store,
        env,
      );
    },
  };
}
