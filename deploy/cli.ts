import { parseArgs, USAGE } from "./lib/args.ts";
import {
  detectHostSystem,
  detectWorkspaceInfo,
  inferEnvSlug,
  resolveFlakeRef,
  type WorkspaceInfo,
} from "./lib/context.ts";
import { createNixRunner, type NixDeployEnv, type NixRunner } from "./lib/nix.ts";
import { NomadClient } from "./lib/nomad.ts";
import {
  createArcanumDecryptor,
  resolveVariableItems,
  type DecryptFileFn,
} from "./lib/secrets.ts";
import type { CliOptions, DeployJobMeta, DeployUrl } from "./lib/types.ts";

export interface DeployRuntimeDeps {
  cwd?: string;
  env?: Record<string, string | undefined>;
  hostSystem?: string;
  workspace?: WorkspaceInfo;
  nix?: NixRunner;
  nomadFactory?: (addr: string, token?: string) => NomadClient;
  decryptFile?: DecryptFileFn;
  openUrl?: (url: string) => Promise<void>;
  stdout?: (line: string) => void;
  stderr?: (line: string) => void;
}

function requireNomadAddr(
  opts: CliOptions,
  env: Record<string, string | undefined>,
): string {
  const addr = opts.nomadAddr ?? env.NOMAD_ADDR;
  if (!addr) {
    throw new Error(
      "Nomad address is not configured. Pass --nomad-addr <url> or set NOMAD_ADDR.",
    );
  }
  return addr;
}

function resolveNamespace(
  opts: CliOptions,
  env: Record<string, string | undefined>,
): string {
  return opts.namespace ?? env.NOMAD_NAMESPACE ?? "default";
}

function parseUrlsMeta(meta?: Record<string, string>): DeployUrl[] {
  const raw = meta?.chips_urls;
  if (!raw) return [];
  try {
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? (parsed as DeployUrl[]) : [];
  } catch {
    return [];
  }
}

async function resolveJobAttr(
  nix: NixRunner,
  flakeRef: string,
  hostSystem: string,
  explicitJob: string | undefined,
  envJob: string | undefined,
  nixEnv: NixDeployEnv,
): Promise<string> {
  const chosen = explicitJob ?? envJob;
  if (chosen) return chosen;

  const jobs = await nix.listJobs(flakeRef, hostSystem, nixEnv);
  if (jobs.length === 1) {
    return jobs[0]!;
  }
  if (jobs.length === 0) {
    throw new Error(`No nomadJobs found in ${flakeRef} for ${hostSystem}.`);
  }
  throw new Error(
    `Multiple nomadJobs found (${jobs.join(", ")}). Pass --job <name> or set DEPLOY_JOB.`,
  );
}

function buildNixEnv(
  opts: CliOptions,
  env: Record<string, string | undefined>,
  workspace: WorkspaceInfo,
  envSlug: string,
  namespace: string,
): NixDeployEnv {
  return {
    NIX_CHIPS_DEPLOY_ENV: envSlug,
    NIX_CHIPS_DEPLOY_NAMESPACE: namespace,
    NIX_CHIPS_DEPLOY_BASE_DOMAIN:
      opts.baseDomain ?? env.DEPLOY_BASE_DOMAIN ?? "preview.example.com",
    NIX_CHIPS_DEPLOY_SRC: opts.src ?? workspace.root,
    NIX_CHIPS_DEPLOY_TARGET_SYSTEM:
      opts.targetSystem ?? env.DEPLOY_TARGET_SYSTEM ?? "x86_64-linux",
    NIX_CHIPS_DEPLOY_REV: workspace.rev,
  };
}

async function syncVariables(
  meta: DeployJobMeta,
  nomad: NomadClient,
  decryptFile: DecryptFileFn,
  out: (line: string) => void,
): Promise<void> {
  if (meta.variables.length === 0) return;

  for (const spec of meta.variables) {
    const items = await resolveVariableItems(spec, decryptFile);
    const keyCount = Object.keys(items).length;
    await nomad.putVariable(spec.path, meta.namespace, items);
    out(
      `[secrets] synced ${keyCount} item(s) -> nomad var ${spec.path} (namespace: ${meta.namespace})`,
    );
  }
}

function printUrls(urls: DeployUrl[], out: (line: string) => void): void {
  if (urls.length === 0) return;
  const width = Math.max(...urls.map((u) => u.label.length)) + 2;
  out("");
  for (const { label, url } of urls) {
    out(`  ${`${label}:`.padEnd(width)} ${url}`);
  }
}

export async function runDeployCli(
  argv: string[],
  deps: DeployRuntimeDeps = {},
): Promise<number> {
  const opts = parseArgs(argv);
  const out = deps.stdout ?? ((line: string) => console.log(line));
  const err = deps.stderr ?? ((line: string) => console.error(line));
  const env = deps.env ?? process.env;
  const cwd = deps.cwd ?? process.cwd();

  if (opts.command === "help") {
    out(USAGE.trimEnd());
    return 0;
  }

  const nomadFactory =
    deps.nomadFactory ??
    ((addr: string, token?: string) => new NomadClient({ addr, token }));

  if (opts.command === "ls") {
    const addr = requireNomadAddr(opts, env);
    const namespace = resolveNamespace(opts, env);
    const nomad = nomadFactory(addr, opts.nomadToken ?? env.NOMAD_TOKEN);
    const jobs = await nomad.listJobs(namespace);
    const managed = jobs.filter((j) => j.Meta?.chips_managed === "true");
    const list = managed.length > 0 ? managed : jobs;

    if (opts.json) {
      out(JSON.stringify(list, null, 2));
      return 0;
    }
    if (list.length === 0) {
      out(`No jobs found in namespace "${namespace}".`);
      return 0;
    }
    for (const job of list) {
      const urls = parseUrlsMeta(job.Meta);
      const rev = job.Meta?.chips_rev ? ` (${job.Meta.chips_rev})` : "";
      const primaryUrl = urls[0]?.url ? `  ${urls[0].url}` : "";
      out(`${job.ID.padEnd(32)} ${job.Status.padEnd(10)}${rev}${primaryUrl}`);
    }
    return 0;
  }

  const workspace = deps.workspace ?? detectWorkspaceInfo(cwd);
  const hostSystem = deps.hostSystem ?? detectHostSystem();
  const nix = deps.nix ?? createNixRunner();
  const envSlug = inferEnvSlug(opts.env, workspace);
  const namespace = resolveNamespace(opts, env);
  const flakeRef = resolveFlakeRef(opts.flake, env.DEPLOY_FLAKE, workspace.root);
  const nixEnv = buildNixEnv(opts, env, workspace, envSlug, namespace);

  const jobAttr = await resolveJobAttr(
    nix,
    flakeRef,
    hostSystem,
    opts.job,
    env.DEPLOY_JOB,
    nixEnv,
  );
  const meta = await nix.evalJobMeta(flakeRef, hostSystem, jobAttr, nixEnv);

  if (opts.command === "open") {
    const targetUrl = meta.urls[0]?.url;
    if (!targetUrl) {
      throw new Error(`Job "${meta.jobName}" defines no URLs.`);
    }
    if (deps.openUrl) {
      await deps.openUrl(targetUrl);
    } else {
      const opener = process.platform === "darwin" ? "open" : "xdg-open";
      Bun.spawn([opener, targetUrl], { stdout: "ignore", stderr: "ignore" });
    }
    out(`Opened ${targetUrl}`);
    return 0;
  }

  const addr = requireNomadAddr(opts, env);
  const nomad = nomadFactory(addr, opts.nomadToken ?? env.NOMAD_TOKEN);

  if (opts.command === "rm") {
    await nomad.stopJob(meta.jobName, meta.namespace, true);
    out(`Stopped and purged job "${meta.jobName}" (namespace: ${meta.namespace})`);
    for (const v of meta.variables) {
      if (v.purgeOnRemove) {
        await nomad.deleteVariable(v.path, meta.namespace);
        out(`Deleted Nomad variable ${v.path}`);
      }
    }
    return 0;
  }

  if (opts.command === "logs") {
    const allocs = await nomad.getJobAllocations(meta.jobName, meta.namespace);
    const active =
      allocs.find((a) => a.ClientStatus === "running") ??
      allocs.sort((a, b) => (b.CreateTime ?? 0) - (a.CreateTime ?? 0))[0];
    if (!active) {
      throw new Error(
        `No allocations found for job "${meta.jobName}" in namespace "${meta.namespace}".`,
      );
    }
    const taskName =
      opts.task ?? Object.keys(active.TaskStates ?? {})[0] ?? undefined;
    if (!taskName) {
      throw new Error(`Allocation ${active.ID.slice(0, 8)} has no tasks.`);
    }
    await nomad.readTaskLogs(active.ID, taskName, {
      stderr: opts.stderr,
      follow: opts.follow,
      onChunk: (chunk) => process.stdout.write(chunk),
    });
    return 0;
  }

  const decryptFile =
    deps.decryptFile ??
    createArcanumDecryptor(opts.arcanumIdentity ?? env.ARCANUM_IDENTITY);

  if (opts.command === "secrets-sync") {
    if (meta.variables.length === 0) {
      out(`Job "${meta.jobName}" declares no Arcanum-backed Nomad variables.`);
      return 0;
    }
    await syncVariables(meta, nomad, decryptFile, out);
    return 0;
  }

  // Default command: `deploy` (`run`)
  const startedAt = Date.now();
  const targetHost =
    opts.targetHost ?? env.DEPLOY_TARGET_HOST ?? meta.targetHost ?? null;
  const localArtifactNames = Object.keys(meta.localArtifacts);
  const localStorePaths = Object.values(meta.localArtifacts)
    .map((d) => d.storePath)
    .filter((p): p is string => Boolean(p));
  const targetAttrs = meta.targetDerivations.map((d) => d.attr);

  if (opts.dryRun) {
    const plan = await nomad.planJob(meta.job, meta.namespace);
    if (opts.json) {
      out(JSON.stringify({ meta, plan }, null, 2));
      return 0;
    }
    out(`Dry run for ${meta.jobName} (namespace: ${meta.namespace})`);
    out(`  flake:            ${flakeRef}#${jobAttr}`);
    out(`  target host:      ${targetHost ?? "(local / none)"}`);
    out(`  local artifacts:  ${localArtifactNames.join(", ") || "(none)"}`);
    out(`  target packages:  ${targetAttrs.length}`);
    out(`  nomad variables:  ${meta.variables.map((v) => v.path).join(", ") || "(none)"}`);
    out(`  nomad plan diff:  ${plan.Diff?.Type ?? "unknown"}`);
    printUrls(meta.urls, out);
    return 0;
  }

  out(
    `Deploying ${meta.jobName} (env: ${meta.env}, namespace: ${meta.namespace})`,
  );

  // Run local builds, remote target realizations, and secret sync concurrently.
  const tasks: Promise<void>[] = [];

  if (!opts.skipBuild) {
    if (localArtifactNames.length > 0) {
      tasks.push(
        (async () => {
          out(
            `[build:local] building ${localArtifactNames.join(", ")} on ${hostSystem}...`,
          );
          await nix.buildLocalArtifacts(
            flakeRef,
            hostSystem,
            jobAttr,
            localArtifactNames,
            nixEnv,
          );
          if (targetHost) {
            out(
              `[copy] pushing ${localStorePaths.length} output path(s) -> ${targetHost}...`,
            );
            await nix.copyPathsToTarget(targetHost, localStorePaths);
          }
        })(),
      );
    }

    if (meta.targetDerivations.length > 0 && targetHost) {
      tasks.push(
        (async () => {
          let missingAttrs = targetAttrs;
          if (nix.findMissingTargetPaths) {
            const storePaths = meta.targetDerivations
              .map((d) => d.storePath)
              .filter((p): p is string => Boolean(p));
            const missingSet = new Set(
              await nix.findMissingTargetPaths(targetHost, storePaths),
            );
            missingAttrs = meta.targetDerivations
              .filter((d) => !d.storePath || missingSet.has(d.storePath))
              .map((d) => d.attr);
          }
          if (missingAttrs.length === 0) {
            out(
              `[build:target] ${meta.targetDerivations.length} ${meta.targetSystem} package(s) already present on ${targetHost}`,
            );
            return;
          }
          out(
            `[build:target] realizing ${missingAttrs.length} ${meta.targetSystem} package(s) on ${targetHost}...`,
          );
          await nix.realizeTargetPackages(
            flakeRef,
            hostSystem,
            jobAttr,
            targetHost,
            missingAttrs,
            nixEnv,
          );
        })(),
      );
    }
  }

  if (!opts.skipSecrets && meta.variables.length > 0) {
    tasks.push(syncVariables(meta, nomad, decryptFile, out));
  }

  await Promise.all(tasks);

  out(`[nomad] submitting job ${meta.jobName}...`);
  const runRes = await nomad.runJob(meta.job, meta.namespace);
  if (runRes.Warnings) {
    err(`[nomad] warning: ${runRes.Warnings}`);
  }

  if (!opts.noWait) {
    await nomad.waitForDeployment(meta.jobName, runRes.EvalID, meta.namespace, {
      onEvent: (line) => out(line),
    });
  }

  const elapsedSec = ((Date.now() - startedAt) / 1000).toFixed(1);
  printUrls(meta.urls, out);
  out(`\nDone in ${elapsedSec}s.`);
  return 0;
}

if (import.meta.main) {
  runDeployCli(process.argv.slice(2))
    .then((code) => process.exit(code))
    .catch((error: unknown) => {
      const msg = error instanceof Error ? error.message : String(error);
      console.error(`deploy: ${msg}`);
      process.exit(1);
    });
}
