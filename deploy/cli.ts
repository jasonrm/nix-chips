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
import type { DeployJobMeta, DeployUrl, NomadJobPayload } from "./lib/types.ts";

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
    onStdout?: (c: string) => void;
    onStderr?: (c: string) => void;
  };
  stdout?: (line: string) => void;
  stderr?: (line: string) => void;
}

const parseMeta = <T>(raw: string | undefined): T[] => {
  try {
    const p = raw ? JSON.parse(raw) : [];
    return Array.isArray(p) ? (p as T[]) : [];
  } catch {
    return [];
  }
};

function allocGroup(a: NomadAllocation): string {
  if (a.TaskGroup) return a.TaskGroup;
  const dot = a.Name.indexOf(".");
  const br = a.Name.indexOf("[", dot + 1);
  return dot >= 0 && br > dot ? a.Name.slice(dot + 1, br) : a.Name;
}

function routeTags(job: NomadJobPayload["Job"] | undefined): string[] {
  const tags: string[] = [];
  for (const tg of job?.TaskGroups ?? []) {
    for (const svc of tg.Services ?? []) {
      for (const raw of svc.Tags ?? []) {
        const t = raw.trim().toLowerCase();
        if (t.startsWith("urlprefix-")) tags.push(t.split(/\s/, 1)[0] ?? t);
      }
    }
  }
  return tags;
}

async function resolveManagedJob(
  nomad: NomadClient,
  ns: string,
  envSlug: string,
  explicitEnv: string | undefined,
  jobFilter: string | undefined,
): Promise<NomadJobSummary> {
  const managed = (await nomad.listJobs(ns)).filter(
    (j) => j.Meta?.chips_managed === "true",
  );
  const byJob = (j: NomadJobSummary) =>
    !jobFilter ||
    j.Meta?.chips_job === jobFilter ||
    j.Meta?.chips_app === jobFilter;
  if (explicitEnv) {
    const direct = managed.find((j) => j.ID === explicitEnv && byJob(j));
    if (direct && !managed.some((j) => j.Meta?.chips_env === envSlug))
      return direct;
  }
  const matches = managed.filter(
    (j) =>
      j.Meta?.chips_env === envSlug &&
      (byJob(j) || j.ID === `${jobFilter}-${envSlug}` || j.ID === jobFilter),
  );
  if (matches.length === 1 && matches[0]) return matches[0];
  if (matches.length > 1) {
    throw new Error(
      `Multiple managed jobs match "${envSlug}" (${matches.map((m) => m.ID).join(", ")}); pass --job.`,
    );
  }
  const avail = managed.map((j) => j.ID).join(", ") || "none";
  throw new Error(
    `No nix-chips managed job for "${envSlug}" in "${ns}" (active: ${avail}).`,
  );
}

async function checkRouteConflicts(nomad: NomadClient, meta: DeployJobMeta) {
  const desired = new Set(routeTags(meta.job.Job));
  if (desired.size === 0) return;
  const others = (await nomad.listJobs(meta.namespace)).filter(
    (j) => j.ID !== meta.jobName && j.Status === "running",
  );
  for (const other of others) {
    const details = await nomad.getJob(other.ID, meta.namespace);
    for (const tag of routeTags(details ?? undefined)) {
      if (!desired.has(tag)) continue;
      const kind =
        other.Meta?.chips_managed === "true" ? "managed" : "unmanaged";
      throw new Error(
        `Route conflict in "${meta.namespace}": ${tag} used by ${kind} job "${other.ID}".`,
      );
    }
  }
}

async function syncVars(
  meta: DeployJobMeta,
  nomad: NomadClient,
  decrypt: DecryptFileFn,
  out: (l: string) => void,
  opts: { dryRun?: boolean; quiet?: boolean } = {},
) {
  const res: Array<{ path: string; keyCount: number; status: string }> = [];
  for (const spec of meta.variables) {
    const items = await resolveVariableItems(spec, decrypt);
    const keyCount = Object.keys(items).length;
    const prev = await nomad.getVariable(spec.path, meta.namespace);
    let status: string;
    if (areVariableItemsEqual(prev?.Items, items)) {
      status = "unchanged";
    } else if (opts.dryRun) {
      status = prev ? "dry-run-update" : "dry-run-create";
    } else {
      await nomad.putVariable(spec.path, meta.namespace, items);
      status = prev ? "updated" : "created";
    }
    res.push({ path: spec.path, keyCount, status });
    if (!opts.quiet)
      out(
        `[secrets] ${status} ${keyCount} item(s) -> ${spec.path} (${meta.namespace})`,
      );
  }
  return res;
}

function selectAllocs(
  allocs: NomadAllocation[],
  opts: { group?: string; task?: string; all?: boolean },
  jobId: string,
  ns: string,
): NomadAllocation[] {
  let list = opts.group
    ? allocs.filter((a) => allocGroup(a) === opts.group)
    : allocs;
  const task = opts.task;
  if (task)
    list = list.filter(
      (a) => a.TaskStates && Object.hasOwn(a.TaskStates, task),
    );
  if (list.length === 0)
    throw new Error(`No matching allocations for "${jobId}" (${ns}).`);
  const byGroup = new Map<string, NomadAllocation[]>();
  for (const a of list) {
    const g = allocGroup(a);
    byGroup.set(g, [...(byGroup.get(g) ?? []), a]);
  }
  const best = [...byGroup.values()]
    .map((g) => {
      const s = [...g].sort(
        (a, b) => (b.CreateTime ?? 0) - (a.CreateTime ?? 0),
      );
      return s.find((a) => a.ClientStatus === "running") ?? s[0];
    })
    .filter((a): a is NomadAllocation => Boolean(a));
  if (opts.all) return best;
  const one = best.find((a) => a.ClientStatus === "running") ?? best[0];
  return one ? [one] : [];
}

function printUrls(urls: DeployUrl[], out: (l: string) => void) {
  if (urls.length === 0) return;
  const w = Math.max(...urls.map((u) => u.label.length)) + 2;
  out("");
  for (const { label, url } of urls) out(`  ${`${label}:`.padEnd(w)} ${url}`);
}

export async function runDeployCli(
  argv: string[],
  deps: DeployRuntimeDeps = {},
): Promise<number> {
  const opts = parseArgs(argv);
  const out = deps.stdout ?? ((l: string) => console.log(l));
  const err = deps.stderr ?? ((l: string) => console.error(l));
  const env = deps.env ?? process.env;
  const json = (v: unknown) => {
    out(JSON.stringify(v, null, 2));
    return 0;
  };
  if (opts.command === "help") {
    out(USAGE.trimEnd());
    return 0;
  }

  const addr = opts.nomadAddr ?? env.NOMAD_ADDR;
  if (!addr) throw new Error("Set NOMAD_ADDR or pass --nomad-addr <url>.");
  const ns = opts.namespace ?? env.NOMAD_NAMESPACE ?? "default";
  const region = opts.region ?? env.NOMAD_REGION;
  const tls = readTlsConfigFromEnv(env);
  const token = await resolveNomadToken({
    explicitToken: opts.nomadToken ?? env.NOMAD_TOKEN,
    authMethod: opts.authMethod ?? env.DEPLOY_AUTH_METHOD ?? "none",
    nomadAddr: addr,
    tokenCache: env.NOMAD_TOKEN_CACHE,
    fetchImpl: deps.fetchImpl,
    tls,
  });
  const nomad = deps.nomadFactory
    ? deps.nomadFactory(addr, token)
    : new NomadClient({ addr, token, region, tls, fetchImpl: deps.fetchImpl });

  if (opts.command === "ls") {
    const jobs = await nomad.listJobs(ns);
    const list = opts.all
      ? jobs
      : jobs.filter((j) => j.Meta?.chips_managed === "true");
    if (opts.json) return json(list);
    if (list.length === 0) {
      out(
        opts.all
          ? `No jobs in "${ns}".`
          : `No managed jobs in "${ns}". Pass --all for unmanaged.`,
      );
      return 0;
    }
    for (const j of list) {
      const u = parseMeta<DeployUrl>(j.Meta?.chips_urls)[0]?.url;
      const rev = j.Meta?.chips_rev ? ` (${j.Meta.chips_rev})` : "";
      out(
        `${j.ID.padEnd(32)} ${j.Status.padEnd(10)}${rev}${u ? `  ${u}` : ""}`,
      );
    }
    return 0;
  }

  const ws = deps.workspace ?? detectWorkspaceInfo(deps.cwd ?? process.cwd());
  const envSlug = inferEnvSlug(opts.env, ws);
  const jobFilter = opts.job ?? env.DEPLOY_JOB;

  // Zero-eval subcommands resolved via Nomad Job.Meta
  if (opts.command !== "run" && opts.command !== "secrets-sync") {
    const job = await resolveManagedJob(
      nomad,
      ns,
      envSlug,
      opts.env,
      jobFilter,
    );
    const urls = parseMeta<DeployUrl>(job.Meta?.chips_urls);

    if (opts.command === "open") {
      const url = urls[0]?.url;
      if (!url) throw new Error(`Job "${job.ID}" defines no URLs.`);
      if (opts.json) return json({ jobName: job.ID, url, urls });
      if (deps.openUrl) await deps.openUrl(url);
      else
        Bun.spawn([process.platform === "darwin" ? "open" : "xdg-open", url], {
          stdout: "ignore",
          stderr: "ignore",
        });
      out(`Opened ${url}`);
      return 0;
    }
    if (opts.command === "rm") {
      const vars = parseMeta<string>(job.Meta?.chips_purge_vars).filter(
        (v) => typeof v === "string",
      );
      if (!opts.dryRun) {
        await nomad.stopJob(job.ID, ns, true);
        for (const v of vars) await nomad.deleteVariable(v, ns);
      }
      if (opts.json)
        return json({
          dryRun: opts.dryRun,
          jobName: job.ID,
          namespace: ns,
          ...(opts.dryRun
            ? { purgeVariables: vars }
            : { purgedVariables: vars }),
        });
      out(
        `${opts.dryRun ? "Dry run: would purge" : "Purged"} "${job.ID}" (${ns})`,
      );
      for (const v of vars)
        out(`${opts.dryRun ? "Dry run: would delete" : "Deleted"} var ${v}`);
      return 0;
    }
    if (opts.command === "status") {
      const all = await nomad.getJobAllocations(job.ID, ns);
      const allocs = opts.group
        ? all.filter((a) => allocGroup(a) === opts.group)
        : all;
      if (opts.json) return json({ job, urls, allocations: allocs });
      out(`${job.ID}  status=${job.Status}  namespace=${ns}`);
      for (const a of allocs) {
        out(
          `  alloc ${a.ID.slice(0, 8)} [${allocGroup(a)}] ${a.ClientStatus}/${a.DesiredStatus}`,
        );
        for (const [t, s] of Object.entries(a.TaskStates ?? {})) {
          out(`    task ${t}: ${s.State}${s.Failed ? " (FAILED)" : ""}`);
        }
      }
      printUrls(urls, out);
      return 0;
    }
    if (opts.command === "endpoints") {
      const regs = await nomad.getJobServices(job.ID, ns);
      const endpoints = regs.map((r) => ({
        service: r.ServiceName,
        address: r.Address,
        port: r.Port,
        tags: r.Tags ?? [],
        allocId: r.AllocID ?? null,
      }));
      if (opts.json)
        return json({
          jobName: job.ID,
          namespace: ns,
          env: job.Meta?.chips_env ?? envSlug,
          urls,
          endpoints,
        });
      for (const s of regs)
        out(`${s.ServiceName.padEnd(32)} ${s.Address}:${s.Port}`);
      printUrls(urls, out);
      return 0;
    }

    const allocs = await nomad.getJobAllocations(job.ID, ns);
    const sel = selectAllocs(
      allocs,
      {
        group: opts.group,
        task: opts.task,
        all: opts.command === "logs" && opts.all,
      },
      job.ID,
      ns,
    );
    if (opts.command === "logs") {
      const write = deps.onLogChunk ?? ((c: string) => process.stdout.write(c));
      const targets = sel.flatMap((alloc) => {
        const ks = Object.keys(alloc.TaskStates ?? {});
        return (opts.task ? [opts.task] : opts.all ? ks : ks.slice(0, 1)).map(
          (task) => ({ alloc, task }),
        );
      });
      if (targets.length === 0) throw new Error(`No tasks for "${job.ID}".`);
      const multi = opts.all && targets.length > 1;
      await Promise.all(
        targets.map(({ alloc, task }) => {
          const pfx = `[${allocGroup(alloc)}/${task}] `;
          return nomad.readTaskLogs(alloc.ID, task, {
            stderr: opts.stderr,
            follow: opts.follow,
            onChunk: (c) =>
              write(
                multi
                  ? c
                      .split(/(?<=\n)/)
                      .map((l) => (l ? `${pfx}${l}` : l))
                      .join("")
                  : c,
              ),
          });
        }),
      );
      return 0;
    }
    if (opts.execCommand.length === 0)
      throw new Error("Missing command after --.");
    const active = sel[0];
    const taskName = active
      ? (opts.task ?? Object.keys(active.TaskStates ?? {})[0])
      : undefined;
    if (!active || !taskName)
      throw new Error(`No matching task in "${job.ID}".`);
    return await nomad.execInAllocation(
      active.ID,
      taskName,
      opts.execCommand,
      ns,
      deps.onExecOutput,
    );
  }

  // 1-eval paths: `secrets sync` and `deploy`
  const hostSys = deps.hostSystem ?? detectHostSystem();
  const nix = deps.nix ?? createNixRunner();
  const flakeRef = resolveFlakeRef(opts.flake, env.DEPLOY_FLAKE, ws.root);
  const nixEnv: NixDeployEnv = {
    NIX_CHIPS_DEPLOY_ENV: envSlug,
    NIX_CHIPS_DEPLOY_NAMESPACE: ns,
    NIX_CHIPS_DEPLOY_BASE_DOMAIN:
      opts.baseDomain ?? env.DEPLOY_BASE_DOMAIN ?? "preview.example.com",
    NIX_CHIPS_DEPLOY_SRC:
      opts.src ?? (/^(github:|git\+|flake:)/.test(flakeRef) ? "" : ws.root),
    NIX_CHIPS_DEPLOY_TARGET_SYSTEM:
      opts.targetSystem ?? env.DEPLOY_TARGET_SYSTEM ?? "x86_64-linux",
    NIX_CHIPS_DEPLOY_REV: ws.rev,
  };
  const { jobAttr, meta } = await nix.evalJob(
    flakeRef,
    hostSys,
    jobFilter,
    nixEnv,
  );
  const decrypt =
    deps.decryptFile ??
    createArcanumDecryptor(opts.arcanumIdentity ?? env.ARCANUM_IDENTITY);

  if (opts.command === "secrets-sync") {
    const results = await syncVars(meta, nomad, decrypt, out, {
      dryRun: opts.dryRun,
      quiet: opts.json,
    });
    if (opts.json)
      return json({
        dryRun: opts.dryRun,
        jobName: meta.jobName,
        namespace: meta.namespace,
        results,
      });
    if (results.length === 0)
      out(`Job "${meta.jobName}" declares no variables.`);
    return 0;
  }

  const t0 = Date.now();
  const host =
    opts.targetHost ?? env.DEPLOY_TARGET_HOST ?? meta.targetHost ?? null;
  const localNames = Object.keys(meta.localArtifacts);
  const localDrvs =
    meta.localDerivations ??
    Object.values(meta.localArtifacts).filter((d) => Boolean(d.drvPath));
  const localDrvPaths = localDrvs
    .map((d) => d.drvPath)
    .filter((p): p is string => Boolean(p));
  const localStores = [
    ...new Set([
      ...[...Object.values(meta.localArtifacts), ...localDrvs]
        .map((d) => d.storePath)
        .filter((p): p is string => Boolean(p)),
      ...(meta.localPaths ?? []).map((p) => p.storePath),
    ]),
  ];

  await checkRouteConflicts(nomad, meta);
  if (opts.dryRun) {
    const plan = await nomad.planJob(meta.job, meta.namespace);
    if (opts.json) return json({ dryRun: true, meta, plan });
    out(
      `Dry run: ${meta.jobName} (${meta.namespace}) diff=${plan.Diff?.Type ?? "unknown"}`,
    );
    printUrls(meta.urls, out);
    return 0;
  }

  if (!opts.skipBuild) {
    const tasks: Promise<void>[] = [];
    const hasLocal = localDrvPaths.length > 0 || localNames.length > 0;
    if (hasLocal || (host && localStores.length > 0)) {
      tasks.push(
        (async () => {
          if (hasLocal)
            await nix.buildLocal(
              flakeRef,
              hostSys,
              jobAttr,
              localNames,
              nixEnv,
              localDrvPaths,
            );
          if (host && localStores.length > 0)
            await nix.copyToTarget(host, localStores);
        })(),
      );
    }
    if (meta.targetDerivations.length > 0 && host) {
      tasks.push(
        (async () => {
          let miss = meta.targetDerivations;
          if (nix.findMissingTargetPaths) {
            const known = miss
              .map((d) => d.storePath)
              .filter((p): p is string => Boolean(p));
            if (known.length > 0) {
              const s = new Set(await nix.findMissingTargetPaths(host, known));
              miss = miss.filter((d) => !d.storePath || s.has(d.storePath));
            }
          }
          if (miss.length === 0) return;
          const drvs = miss
            .map((d) => d.drvPath)
            .filter((p): p is string => Boolean(p));
          await nix.realizeTarget(
            flakeRef,
            hostSys,
            jobAttr,
            host,
            miss.map((d) => d.attr),
            nixEnv,
            drvs,
          );
        })(),
      );
    }
    await Promise.all(tasks);
  }

  let variables: Awaited<ReturnType<typeof syncVars>> = [];
  if (!opts.skipSecrets && meta.variables.length > 0) {
    try {
      variables = await syncVars(meta, nomad, decrypt, out, {
        quiet: opts.json,
      });
    } finally {
      decrypt.clear?.();
    }
  }

  const runRes = await nomad.runJob(meta.job, meta.namespace);
  if (runRes.Warnings) err(`[nomad] warning: ${runRes.Warnings}`);
  if (!opts.noWait) {
    await nomad.waitForDeployment(meta.jobName, runRes.EvalID, meta.namespace, {
      onEvent: opts.json ? undefined : out,
    });
  }

  const elapsedMs = Date.now() - t0;
  if (opts.json) {
    return json({
      jobName: meta.jobName,
      app: meta.app,
      env: meta.env,
      namespace: meta.namespace,
      evalId: runRes.EvalID,
      urls: meta.urls,
      variables,
      elapsedMs,
    });
  }
  printUrls(meta.urls, out);
  out(`\nDone in ${(elapsedMs / 1000).toFixed(1)}s.`);
  return 0;
}

if (import.meta.main) {
  runDeployCli(process.argv.slice(2))
    .then((c) => process.exit(c))
    .catch((e: unknown) => {
      console.error(`deploy: ${e instanceof Error ? e.message : String(e)}`);
      process.exit(1);
    });
}
