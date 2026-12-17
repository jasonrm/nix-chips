import { parseArgs, USAGE } from "./lib/args.ts";
import { readTlsConfigFromEnv, resolveNomadToken } from "./lib/auth.ts";
import {
  detectHostSystem,
  detectWorkspaceInfo,
  inferEnvSlug,
  resolveFlakeRef,
  type WorkspaceInfo,
} from "./lib/context.ts";
import {
  createNixRunner,
  type NixDeployEnv,
  type NixRunner,
} from "./lib/nix.ts";
import {
  type NomadAllocation,
  NomadClient,
  type NomadJobSummary,
} from "./lib/nomad.ts";
import {
  areVariableItemsEqual,
  createArcanumDecryptor,
  type DecryptFileFn,
  resolveVariableItems,
} from "./lib/secrets.ts";
import type {
  CliOptions,
  DeployJobMeta,
  DeployUrl,
  NomadJobPayload,
} from "./lib/types.ts";

export interface DeployRuntimeDeps {
  cwd?: string;
  env?: Record<string, string | undefined>;
  hostSystem?: string;
  workspace?: WorkspaceInfo;
  nix?: NixRunner;
  nomadFactory?: (addr: string, token?: string) => NomadClient;
  fetchImpl?: typeof fetch;
  decryptFile?: DecryptFileFn;
  openUrl?: (url: string) => Promise<void>;
  onLogChunk?: (chunk: string) => void;
  onExecOutput?: {
    onStdout?: (chunk: string) => void;
    onStderr?: (chunk: string) => void;
  };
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

function parsePurgeVarsMeta(meta?: Record<string, string>): string[] {
  const raw = meta?.chips_purge_vars;
  if (!raw) return [];
  try {
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed)
      ? parsed.filter((p): p is string => typeof p === "string")
      : [];
  } catch {
    return [];
  }
}

function isRemotePureFlake(flakeRef: string): boolean {
  return (
    flakeRef.startsWith("github:") ||
    flakeRef.startsWith("git+") ||
    flakeRef.startsWith("flake:")
  );
}

function buildNixEnv(
  opts: CliOptions,
  env: Record<string, string | undefined>,
  workspace: WorkspaceInfo,
  flakeRef: string,
  envSlug: string,
  namespace: string,
): NixDeployEnv {
  const explicitOrWorkspaceSrc =
    opts.src !== undefined
      ? opts.src
      : isRemotePureFlake(flakeRef)
        ? ""
        : workspace.root;

  return {
    NIX_CHIPS_DEPLOY_ENV: envSlug,
    NIX_CHIPS_DEPLOY_NAMESPACE: namespace,
    NIX_CHIPS_DEPLOY_BASE_DOMAIN:
      opts.baseDomain ?? env.DEPLOY_BASE_DOMAIN ?? "preview.example.com",
    NIX_CHIPS_DEPLOY_SRC: explicitOrWorkspaceSrc,
    NIX_CHIPS_DEPLOY_TARGET_SYSTEM:
      opts.targetSystem ?? env.DEPLOY_TARGET_SYSTEM ?? "x86_64-linux",
    NIX_CHIPS_DEPLOY_REV: workspace.rev,
  };
}

async function resolveSingleJob(
  nix: NixRunner,
  flakeRef: string,
  hostSystem: string,
  explicitJob: string | undefined,
  envJob: string | undefined,
  nixEnv: NixDeployEnv,
): Promise<{ jobAttr: string; meta: DeployJobMeta }> {
  const chosen = explicitJob ?? envJob;
  if (nix.evalSingleJobMeta) {
    return await nix.evalSingleJobMeta(flakeRef, hostSystem, chosen, nixEnv);
  }
  let jobAttr = chosen;
  if (!jobAttr) {
    const jobs = await nix.listJobs(flakeRef, hostSystem, nixEnv);
    if (jobs.length === 1 && jobs[0] !== undefined) {
      jobAttr = jobs[0];
    } else if (jobs.length === 0) {
      throw new Error(`No nomadJobs found in ${flakeRef} for ${hostSystem}.`);
    } else {
      throw new Error(
        `Multiple nomadJobs found (${jobs.join(", ")}). Pass --job <name> or set DEPLOY_JOB.`,
      );
    }
  }
  const meta = await nix.evalJobMeta(flakeRef, hostSystem, jobAttr, nixEnv);
  return { jobAttr, meta };
}

/**
 * Zero-eval job lookup in Nomad by Job.Meta (`chips_managed`, `chips_env`, `chips_job`, `chips_app`)
 * or direct Job.ID match.
 */
async function resolveManagedNomadJob(
  nomad: NomadClient,
  namespace: string,
  envSlug: string,
  explicitEnv: string | undefined,
  jobFilter: string | undefined,
): Promise<NomadJobSummary> {
  const jobs = await nomad.listJobs(namespace);
  const managed = jobs.filter((j) => j.Meta?.chips_managed === "true");

  // Direct Job.ID match when caller passed an explicit job ID (e.g. `deploy logs demo-eng-4120`)
  if (explicitEnv) {
    const direct = managed.find(
      (j) =>
        j.ID === explicitEnv &&
        (!jobFilter ||
          j.Meta?.chips_job === jobFilter ||
          j.Meta?.chips_app === jobFilter),
    );
    if (direct && !managed.some((j) => j.Meta?.chips_env === envSlug)) {
      return direct;
    }
  }

  let matches = managed.filter((j) => j.Meta?.chips_env === envSlug);
  if (jobFilter) {
    matches = matches.filter(
      (j) =>
        j.Meta?.chips_job === jobFilter ||
        j.Meta?.chips_app === jobFilter ||
        j.ID === `${jobFilter}-${envSlug}` ||
        j.ID === jobFilter,
    );
  }

  if (matches.length === 1 && matches[0] !== undefined) {
    return matches[0];
  }

  if (matches.length > 1) {
    throw new Error(
      `Multiple managed jobs match env "${envSlug}" (${matches.map((m) => m.ID).join(", ")}). Pass --job <name> or set DEPLOY_JOB.`,
    );
  }

  const available = managed.map((j) => j.ID).join(", ") || "none";
  throw new Error(
    `No nix-chips managed job found for env "${envSlug}"${jobFilter ? ` (job "${jobFilter}")` : ""} in namespace "${namespace}". Active managed jobs: ${available}.`,
  );
}

function normalizeUrlPrefixTag(tag: string): string {
  const trimmed = tag.trim().toLowerCase();
  const spaceIdx = trimmed.search(/\s/);
  return spaceIdx >= 0 ? trimmed.slice(0, spaceIdx) : trimmed;
}

function extractUrlPrefixTags(
  job: NomadJobPayload["Job"] | undefined,
): string[] {
  if (!job?.TaskGroups) return [];
  const tags: string[] = [];
  for (const tg of job.TaskGroups) {
    for (const svc of tg.Services ?? []) {
      for (const tag of svc.Tags ?? []) {
        if (tag.toLowerCase().startsWith("urlprefix-")) {
          tags.push(normalizeUrlPrefixTag(tag));
        }
      }
    }
  }
  return tags;
}

async function checkRouteConflicts(
  nomad: NomadClient,
  meta: DeployJobMeta,
): Promise<void> {
  const desiredRoutes = new Set(extractUrlPrefixTags(meta.job.Job));
  if (desiredRoutes.size === 0) return;

  const jobs = await nomad.listJobs(meta.namespace);
  const runningOthers = jobs.filter(
    (j) => j.ID !== meta.jobName && j.Status === "running",
  );
  if (runningOthers.length === 0) return;

  for (const other of runningOthers) {
    const details = await nomad.getJob(other.ID, meta.namespace);
    const otherRoutes = extractUrlPrefixTags(details ?? undefined);
    for (const tag of otherRoutes) {
      if (desiredRoutes.has(tag)) {
        if (other.Meta?.chips_managed === "true") {
          throw new Error(
            `Route conflict in namespace "${meta.namespace}": ${tag} is already registered by running managed job "${other.ID}". Stop that job in namespace "${meta.namespace}" first.`,
          );
        }
        throw new Error(
          `Route conflict in namespace "${meta.namespace}": ${tag} is already registered by unmanaged running job "${other.ID}". Stop or update it via its owning deployment mechanism first.`,
        );
      }
    }
  }
}

interface VariableSyncResult {
  path: string;
  keyCount: number;
  status:
    | "unchanged"
    | "updated"
    | "created"
    | "dry-run-update"
    | "dry-run-create";
}

async function syncVariables(
  meta: DeployJobMeta,
  nomad: NomadClient,
  decryptFile: DecryptFileFn,
  out: (line: string) => void,
  options: { dryRun?: boolean; quiet?: boolean } = {},
): Promise<VariableSyncResult[]> {
  if (meta.variables.length === 0) return [];
  const results: VariableSyncResult[] = [];

  for (const spec of meta.variables) {
    const items = await resolveVariableItems(spec, decryptFile);
    const keyCount = Object.keys(items).length;
    const existing = await nomad.getVariable(spec.path, meta.namespace);

    if (areVariableItemsEqual(existing?.Items, items)) {
      results.push({ path: spec.path, keyCount, status: "unchanged" });
      if (!options.quiet) {
        out(
          `[secrets] unchanged ${keyCount} item(s) -> nomad var ${spec.path} (namespace: ${meta.namespace})`,
        );
      }
      continue;
    }

    if (options.dryRun) {
      const dryStatus = existing ? "dry-run-update" : "dry-run-create";
      results.push({ path: spec.path, keyCount, status: dryStatus });
      if (!options.quiet) {
        out(
          `[secrets] dry-run: would ${existing ? "update" : "create"} ${keyCount} item(s) -> nomad var ${spec.path} (namespace: ${meta.namespace})`,
        );
      }
      continue;
    }

    await nomad.putVariable(spec.path, meta.namespace, items);
    results.push({
      path: spec.path,
      keyCount,
      status: existing ? "updated" : "created",
    });
    if (!options.quiet) {
      out(
        `[secrets] synced ${keyCount} item(s) -> nomad var ${spec.path} (namespace: ${meta.namespace})`,
      );
    }
  }

  return results;
}

function allocGroupName(alloc: NomadAllocation): string {
  if (alloc.TaskGroup) return alloc.TaskGroup;
  const dot = alloc.Name.indexOf(".");
  const bracket = alloc.Name.indexOf("[", dot + 1);
  if (dot >= 0 && bracket > dot) {
    return alloc.Name.slice(dot + 1, bracket);
  }
  return alloc.Name;
}

function selectTargetAllocations(
  allocs: NomadAllocation[],
  opts: { group?: string; task?: string; all?: boolean },
  jobId: string,
  namespace: string,
): NomadAllocation[] {
  let candidates = allocs;
  if (opts.group) {
    candidates = candidates.filter((a) => allocGroupName(a) === opts.group);
  }
  const taskFilter = opts.task;
  if (taskFilter) {
    candidates = candidates.filter(
      (a) => a.TaskStates && Object.hasOwn(a.TaskStates, taskFilter),
    );
  }
  if (candidates.length === 0) {
    throw new Error(
      `No matching allocations found for job "${jobId}" in namespace "${namespace}"${opts.group ? ` (group: ${opts.group})` : ""}${opts.task ? ` (task: ${opts.task})` : ""}.`,
    );
  }

  // Pick running allocs first, else newest per group.
  const byGroup = new Map<string, NomadAllocation[]>();
  for (const a of candidates) {
    const g = allocGroupName(a);
    const list = byGroup.get(g) ?? [];
    list.push(a);
    byGroup.set(g, list);
  }

  const bestPerGroup: NomadAllocation[] = [];
  for (const groupAllocs of byGroup.values()) {
    const sorted = [...groupAllocs].sort(
      (a, b) => (b.CreateTime ?? 0) - (a.CreateTime ?? 0),
    );
    const running = sorted.find((a) => a.ClientStatus === "running");
    const chosen = running ?? sorted[0];
    if (chosen) {
      bestPerGroup.push(chosen);
    }
  }

  if (opts.all) {
    return bestPerGroup;
  }

  const runningFirst = bestPerGroup.find((a) => a.ClientStatus === "running");
  const fallback = bestPerGroup[0];
  if (runningFirst) return [runningFirst];
  if (fallback) return [fallback];
  return [];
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

  const addr = requireNomadAddr(opts, env);
  const namespace = resolveNamespace(opts, env);
  const region = opts.region ?? env.NOMAD_REGION;
  const tls = readTlsConfigFromEnv(env);
  const authMethod = opts.authMethod ?? env.DEPLOY_AUTH_METHOD ?? "none";

  const token = await resolveNomadToken({
    explicitToken: opts.nomadToken ?? env.NOMAD_TOKEN,
    authMethod,
    nomadAddr: addr,
    tokenCache: env.NOMAD_TOKEN_CACHE,
    fetchImpl: deps.fetchImpl,
    tls,
  });

  const nomadFactory =
    deps.nomadFactory ??
    ((nomadAddr: string, nomadToken?: string) =>
      new NomadClient({
        addr: nomadAddr,
        token: nomadToken,
        region,
        tls,
        fetchImpl: deps.fetchImpl,
      }));
  const nomad = nomadFactory(addr, token);

  // Zero-eval `ls`
  if (opts.command === "ls") {
    const jobs = await nomad.listJobs(namespace);
    const list = opts.all
      ? jobs
      : jobs.filter((j) => j.Meta?.chips_managed === "true");

    if (opts.json) {
      out(JSON.stringify(list, null, 2));
      return 0;
    }
    if (list.length === 0) {
      out(
        opts.all
          ? `No jobs found in namespace "${namespace}".`
          : `No nix-chips managed jobs found in namespace "${namespace}". Pass --all to include unmanaged jobs.`,
      );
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
  const envSlug = inferEnvSlug(opts.env, workspace);
  const jobFilter = opts.job ?? env.DEPLOY_JOB;

  // Zero-eval subcommands (`open`, `rm`, `status`, `endpoints`, `logs`, `exec`)
  if (
    opts.command === "open" ||
    opts.command === "rm" ||
    opts.command === "status" ||
    opts.command === "endpoints" ||
    opts.command === "logs" ||
    opts.command === "exec"
  ) {
    const targetJob = await resolveManagedNomadJob(
      nomad,
      namespace,
      envSlug,
      opts.env,
      jobFilter,
    );
    const urls = parseUrlsMeta(targetJob.Meta);

    if (opts.command === "open") {
      const targetUrl = urls[0]?.url;
      if (!targetUrl) {
        throw new Error(`Job "${targetJob.ID}" defines no URLs.`);
      }
      if (opts.json) {
        out(
          JSON.stringify(
            { jobName: targetJob.ID, url: targetUrl, urls },
            null,
            2,
          ),
        );
        return 0;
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

    if (opts.command === "rm") {
      const purgeVars = parsePurgeVarsMeta(targetJob.Meta);
      if (opts.dryRun) {
        if (opts.json) {
          out(
            JSON.stringify(
              {
                dryRun: true,
                jobName: targetJob.ID,
                namespace,
                purgeVariables: purgeVars,
              },
              null,
              2,
            ),
          );
          return 0;
        }
        out(
          `Dry run: would stop and purge job "${targetJob.ID}" (namespace: ${namespace})`,
        );
        for (const v of purgeVars) {
          out(`Dry run: would delete Nomad variable ${v}`);
        }
        return 0;
      }

      await nomad.stopJob(targetJob.ID, namespace, true);
      for (const v of purgeVars) {
        await nomad.deleteVariable(v, namespace);
      }
      if (opts.json) {
        out(
          JSON.stringify(
            {
              dryRun: false,
              jobName: targetJob.ID,
              namespace,
              purgedVariables: purgeVars,
            },
            null,
            2,
          ),
        );
        return 0;
      }
      out(`Stopped and purged job "${targetJob.ID}" (namespace: ${namespace})`);
      for (const v of purgeVars) {
        out(`Deleted Nomad variable ${v}`);
      }
      return 0;
    }

    if (opts.command === "status") {
      const allocs = await nomad.getJobAllocations(targetJob.ID, namespace);
      const filteredAllocs = opts.group
        ? allocs.filter((a) => allocGroupName(a) === opts.group)
        : allocs;
      if (opts.json) {
        out(
          JSON.stringify(
            {
              job: targetJob,
              urls,
              allocations: filteredAllocs,
            },
            null,
            2,
          ),
        );
        return 0;
      }
      out(
        `${targetJob.ID}  status=${targetJob.Status}  namespace=${namespace}${targetJob.Meta?.chips_rev ? `  rev=${targetJob.Meta.chips_rev}` : ""}`,
      );
      if (filteredAllocs.length === 0) {
        out("  (no allocations)");
      } else {
        for (const alloc of filteredAllocs) {
          const group = allocGroupName(alloc);
          out(
            `  alloc ${alloc.ID.slice(0, 8)} [${group}] client=${alloc.ClientStatus} desired=${alloc.DesiredStatus}`,
          );
          for (const [tName, tState] of Object.entries(
            alloc.TaskStates ?? {},
          )) {
            out(
              `    task ${tName}: ${tState.State}${tState.Failed ? " (FAILED)" : ""}`,
            );
          }
        }
      }
      printUrls(urls, out);
      return 0;
    }

    if (opts.command === "endpoints") {
      const registrations = await nomad.getJobServices(targetJob.ID, namespace);
      if (opts.json) {
        out(
          JSON.stringify(
            {
              jobName: targetJob.ID,
              namespace,
              env: targetJob.Meta?.chips_env ?? envSlug,
              urls,
              endpoints: registrations.map((r) => ({
                service: r.ServiceName,
                address: r.Address,
                port: r.Port,
                tags: r.Tags ?? [],
                allocId: r.AllocID ?? null,
              })),
            },
            null,
            2,
          ),
        );
        return 0;
      }
      if (registrations.length === 0) {
        out(
          `No registered services found for job "${targetJob.ID}" (namespace: ${namespace}).`,
        );
      } else {
        for (const svc of registrations) {
          out(`${svc.ServiceName.padEnd(32)} ${svc.Address}:${svc.Port}`);
        }
      }
      printUrls(urls, out);
      return 0;
    }

    if (opts.command === "logs") {
      const allocs = await nomad.getJobAllocations(targetJob.ID, namespace);
      const selected = selectTargetAllocations(
        allocs,
        { group: opts.group, task: opts.task, all: opts.all },
        targetJob.ID,
        namespace,
      );
      const writeChunk =
        deps.onLogChunk ?? ((chunk: string) => process.stdout.write(chunk));

      if (opts.all) {
        const tasksToStream: Array<{ alloc: NomadAllocation; task: string }> =
          [];
        for (const alloc of selected) {
          const names = opts.task
            ? [opts.task]
            : Object.keys(alloc.TaskStates ?? {});
          for (const t of names) {
            tasksToStream.push({ alloc, task: t });
          }
        }
        if (tasksToStream.length === 0) {
          throw new Error(`No tasks found for job "${targetJob.ID}".`);
        }
        const multi = tasksToStream.length > 1;
        await Promise.all(
          tasksToStream.map(({ alloc, task }) => {
            const prefix = `[${allocGroupName(alloc)}/${task}] `;
            return nomad.readTaskLogs(alloc.ID, task, {
              stderr: opts.stderr,
              follow: opts.follow,
              onChunk: (chunk) => {
                if (!multi) {
                  writeChunk(chunk);
                  return;
                }
                const prefixed = chunk
                  .split(/(?<=\n)/)
                  .map((line) => (line.length > 0 ? `${prefix}${line}` : line))
                  .join("");
                writeChunk(prefixed);
              },
            });
          }),
        );
        return 0;
      }

      const active = selected[0];
      if (!active) {
        throw new Error(
          `No matching allocations found for job "${targetJob.ID}".`,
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
        onChunk: writeChunk,
      });
      return 0;
    }

    // `deploy exec`
    if (opts.execCommand.length === 0) {
      throw new Error(
        "Missing command after --. Usage: deploy exec [env] [--task <name>] [--group <name>] -- <cmd...>",
      );
    }
    const allocs = await nomad.getJobAllocations(targetJob.ID, namespace);
    const selected = selectTargetAllocations(
      allocs,
      { group: opts.group, task: opts.task, all: false },
      targetJob.ID,
      namespace,
    );
    const active = selected[0];
    if (!active) {
      throw new Error(
        `No matching allocations found for job "${targetJob.ID}".`,
      );
    }
    const taskName =
      opts.task ?? Object.keys(active.TaskStates ?? {})[0] ?? undefined;
    if (!taskName) {
      throw new Error(`Allocation ${active.ID.slice(0, 8)} has no tasks.`);
    }
    return await nomad.execInAllocation(
      active.ID,
      taskName,
      opts.execCommand,
      namespace,
      deps.onExecOutput,
    );
  }

  // 1-eval paths: `secrets sync` and `deploy` (`run`)
  const hostSystem = deps.hostSystem ?? detectHostSystem();
  const nix = deps.nix ?? createNixRunner();
  const flakeRef = resolveFlakeRef(
    opts.flake,
    env.DEPLOY_FLAKE,
    workspace.root,
  );
  const nixEnv = buildNixEnv(
    opts,
    env,
    workspace,
    flakeRef,
    envSlug,
    namespace,
  );

  const { jobAttr, meta } = await resolveSingleJob(
    nix,
    flakeRef,
    hostSystem,
    opts.job,
    jobFilter,
    nixEnv,
  );

  const decryptFile =
    deps.decryptFile ??
    createArcanumDecryptor(opts.arcanumIdentity ?? env.ARCANUM_IDENTITY);

  if (opts.command === "secrets-sync") {
    if (meta.variables.length === 0) {
      if (opts.json) {
        out(
          JSON.stringify(
            { jobName: meta.jobName, namespace: meta.namespace, results: [] },
            null,
            2,
          ),
        );
      } else {
        out(
          `Job "${meta.jobName}" declares no Arcanum-backed Nomad variables.`,
        );
      }
      return 0;
    }
    const results = await syncVariables(meta, nomad, decryptFile, out, {
      dryRun: opts.dryRun,
      quiet: opts.json,
    });
    if (opts.json) {
      out(
        JSON.stringify(
          {
            dryRun: opts.dryRun,
            jobName: meta.jobName,
            namespace: meta.namespace,
            results,
          },
          null,
          2,
        ),
      );
    }
    return 0;
  }

  // Default command: `deploy` (`run`)
  const startedAt = Date.now();
  const targetHost =
    opts.targetHost ?? env.DEPLOY_TARGET_HOST ?? meta.targetHost ?? null;
  const localArtifactNames = Object.keys(meta.localArtifacts);
  const localDerivations =
    meta.localDerivations ??
    Object.values(meta.localArtifacts).filter((d) => Boolean(d.drvPath));
  const localDrvPaths = localDerivations
    .map((d) => d.drvPath)
    .filter((p): p is string => Boolean(p));
  const localStorePaths = [
    ...new Set([
      ...Object.values(meta.localArtifacts)
        .map((d) => d.storePath)
        .filter((p): p is string => Boolean(p)),
      ...localDerivations
        .map((d) => d.storePath)
        .filter((p): p is string => Boolean(p)),
      ...(meta.localPaths ?? []).map((p) => p.storePath),
    ]),
  ];
  const targetAttrs = meta.targetDerivations.map((d) => d.attr);

  if (opts.dryRun) {
    await checkRouteConflicts(nomad, meta);
    const plan = await nomad.planJob(meta.job, meta.namespace);
    if (opts.json) {
      out(JSON.stringify({ dryRun: true, meta, plan }, null, 2));
      return 0;
    }
    out(`Dry run for ${meta.jobName} (namespace: ${meta.namespace})`);
    out(`  flake:            ${flakeRef}#${jobAttr}`);
    out(`  target host:      ${targetHost ?? "(local / none)"}`);
    out(`  local artifacts:  ${localArtifactNames.join(", ") || "(none)"}`);
    out(`  target packages:  ${targetAttrs.length}`);
    out(
      `  nomad variables:  ${meta.variables.map((v) => v.path).join(", ") || "(none)"}`,
    );
    out(`  nomad plan diff:  ${plan.Diff?.Type ?? "unknown"}`);
    printUrls(meta.urls, out);
    return 0;
  }

  // Pre-flight route conflict check before building or mutating secrets.
  await checkRouteConflicts(nomad, meta);

  if (!opts.json) {
    out(
      `Deploying ${meta.jobName} (env: ${meta.env}, namespace: ${meta.namespace})`,
    );
  }

  // Phase 1: Build local artifacts, copy to targetHost, and realize target packages BEFORE mutating secrets.
  const buildTasks: Promise<void>[] = [];

  if (!opts.skipBuild) {
    const hasLocalDrvs =
      localDrvPaths.length > 0 || localArtifactNames.length > 0;
    const hasLocalCopy = Boolean(targetHost && localStorePaths.length > 0);
    if (hasLocalDrvs || hasLocalCopy) {
      buildTasks.push(
        (async () => {
          if (hasLocalDrvs) {
            if (!opts.json) {
              out(
                `[build:local] building ${localArtifactNames.join(", ") || `${localDrvPaths.length} derivation(s)`} on ${hostSystem}...`,
              );
            }
            await nix.buildLocalArtifacts(
              flakeRef,
              hostSystem,
              jobAttr,
              localArtifactNames,
              nixEnv,
              localDrvPaths,
            );
          }
          if (targetHost && localStorePaths.length > 0) {
            if (!opts.json) {
              out(
                `[copy] pushing ${localStorePaths.length} output path(s) -> ${targetHost}...`,
              );
            }
            await nix.copyPathsToTarget(targetHost, localStorePaths);
          }
        })(),
      );
    }

    if (meta.targetDerivations.length > 0 && targetHost) {
      buildTasks.push(
        (async () => {
          let missing = meta.targetDerivations;
          if (nix.findMissingTargetPaths) {
            const knownPaths = meta.targetDerivations
              .map((d) => d.storePath)
              .filter((p): p is string => Boolean(p));
            if (knownPaths.length > 0) {
              const missingSet = new Set(
                await nix.findMissingTargetPaths(targetHost, knownPaths),
              );
              missing = meta.targetDerivations.filter(
                (d) => !d.storePath || missingSet.has(d.storePath),
              );
            }
          }
          if (missing.length === 0) {
            if (!opts.json) {
              out(
                `[build:target] ${meta.targetDerivations.length} ${meta.targetSystem} package(s) already present on ${targetHost}`,
              );
            }
            return;
          }
          const missingAttrs = missing.map((d) => d.attr);
          const missingDrvs = missing
            .map((d) => d.drvPath)
            .filter((p): p is string => Boolean(p));
          if (!opts.json) {
            out(
              `[build:target] realizing ${missing.length} ${meta.targetSystem} package(s) on ${targetHost}...`,
            );
          }
          await nix.realizeTargetPackages(
            flakeRef,
            hostSystem,
            jobAttr,
            targetHost,
            missingAttrs,
            nixEnv,
            missingDrvs,
          );
        })(),
      );
    }
  }

  await Promise.all(buildTasks);

  // Phase 2: Diff-aware secret sync (only after builds succeed).
  let variableResults: VariableSyncResult[] = [];
  if (!opts.skipSecrets && meta.variables.length > 0) {
    try {
      variableResults = await syncVariables(meta, nomad, decryptFile, out, {
        quiet: opts.json,
      });
    } finally {
      decryptFile.clear?.();
    }
  }

  // Phase 3: Submit Nomad job and wait for health.
  if (!opts.json) {
    out(`[nomad] submitting job ${meta.jobName}...`);
  }
  const runRes = await nomad.runJob(meta.job, meta.namespace);
  if (runRes.Warnings) {
    err(`[nomad] warning: ${runRes.Warnings}`);
  }

  if (!opts.noWait) {
    await nomad.waitForDeployment(meta.jobName, runRes.EvalID, meta.namespace, {
      onEvent: opts.json ? undefined : (line) => out(line),
    });
  }

  const elapsedMs = Date.now() - startedAt;
  if (opts.json) {
    out(
      JSON.stringify(
        {
          jobName: meta.jobName,
          app: meta.app,
          env: meta.env,
          namespace: meta.namespace,
          evalId: runRes.EvalID,
          urls: meta.urls,
          variables: variableResults,
          elapsedMs,
        },
        null,
        2,
      ),
    );
    return 0;
  }

  const elapsedSec = (elapsedMs / 1000).toFixed(1);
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
