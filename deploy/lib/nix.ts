import type { DeployJobMeta } from "./types.ts";

export type NixDeployEnv = {
  NIX_CHIPS_DEPLOY_ENV: string;
  NIX_CHIPS_DEPLOY_NAMESPACE: string;
  NIX_CHIPS_DEPLOY_BASE_DOMAIN: string;
  NIX_CHIPS_DEPLOY_SRC: string;
  NIX_CHIPS_DEPLOY_TARGET_SYSTEM: string;
  NIX_CHIPS_DEPLOY_REV: string;
};

export interface EvalJobResult {
  jobAttr: string;
  meta: DeployJobMeta;
}

export interface NixRunner {
  listJobs(
    flakeRef: string,
    hostSystem: string,
    env: NixDeployEnv,
  ): Promise<string[]>;
  evalJobMeta(
    flakeRef: string,
    hostSystem: string,
    jobAttr: string,
    env: NixDeployEnv,
  ): Promise<DeployJobMeta>;
  evalSingleJobMeta?(
    flakeRef: string,
    hostSystem: string,
    explicitJob: string | undefined,
    env: NixDeployEnv,
  ): Promise<EvalJobResult>;
  buildLocalArtifacts(
    flakeRef: string,
    hostSystem: string,
    jobAttr: string,
    artifactNames: string[],
    env: NixDeployEnv,
    drvPaths?: string[],
  ): Promise<void>;
  copyPathsToTarget(targetHost: string, storePaths: string[]): Promise<void>;
  findMissingTargetPaths?(
    targetHost: string,
    storePaths: string[],
  ): Promise<string[]>;
  realizeTargetPackages(
    flakeRef: string,
    hostSystem: string,
    jobAttr: string,
    targetHost: string,
    attrs: string[],
    env: NixDeployEnv,
    drvPaths?: string[],
  ): Promise<void>;
}

const ALLOWED_ENV_KEYS = new Set([
  "PATH",
  "HOME",
  "USER",
  "NIX_SSL_CERT_FILE",
  "SSL_CERT_FILE",
  "SSH_AUTH_SOCK",
  "NIX_SSHOPTS",
  "TMPDIR",
]);

/**
 * Filter environment variables passed to Nix subprocesses (especially `--impure`)
 * so sensitive caller variables (NOMAD_TOKEN, ARCANUM_IDENTITY, cloud secrets)
 * are never exposed to Nix expressions.
 */
export function buildAllowedNixEnv(
  baseEnv: Record<string, string | undefined>,
  extraEnv: Partial<Record<string, string>> = {},
): Record<string, string> {
  const result: Record<string, string> = {};
  for (const [key, value] of Object.entries(baseEnv)) {
    if (value === undefined) continue;
    if (ALLOWED_ENV_KEYS.has(key) || key.startsWith("NIX_CHIPS_DEPLOY_")) {
      result[key] = value;
    }
  }
  for (const [key, value] of Object.entries(extraEnv)) {
    if (value === undefined) continue;
    if (ALLOWED_ENV_KEYS.has(key) || key.startsWith("NIX_CHIPS_DEPLOY_")) {
      result[key] = value;
    }
  }
  return result;
}

async function runNixCapture(
  args: string[],
  extraEnv: Partial<Record<string, string>> = {},
): Promise<string> {
  const proc = Bun.spawn(["nix", ...args], {
    stdout: "pipe",
    stderr: "pipe",
    env: buildAllowedNixEnv(process.env, extraEnv),
  });
  const [stdout, stderr, exitCode] = await Promise.all([
    new Response(proc.stdout).text(),
    new Response(proc.stderr).text(),
    proc.exited,
  ]);
  if (exitCode !== 0) {
    throw new Error(
      `nix ${args.slice(0, 3).join(" ")} failed (exit ${exitCode}):\n${stderr.trim()}`,
    );
  }
  return stdout;
}

async function runNixStreaming(
  args: string[],
  extraEnv: Partial<Record<string, string>> = {},
): Promise<void> {
  const proc = Bun.spawn(["nix", ...args], {
    stdout: "inherit",
    stderr: "inherit",
    env: buildAllowedNixEnv(process.env, extraEnv),
  });
  const exitCode = await proc.exited;
  if (exitCode !== 0) {
    throw new Error(
      `nix ${args.slice(0, 3).join(" ")} failed with exit code ${exitCode}`,
    );
  }
}

export function parseMissingTargetPathsOutput(
  stdout: string,
  storePaths: string[],
): string[] | null {
  const trimmed = stdout.trim();
  if (!trimmed) return null;

  let parsed: unknown;
  try {
    parsed = JSON.parse(trimmed);
  } catch {
    return null;
  }

  if (Array.isArray(parsed)) {
    const present = new Set<string>();
    for (const item of parsed) {
      if (
        item &&
        typeof item === "object" &&
        (item as { valid?: boolean }).valid !== false &&
        typeof (item as { path?: unknown }).path === "string"
      ) {
        present.add((item as { path: string }).path);
      }
    }
    return storePaths.filter((p) => !present.has(p));
  }

  if (parsed && typeof parsed === "object") {
    const record = parsed as Record<string, unknown>;
    const infoMap =
      record.info &&
      typeof record.info === "object" &&
      !Array.isArray(record.info)
        ? (record.info as Record<string, unknown>)
        : record;
    return storePaths.filter((p) => infoMap[p] == null);
  }

  return null;
}

function buildContextExpr(env: NixDeployEnv): string {
  const entries = [
    `env = ${JSON.stringify(env.NIX_CHIPS_DEPLOY_ENV)};`,
    `namespace = ${JSON.stringify(env.NIX_CHIPS_DEPLOY_NAMESPACE)};`,
    `baseDomain = ${JSON.stringify(env.NIX_CHIPS_DEPLOY_BASE_DOMAIN)};`,
    `targetSystem = ${JSON.stringify(env.NIX_CHIPS_DEPLOY_TARGET_SYSTEM)};`,
    `rev = ${JSON.stringify(env.NIX_CHIPS_DEPLOY_REV)};`,
  ];
  return `{ ${entries.join(" ")} }`;
}

export function createNixRunner(): NixRunner {
  return {
    async listJobs(flakeRef, hostSystem, env) {
      const attr = `${flakeRef}#legacyPackages.${hostSystem}.nomadJobs`;
      const useImpure = env.NIX_CHIPS_DEPLOY_SRC !== "";
      const args = [
        "eval",
        ...(useImpure ? ["--impure"] : []),
        "--json",
        attr,
        "--apply",
        "builtins.attrNames",
      ];
      const out = await runNixCapture(args, env);
      return JSON.parse(out) as string[];
    },

    async evalJobMeta(flakeRef, hostSystem, jobAttr, env) {
      if (!this.evalSingleJobMeta) {
        throw new Error("evalSingleJobMeta is not implemented.");
      }
      const res = await this.evalSingleJobMeta(
        flakeRef,
        hostSystem,
        jobAttr,
        env,
      );
      return res.meta;
    },

    async evalSingleJobMeta(flakeRef, hostSystem, explicitJob, env) {
      const attr = `${flakeRef}#legacyPackages.${hostSystem}.nomadJobs`;
      const useImpure = env.NIX_CHIPS_DEPLOY_SRC !== "";
      const ctxExpr = buildContextExpr(env);
      const applyExpr = explicitJob
        ? `jobs: let name = ${JSON.stringify(explicitJob)}; in if !(jobs ? \${name}) then { error = "unknown"; available = builtins.attrNames jobs; } else let out = jobs.\${name}; rendered = if out ? withContext then out.withContext ${ctxExpr} else out; in { jobAttr = name; meta = rendered.meta; }`
        : `jobs: let names = builtins.attrNames jobs; in if builtins.length names == 0 then { error = "none"; available = []; } else if builtins.length names > 1 then { error = "multiple"; available = names; } else let name = builtins.head names; out = jobs.\${name}; rendered = if out ? withContext then out.withContext ${ctxExpr} else out; in { jobAttr = name; meta = rendered.meta; }`;

      const args = [
        "eval",
        ...(useImpure ? ["--impure"] : []),
        "--json",
        attr,
        "--apply",
        applyExpr,
      ];
      const out = await runNixCapture(args, env);
      const parsed = JSON.parse(out) as
        | { error: "none" | "multiple" | "unknown"; available: string[] }
        | { jobAttr: string; meta: DeployJobMeta };

      if ("error" in parsed) {
        if (parsed.error === "none") {
          throw new Error(
            `No nomadJobs found in ${flakeRef} for ${hostSystem}.`,
          );
        }
        if (parsed.error === "unknown") {
          throw new Error(
            `Unknown nomadJob "${explicitJob}" in ${flakeRef} (available: ${parsed.available.join(", ") || "none"}).`,
          );
        }
        throw new Error(
          `Multiple nomadJobs found (${parsed.available.join(", ")}). Pass --job <name> or set DEPLOY_JOB.`,
        );
      }
      return parsed;
    },

    async buildLocalArtifacts(
      flakeRef,
      hostSystem,
      jobAttr,
      artifactNames,
      env,
      drvPaths = [],
    ) {
      if (drvPaths.length > 0) {
        const targets = drvPaths.map((d) => `${d}^*`);
        await runNixStreaming(["build", "--no-link", ...targets], env);
        return;
      }
      if (artifactNames.length === 0) return;
      const installables = artifactNames.map(
        (name) =>
          `${flakeRef}#legacyPackages.${hostSystem}.nomadJobs.${jobAttr}.localArtifacts.${name}`,
      );
      const useImpure = env.NIX_CHIPS_DEPLOY_SRC !== "";
      await runNixStreaming(
        [
          "build",
          ...(useImpure ? ["--impure"] : []),
          "--no-link",
          ...installables,
        ],
        env,
      );
    },

    async copyPathsToTarget(targetHost, storePaths) {
      if (storePaths.length === 0) return;
      await runNixStreaming([
        "copy",
        "--to",
        targetHost,
        "--no-check-sigs",
        ...storePaths,
      ]);
    },

    async findMissingTargetPaths(targetHost, storePaths) {
      if (storePaths.length === 0) return [];
      const proc = Bun.spawn(
        ["nix", "path-info", "--store", targetHost, "--json", ...storePaths],
        {
          stdout: "pipe",
          stderr: "pipe",
          env: buildAllowedNixEnv(process.env),
        },
      );
      // Drain stdout and stderr concurrently to avoid pipe deadlocks.
      const [stdout, _stderr, exitCode] = await Promise.all([
        new Response(proc.stdout).text(),
        new Response(proc.stderr).text(),
        proc.exited,
      ]);
      const parsed = parseMissingTargetPathsOutput(stdout, storePaths);
      if (parsed !== null) {
        return parsed;
      }
      if (exitCode !== 0) {
        return storePaths;
      }
      return storePaths;
    },

    async realizeTargetPackages(
      flakeRef,
      hostSystem,
      jobAttr,
      targetHost,
      attrs,
      env,
      drvPaths = [],
    ) {
      if (drvPaths.length > 0) {
        const targets = drvPaths.map((d) => `${d}^*`);
        await runNixStreaming(
          [
            "build",
            "--eval-store",
            "auto",
            "--store",
            targetHost,
            "--no-link",
            ...targets,
          ],
          env,
        );
        return;
      }
      if (attrs.length === 0) return;
      const installables = attrs.map(
        (attr) =>
          `${flakeRef}#legacyPackages.${hostSystem}.nomadJobs.${jobAttr}.targetPackages.${attr}`,
      );
      const useImpure = env.NIX_CHIPS_DEPLOY_SRC !== "";
      await runNixStreaming(
        [
          "build",
          ...(useImpure ? ["--impure"] : []),
          "--eval-store",
          "auto",
          "--store",
          targetHost,
          "--no-link",
          ...installables,
        ],
        env,
      );
    },
  };
}
