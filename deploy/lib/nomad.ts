import { buildBunTlsInit, type NomadTlsConfig } from "./auth.ts";
import type { NomadJobPayload, StrMap } from "./types.ts";

export interface NomadClientConfig {
  addr: string;
  token?: string;
  region?: string;
  tls?: NomadTlsConfig;
  fetchImpl?: typeof fetch;
  requestTimeoutMs?: number;
  maxRetries?: number;
  retryDelayMs?: number;
}

export type NomadJobSummary = {
  ID: string;
  Name: string;
  Type: string;
  Status: string;
  Meta?: StrMap;
};
export type NomadServiceReg = {
  ServiceName: string;
  AllocID?: string;
  Address: string;
  Port: number;
  Tags?: string[];
};
export type NomadAllocation = {
  ID: string;
  Name: string;
  JobID: string;
  TaskGroup?: string;
  EvalID: string;
  ClientStatus: string;
  ClientDescription?: string;
  DesiredStatus: string;
  DeploymentID?: string;
  CreateTime?: number;
  TaskStates?: Record<
    string,
    {
      State: string;
      Failed: boolean;
      Events?: Array<{
        Type: string;
        Time: number;
        DisplayMessage?: string;
        Message?: string;
      }>;
    }
  >;
};

type Q = Record<string, string | undefined>;
type PlanRes = { Diff?: { Type?: string }; Warnings?: string };
type RunRes = { EvalID: string; Warnings?: string };
type DepRes = { ID: string; Status: string; StatusDescription?: string };
type EvalRes = {
  ID: string;
  Status: string;
  StatusDescription?: string;
  DeploymentID?: string;
  QueuedAllocations?: Record<string, number>;
  FailedTGAllocs?: Record<string, unknown> | null;
};
type VarRes = { Path: string; Items: StrMap };

const enc = encodeURIComponent;
const encVar = (p: string) => p.split("/").map(enc).join("/");
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const retryCode = (s: number) =>
  s === 429 || s === 502 || s === 503 || s === 504;

export class NomadClient {
  private readonly base: string;
  private readonly token?: string;
  private readonly region?: string;
  private readonly tls?: RequestInit["tls"];
  private readonly fetchImpl: typeof fetch;
  private readonly timeoutMs: number;
  private readonly maxRetries: number;
  private readonly retryMs: number;

  constructor(cfg: NomadClientConfig) {
    this.base = cfg.addr.replace(/\/+$/, "");
    this.token = cfg.token;
    this.region = cfg.region;
    this.tls = buildBunTlsInit(cfg.tls);
    this.fetchImpl = cfg.fetchImpl ?? fetch;
    this.timeoutMs = cfg.requestTimeoutMs ?? 30_000;
    this.maxRetries = cfg.maxRetries ?? 2;
    this.retryMs = cfg.retryDelayMs ?? 150;
  }

  private hdrs(extra: StrMap = {}): StrMap {
    return this.token ? { ...extra, "X-Nomad-Token": this.token } : extra;
  }

  private url(path: string, q: Q = {}) {
    const p = new URLSearchParams();
    for (const [k, v] of Object.entries(q)) if (v) p.set(k, v);
    if (this.region && !p.has("region")) p.set("region", this.region);
    const qs = p.toString();
    return qs ? `${path}?${qs}` : path;
  }

  private async raw(
    pq: string,
    init: RequestInit,
    timeout = true,
    retry = true,
  ) {
    const tries = retry ? this.maxRetries + 1 : 1;
    let last: unknown;
    for (let i = 0; i < tries; i++) {
      try {
        const res = await this.fetchImpl(`${this.base}${pq}`, {
          ...init,
          ...(this.tls ? { tls: this.tls } : {}),
          ...(timeout ? { signal: AbortSignal.timeout(this.timeoutMs) } : {}),
        });
        if (retryCode(res.status) && i < tries - 1) {
          await sleep(this.retryMs * (i + 1));
          continue;
        }
        return res;
      } catch (e) {
        last = e;
        if (i < tries - 1) await sleep(this.retryMs * (i + 1));
      }
    }
    throw last instanceof Error ? last : new Error(String(last));
  }

  private async req<T>(
    m: string,
    path: string,
    q: Q,
    body?: unknown,
    fb?: T,
  ): Promise<T> {
    const hasBody = body !== undefined;
    const res = await this.raw(this.url(path, q), {
      method: m,
      headers: this.hdrs(hasBody ? { "Content-Type": "application/json" } : {}),
      body: hasBody ? JSON.stringify(body) : undefined,
    });
    if (fb !== undefined && res.status === 404) return fb;
    if (!res.ok)
      throw new Error(
        `Nomad ${m} ${path} (${res.status}): ${(await res.text()).trim()}`,
      );
    return res.status === 204 ? (undefined as T) : ((await res.json()) as T);
  }

  planJob = (p: NomadJobPayload, ns: string) =>
    this.req<PlanRes>(
      "POST",
      `/v1/job/${enc(p.Job.ID)}/plan`,
      { namespace: ns },
      { Job: p.Job, Diff: true },
    );
  runJob = (p: NomadJobPayload, ns: string) =>
    this.req<RunRes>("POST", "/v1/jobs", { namespace: ns }, p);
  getJob = (id: string, ns: string) =>
    this.req<NomadJobPayload["Job"] | null>(
      "GET",
      `/v1/job/${enc(id)}`,
      { namespace: ns },
      undefined,
      null,
    );
  getJobServices = (id: string, ns: string) =>
    this.req<NomadServiceReg[]>(
      "GET",
      `/v1/job/${enc(id)}/services`,
      { namespace: ns },
      undefined,
      [],
    );
  stopJob = async (id: string, ns: string, purge = true) => {
    await this.req<null>(
      "DELETE",
      `/v1/job/${enc(id)}`,
      { namespace: ns, purge: String(purge) },
      undefined,
      null,
    );
  };
  listJobs = (ns: string, prefix?: string) =>
    this.req<NomadJobSummary[]>("GET", "/v1/jobs", {
      namespace: ns,
      meta: "true",
      prefix,
    });
  getJobAllocations = (id: string, ns: string) =>
    this.req<NomadAllocation[]>("GET", `/v1/job/${enc(id)}/allocations`, {
      namespace: ns,
    });
  getDeployment = (id: string, ns: string) =>
    this.req<DepRes>("GET", `/v1/deployment/${enc(id)}`, { namespace: ns });
  getEvaluation = (id: string, ns: string) =>
    this.req<EvalRes | null>(
      "GET",
      `/v1/evaluation/${enc(id)}`,
      { namespace: ns },
      undefined,
      null,
    );
  getVariable = (path: string, ns: string) =>
    this.req<VarRes | null>(
      "GET",
      `/v1/var/${encVar(path)}`,
      { namespace: ns },
      undefined,
      null,
    );
  putVariable = (path: string, ns: string, items: StrMap) =>
    this.req<VarRes>(
      "PUT",
      `/v1/var/${encVar(path)}`,
      { namespace: ns },
      { Namespace: ns, Path: path, Items: items },
    );
  deleteVariable = async (path: string, ns: string) => {
    await this.req<null>(
      "DELETE",
      `/v1/var/${encVar(path)}`,
      { namespace: ns },
      undefined,
      null,
    );
  };

  async readTaskLogs(
    allocId: string,
    task: string,
    opts: { stderr?: boolean; follow?: boolean; onChunk?: (t: string) => void },
  ): Promise<string> {
    const pq = this.url(`/v1/client/fs/logs/${enc(allocId)}`, {
      task,
      type: opts.stderr ? "stderr" : "stdout",
      plain: "true",
      follow: opts.follow ? "true" : "false",
    });
    const res = await this.raw(
      pq,
      { method: "GET", headers: this.hdrs() },
      !opts.follow,
      !opts.follow,
    );
    if (!res.ok) throw new Error(`Nomad logs failed (${res.status})`);
    if (!opts.onChunk || !res.body) return await res.text();
    const reader = res.body.getReader();
    const dec = new TextDecoder();
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      const chunk = dec.decode(value, { stream: true });
      if (chunk) opts.onChunk(chunk);
    }
    const tail = dec.decode();
    if (tail) opts.onChunk(tail);
    return "";
  }

  async execInAllocation(
    allocId: string,
    task: string,
    command: string[],
    ns: string,
    opts: {
      onStdout?: (c: string) => void;
      onStderr?: (c: string) => void;
    } = {},
  ): Promise<number> {
    const pq = this.url(`/v1/client/allocation/${enc(allocId)}/exec`, {
      namespace: ns,
      task,
      command: JSON.stringify(command),
      tty: "false",
    });
    const url = `${this.base.replace(/^http/i, "ws")}${pq}`;
    const onOut = opts.onStdout ?? ((c: string) => process.stdout.write(c));
    const onErr = opts.onStderr ?? ((c: string) => process.stderr.write(c));

    return await new Promise<number>((resolve, reject) => {
      const init = this.token
        ? ({ headers: { "X-Nomad-Token": this.token } } as unknown as string[])
        : undefined;
      const ws = new WebSocket(url, init);
      let done = false;
      let code = 0;
      const fail = (e: unknown) => {
        if (!done) {
          done = true;
          reject(e);
        }
      };
      ws.onmessage = (ev) => {
        try {
          if (typeof ev.data !== "string" || !ev.data) return;
          const m = JSON.parse(ev.data) as {
            stdout?: { data?: string };
            stderr?: { data?: string };
            result?: { exit_code?: number };
          };
          const b64 = (s: string) => Buffer.from(s, "base64").toString("utf8");
          if (m.stdout?.data) onOut(b64(m.stdout.data));
          if (m.stderr?.data) onErr(b64(m.stderr.data));
          if (typeof m.result?.exit_code === "number")
            code = m.result.exit_code;
        } catch (e) {
          fail(e);
        }
      };
      ws.onerror = () =>
        fail(new Error(`Nomad exec WS failed (${allocId.slice(0, 8)})`));
      ws.onclose = () => {
        if (!done) {
          done = true;
          resolve(code);
        }
      };
    });
  }

  private async tailFailed(
    allocs: NomadAllocation[],
    onEv?: (l: string) => void,
  ) {
    const out: string[] = [];
    for (const a of allocs) {
      const st = Object.entries(a.TaskStates ?? {});
      const bad = st
        .filter(([, s]) => s.Failed || s.State === "dead")
        .map(([n]) => n);
      for (const t of bad.length > 0 ? bad : st.slice(0, 1).map(([n]) => n)) {
        try {
          const lines = (await this.readTaskLogs(a.ID, t, { stderr: true }))
            .split(/\r?\n/)
            .map((l) => l.trimEnd())
            .filter(Boolean)
            .slice(-30);
          if (lines.length === 0) continue;
          const hdr = `[${a.ID.slice(0, 8)}/${t} stderr tail]`;
          onEv?.(hdr);
          for (const l of lines) onEv?.(`  ${l}`);
          out.push(`${hdr}\n${lines.join("\n")}`);
        } catch {}
      }
    }
    return out.length > 0 ? `\n${out.join("\n")}` : "";
  }

  async waitForDeployment(
    jobId: string,
    evalId: string,
    ns: string,
    opts: {
      pollIntervalMs?: number;
      timeoutMs?: number;
      onEvent?: (l: string) => void;
    } = {},
  ): Promise<void> {
    const deadline = Date.now() + (opts.timeoutMs ?? 300_000);
    const seen = new Set<string>();
    while (Date.now() < deadline) {
      const allocs = await this.getJobAllocations(jobId, ns);
      const byEval = evalId ? allocs.filter((a) => a.EvalID === evalId) : [];
      let cur: NomadAllocation[] = byEval;
      let evalDepId: string | undefined;

      if (evalId && byEval.length === 0) {
        const ev = await this.getEvaluation(evalId, ns);
        const failTg = ev?.FailedTGAllocs;
        if (failTg && Object.keys(failTg).length > 0) {
          const gs = Object.keys(failTg).join(", ");
          throw new Error(
            `Eval ${evalId.slice(0, 8)} failed placement (${gs}): ${JSON.stringify(failTg)}`,
          );
        }
        if (ev?.Status === "blocked") {
          throw new Error(
            `Eval ${evalId.slice(0, 8)} blocked: ${ev.StatusDescription ?? ""}`,
          );
        }
        evalDepId = ev?.DeploymentID || undefined;
        const q = Object.values(ev?.QueuedAllocations ?? {}).reduce(
          (a, b) => a + b,
          0,
        );
        cur =
          ev?.Status === "complete" && !evalDepId && q === 0
            ? allocs.filter((a) => a.DesiredStatus === "run")
            : [];
      } else if (!evalId) {
        const run = allocs.filter((a) => a.DesiredStatus === "run");
        cur = run.length > 0 ? run : allocs;
      }

      for (const a of cur) {
        for (const [t, st] of Object.entries(a.TaskStates ?? {})) {
          for (const ev of st.Events ?? []) {
            const k = `${a.ID}:${t}:${ev.Time}:${ev.Type}`;
            if (seen.has(k)) continue;
            seen.add(k);
            const msg = ev.DisplayMessage || ev.Message || "";
            opts.onEvent?.(
              `[${a.ID.slice(0, 8)}/${t}] ${ev.Type}${msg ? `: ${msg}` : ""}`,
            );
          }
        }
      }

      const depId = cur.find((a) => a.DeploymentID)?.DeploymentID || evalDepId;
      if (depId) {
        const dep = await this.getDeployment(depId, ns);
        if (dep.Status === "successful") return;
        if (/^(failed|cancelled|paused)$/.test(dep.Status)) {
          const bad = cur.filter(
            (a) =>
              a.ClientStatus === "failed" ||
              Object.values(a.TaskStates ?? {}).some((t) => t.Failed),
          );
          const tail = await this.tailFailed(
            bad.length > 0 ? bad : cur,
            opts.onEvent,
          );
          throw new Error(
            `Deployment ${depId.slice(0, 8)} ${dep.Status}: ${dep.StatusDescription ?? ""}${tail}`,
          );
        }
      } else if (cur.length > 0) {
        const run = cur.filter((a) => a.DesiredStatus === "run");
        const bad = run.find((a) => a.ClientStatus === "failed");
        if (bad) {
          const tail = await this.tailFailed([bad], opts.onEvent);
          throw new Error(
            `Alloc ${bad.ID.slice(0, 8)} failed: ${bad.ClientDescription ?? ""}${tail}`,
          );
        }
        if (
          run.length > 0 &&
          run.every(
            (a) =>
              a.ClientStatus === "running" || a.ClientStatus === "complete",
          )
        ) {
          return;
        }
      }
      await sleep(opts.pollIntervalMs ?? 1500);
    }
    throw new Error(`Timed out waiting for "${jobId}" (${ns}).`);
  }
}
