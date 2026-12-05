import type { DeployJobMeta } from "./types.ts";

export interface NixDeployEnv {
  NIX_CHIPS_DEPLOY_ENV: string;
  NIX_CHIPS_DEPLOY_NAMESPACE: string;
  NIX_CHIPS_DEPLOY_BASE_DOMAIN: string;
  NIX_CHIPS_DEPLOY_SRC: string;
  NIX_CHIPS_DEPLOY_TARGET_SYSTEM: string;
  NIX_CHIPS_DEPLOY_REV: string;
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
  buildLocalArtifacts(
    flakeRef: string,
    hostSystem: string,
    jobAttr: string,
    artifactNames: string[],
    env: NixDeployEnv,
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
  ): Promise<void>;
}

async function runNixCapture(
  args: string[],
  extraEnv: Partial<Record<string, string>> = {},
): Promise<string> {
  const proc = Bun.spawn(["nix", ...args], {
    stdout: "pipe",
    stderr: "pipe",
    env: { ...process.env, ...extraEnv },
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
    env: { ...process.env, ...extraEnv },
  });
  const exitCode = await proc.exited;
  if (exitCode !== 0) {
    throw new Error(
      `nix ${args.slice(0, 3).join(" ")} failed with exit code ${exitCode}`,
    );
  }
}

export function createNixRunner(): NixRunner {
  return {
    async listJobs(flakeRef, hostSystem, env) {
      const attr = `${flakeRef}#legacyPackages.${hostSystem}.nomadJobs`;
      const out = await runNixCapture(
        ["eval", "--impure", "--json", attr, "--apply", "builtins.attrNames"],
        env,
      );
      return JSON.parse(out) as string[];
    },

    async evalJobMeta(flakeRef, hostSystem, jobAttr, env) {
      const attr = `${flakeRef}#legacyPackages.${hostSystem}.nomadJobs.${jobAttr}.meta`;
      const out = await runNixCapture(
        ["eval", "--impure", "--json", attr],
        env,
      );
      return JSON.parse(out) as DeployJobMeta;
    },

    async buildLocalArtifacts(
      flakeRef,
      hostSystem,
      jobAttr,
      artifactNames,
      env,
    ) {
      if (artifactNames.length === 0) return;
      const installables = artifactNames.map(
        (name) =>
          `${flakeRef}#legacyPackages.${hostSystem}.nomadJobs.${jobAttr}.localArtifacts.${name}`,
      );
      await runNixStreaming(
        ["build", "--impure", "--no-link", ...installables],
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
        },
      );
      const [stdout, exitCode] = await Promise.all([
        new Response(proc.stdout).text(),
        proc.exited,
      ]);
      if (exitCode !== 0) {
        return storePaths;
      }
      try {
        const parsed = JSON.parse(stdout) as
          | Record<string, unknown>
          | Array<{ path?: string }>;
        if (Array.isArray(parsed)) {
          const present = new Set(
            parsed.map((item) => item.path).filter((p): p is string => Boolean(p)),
          );
          return storePaths.filter((p) => !present.has(p));
        }
        return storePaths.filter((p) => parsed[p] == null);
      } catch {
        return storePaths;
      }
    },

    async realizeTargetPackages(
      flakeRef,
      hostSystem,
      jobAttr,
      targetHost,
      attrs,
      env,
    ) {
      if (attrs.length === 0) return;
      const installables = attrs.map(
        (attr) =>
          `${flakeRef}#legacyPackages.${hostSystem}.nomadJobs.${jobAttr}.targetPackages.${attr}`,
      );
      await runNixStreaming(
        [
          "build",
          "--impure",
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
