import { buildBunTlsInit, type NomadTlsConfig } from "./auth.ts";
import type { NomadJobPayload } from "./types.ts";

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

export interface NomadPlanResponse {
  JobModifyIndex?: number;
  Diff?: {
    Type?: string;
    ID?: string;
    TaskGroups?: Array<{
      Type?: string;
      Name?: string;
      Updates?: Record<string, number>;
    }>;
  };
  Warnings?: string;
  FailedTGAllocs?: Record<string, unknown> | null;
}

export interface NomadRunResponse {
  EvalID: string;
  EvalCreateIndex?: number;
  JobModifyIndex?: number;
  Warnings?: string;
}

export interface NomadJobSummary {
  ID: string;
  Name: string;
  Namespace?: string;
  Type: string;
  Status: string;
  SubmitTime?: number;
  Meta?: Record<string, string>;
}

export interface NomadServiceRegistration {
  ID?: string;
  ServiceName: string;
  Namespace?: string;
  NodeID?: string;
  AllocID?: string;
  JobID?: string;
  Datacenter?: string;
  Address: string;
  Port: number;
  Tags?: string[];
}

export interface NomadTaskEvent {
  Type: string;
  Time: number;
  DisplayMessage?: string;
  Message?: string;
  FailsTask?: boolean;
}

export interface NomadTaskState {
  State: string;
  Failed: boolean;
  Events?: NomadTaskEvent[];
}

export interface NomadAllocation {
  ID: string;
  Name: string;
  JobID: string;
  TaskGroup?: string;
  EvalID: string;
  ClientStatus: string;
  ClientDescription?: string;
  DesiredStatus: string;
  DeploymentID?: string;
  DeploymentStatus?: {
    Healthy?: boolean | null;
    Canary?: boolean;
  };
  CreateTime?: number;
  ModifyTime?: number;
  TaskStates?: Record<string, NomadTaskState>;
}

export interface NomadDeployment {
  ID: string;
  JobID: string;
  Status: string;
  StatusDescription?: string;
  TaskGroups?: Record<
    string,
    {
      DesiredTotal: number;
      PlacedAllocs: number;
      HealthyAllocs: number;
      UnhealthyAllocs: number;
    }
  >;
}

export interface NomadEvaluation {
  ID: string;
  Status: string;
  StatusDescription?: string;
  DeploymentID?: string;
  QueuedAllocations?: Record<string, number>;
  FailedTGAllocs?: Record<string, unknown> | null;
}

export interface NomadVariable {
  Namespace: string;
  Path: string;
  Items: Record<string, string>;
  ModifyIndex?: number;
}

function encodeVarPath(path: string): string {
  return path
    .split("/")
    .map((segment) => encodeURIComponent(segment))
    .join("/");
}

function isRetryableStatus(status: number): boolean {
  return status === 429 || status === 502 || status === 503 || status === 504;
}

export class NomadClient {
  private readonly baseUrl: string;
  private readonly token?: string;
  private readonly region?: string;
  private readonly tlsInit?: RequestInit["tls"];
  private readonly fetchImpl: typeof fetch;
  private readonly requestTimeoutMs: number;
  private readonly maxRetries: number;
  private readonly retryDelayMs: number;

  constructor(config: NomadClientConfig) {
    this.baseUrl = config.addr.replace(/\/+$/, "");
    this.token = config.token;
    this.region = config.region;
    this.tlsInit = buildBunTlsInit(config.tls);
    this.fetchImpl = config.fetchImpl ?? fetch;
    this.requestTimeoutMs = config.requestTimeoutMs ?? 30_000;
    this.maxRetries = config.maxRetries ?? 2;
    this.retryDelayMs = config.retryDelayMs ?? 150;
  }

  private headers(extra: Record<string, string> = {}): Record<string, string> {
    const h: Record<string, string> = { ...extra };
    if (this.token) {
      h["X-Nomad-Token"] = this.token;
    }
    return h;
  }

  private buildPathWithQuery(
    path: string,
    query: Record<string, string | undefined>,
  ): string {
    const params = new URLSearchParams();
    for (const [k, v] of Object.entries(query)) {
      if (v !== undefined && v !== "") {
        params.set(k, v);
      }
    }
    if (this.region && !params.has("region")) {
      params.set("region", this.region);
    }
    const qs = params.toString();
    return qs ? `${path}?${qs}` : path;
  }

  private async performFetch(
    pathWithQuery: string,
    init: RequestInit,
    options: { timeout?: boolean; retry?: boolean } = {},
  ): Promise<Response> {
    const url = `${this.baseUrl}${pathWithQuery}`;
    const useTimeout = options.timeout ?? true;
    const useRetry = options.retry ?? true;
    const attempts = useRetry ? this.maxRetries + 1 : 1;

    let lastError: unknown;
    for (let attempt = 0; attempt < attempts; attempt++) {
      try {
        const res = await this.fetchImpl(url, {
          ...init,
          ...(this.tlsInit ? { tls: this.tlsInit } : {}),
          ...(useTimeout
            ? { signal: AbortSignal.timeout(this.requestTimeoutMs) }
            : {}),
        });
        if (isRetryableStatus(res.status) && attempt < attempts - 1) {
          await new Promise((r) =>
            setTimeout(r, this.retryDelayMs * (attempt + 1)),
          );
          continue;
        }
        return res;
      } catch (error) {
        lastError = error;
        if (attempt < attempts - 1) {
          await new Promise((r) =>
            setTimeout(r, this.retryDelayMs * (attempt + 1)),
          );
        }
      }
    }
    throw lastError instanceof Error ? lastError : new Error(String(lastError));
  }

  private async requestJson<T>(
    method: string,
    pathWithQuery: string,
    body?: unknown,
  ): Promise<T> {
    const res = await this.performFetch(pathWithQuery, {
      method,
      headers: this.headers(
        body !== undefined ? { "Content-Type": "application/json" } : {},
      ),
      body: body !== undefined ? JSON.stringify(body) : undefined,
    });
    if (!res.ok) {
      const text = (await res.text()).trim();
      throw new Error(
        `Nomad ${method} ${pathWithQuery.split("?")[0]} failed (${res.status}): ${text || res.statusText}`,
      );
    }
    if (res.status === 204) {
      return undefined as T;
    }
    return (await res.json()) as T;
  }

  async planJob(
    payload: NomadJobPayload,
    namespace: string,
  ): Promise<NomadPlanResponse> {
    const jobId = encodeURIComponent(payload.Job.ID);
    return this.requestJson<NomadPlanResponse>(
      "POST",
      this.buildPathWithQuery(`/v1/job/${jobId}/plan`, { namespace }),
      { Job: payload.Job, Diff: true },
    );
  }

  async runJob(
    payload: NomadJobPayload,
    namespace: string,
  ): Promise<NomadRunResponse> {
    return this.requestJson<NomadRunResponse>(
      "POST",
      this.buildPathWithQuery("/v1/jobs", { namespace }),
      payload,
    );
  }

  async getJob(
    jobId: string,
    namespace: string,
  ): Promise<NomadJobPayload["Job"] | null> {
    const id = encodeURIComponent(jobId);
    const res = await this.performFetch(
      this.buildPathWithQuery(`/v1/job/${id}`, { namespace }),
      {
        method: "GET",
        headers: this.headers(),
      },
    );
    if (res.status === 404) {
      return null;
    }
    if (!res.ok) {
      const text = (await res.text()).trim();
      throw new Error(
        `Nomad GET /v1/job/${jobId} failed (${res.status}): ${text || res.statusText}`,
      );
    }
    return (await res.json()) as NomadJobPayload["Job"];
  }

  async getJobServices(
    jobId: string,
    namespace: string,
  ): Promise<NomadServiceRegistration[]> {
    const id = encodeURIComponent(jobId);
    const res = await this.performFetch(
      this.buildPathWithQuery(`/v1/job/${id}/services`, { namespace }),
      {
        method: "GET",
        headers: this.headers(),
      },
    );
    if (res.status === 404) {
      return [];
    }
    if (!res.ok) {
      const text = (await res.text()).trim();
      throw new Error(
        `Nomad GET /v1/job/${jobId}/services failed (${res.status}): ${text || res.statusText}`,
      );
    }
    return (await res.json()) as NomadServiceRegistration[];
  }

  async stopJob(jobId: string, namespace: string, purge = true): Promise<void> {
    const id = encodeURIComponent(jobId);
    const res = await this.performFetch(
      this.buildPathWithQuery(`/v1/job/${id}`, {
        namespace,
        purge: String(purge),
      }),
      {
        method: "DELETE",
        headers: this.headers(),
      },
    );
    if (res.status === 404) {
      return;
    }
    if (!res.ok) {
      const text = (await res.text()).trim();
      throw new Error(
        `Nomad DELETE /v1/job/${jobId} failed (${res.status}): ${text || res.statusText}`,
      );
    }
  }

  async listJobs(
    namespace: string,
    prefix?: string,
  ): Promise<NomadJobSummary[]> {
    return this.requestJson<NomadJobSummary[]>(
      "GET",
      this.buildPathWithQuery("/v1/jobs", {
        namespace,
        meta: "true",
        prefix,
      }),
    );
  }

  async getJobAllocations(
    jobId: string,
    namespace: string,
  ): Promise<NomadAllocation[]> {
    const id = encodeURIComponent(jobId);
    return this.requestJson<NomadAllocation[]>(
      "GET",
      this.buildPathWithQuery(`/v1/job/${id}/allocations`, { namespace }),
    );
  }

  async getDeployment(
    deploymentId: string,
    namespace: string,
  ): Promise<NomadDeployment> {
    const id = encodeURIComponent(deploymentId);
    return this.requestJson<NomadDeployment>(
      "GET",
      this.buildPathWithQuery(`/v1/deployment/${id}`, { namespace }),
    );
  }

  async getEvaluation(
    evalId: string,
    namespace: string,
  ): Promise<NomadEvaluation | null> {
    const id = encodeURIComponent(evalId);
    const res = await this.performFetch(
      this.buildPathWithQuery(`/v1/evaluation/${id}`, { namespace }),
      {
        method: "GET",
        headers: this.headers(),
      },
    );
    if (res.status === 404) {
      return null;
    }
    if (!res.ok) {
      const text = (await res.text()).trim();
      throw new Error(
        `Nomad GET /v1/evaluation/${evalId} failed (${res.status}): ${text || res.statusText}`,
      );
    }
    return (await res.json()) as NomadEvaluation;
  }

  async getVariable(
    path: string,
    namespace: string,
  ): Promise<NomadVariable | null> {
    const res = await this.performFetch(
      this.buildPathWithQuery(`/v1/var/${encodeVarPath(path)}`, { namespace }),
      {
        method: "GET",
        headers: this.headers(),
      },
    );
    if (res.status === 404) {
      return null;
    }
    if (!res.ok) {
      const text = (await res.text()).trim();
      throw new Error(
        `Nomad GET /v1/var/${path} failed (${res.status}): ${text || res.statusText}`,
      );
    }
    return (await res.json()) as NomadVariable;
  }

  async putVariable(
    path: string,
    namespace: string,
    items: Record<string, string>,
  ): Promise<NomadVariable> {
    return this.requestJson<NomadVariable>(
      "PUT",
      this.buildPathWithQuery(`/v1/var/${encodeVarPath(path)}`, { namespace }),
      {
        Namespace: namespace,
        Path: path,
        Items: items,
      },
    );
  }

  async deleteVariable(path: string, namespace: string): Promise<void> {
    const res = await this.performFetch(
      this.buildPathWithQuery(`/v1/var/${encodeVarPath(path)}`, { namespace }),
      {
        method: "DELETE",
        headers: this.headers(),
      },
    );
    if (res.status === 404) {
      return;
    }
    if (!res.ok) {
      const text = (await res.text()).trim();
      throw new Error(
        `Nomad DELETE /v1/var/${path} failed (${res.status}): ${text || res.statusText}`,
      );
    }
  }

  async readTaskLogs(
    allocId: string,
    task: string,
    options: {
      stderr?: boolean;
      follow?: boolean;
      onChunk?: (text: string) => void;
    },
  ): Promise<string> {
    const pathWithQuery = this.buildPathWithQuery(
      `/v1/client/fs/logs/${encodeURIComponent(allocId)}`,
      {
        task,
        type: options.stderr ? "stderr" : "stdout",
        plain: "true",
        follow: options.follow ? "true" : "false",
      },
    );
    const res = await this.performFetch(
      pathWithQuery,
      {
        method: "GET",
        headers: this.headers(),
      },
      {
        timeout: !options.follow,
        retry: !options.follow,
      },
    );
    if (!res.ok) {
      const text = (await res.text()).trim();
      throw new Error(
        `Nomad logs request failed (${res.status}): ${text || res.statusText}`,
      );
    }
    if (!options.onChunk || !res.body) {
      return await res.text();
    }
    const reader = res.body.getReader();
    const decoder = new TextDecoder();
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      const chunk = decoder.decode(value, { stream: true });
      if (chunk.length > 0) {
        options.onChunk(chunk);
      }
    }
    const trailing = decoder.decode();
    if (trailing.length > 0) {
      options.onChunk(trailing);
    }
    return "";
  }

  async execInAllocation(
    allocId: string,
    task: string,
    command: string[],
    namespace: string,
    options: {
      onStdout?: (chunk: string) => void;
      onStderr?: (chunk: string) => void;
    } = {},
  ): Promise<number> {
    const wsBase = this.baseUrl.replace(/^http/i, "ws");
    const pathWithQuery = this.buildPathWithQuery(
      `/v1/client/allocation/${encodeURIComponent(allocId)}/exec`,
      {
        namespace,
        task,
        command: JSON.stringify(command),
        tty: "false",
      },
    );
    const url = `${wsBase}${pathWithQuery}`;
    const onStdout =
      options.onStdout ?? ((chunk: string) => process.stdout.write(chunk));
    const onStderr =
      options.onStderr ?? ((chunk: string) => process.stderr.write(chunk));

    return await new Promise<number>((resolve, reject) => {
      const wsInit = this.token
        ? ({ headers: { "X-Nomad-Token": this.token } } as unknown as string[])
        : undefined;
      const ws = new WebSocket(url, wsInit);
      let settled = false;
      let exitCode = 0;

      ws.onmessage = (event) => {
        try {
          const raw = typeof event.data === "string" ? event.data : "";
          if (!raw) return;
          const msg = JSON.parse(raw) as {
            stdout?: { data?: string };
            stderr?: { data?: string };
            result?: { exit_code?: number };
          };
          if (msg.stdout?.data) {
            onStdout(Buffer.from(msg.stdout.data, "base64").toString("utf8"));
          }
          if (msg.stderr?.data) {
            onStderr(Buffer.from(msg.stderr.data, "base64").toString("utf8"));
          }
          if (msg.result && typeof msg.result.exit_code === "number") {
            exitCode = msg.result.exit_code;
          }
        } catch (err) {
          if (!settled) {
            settled = true;
            reject(err);
          }
        }
      };

      ws.onerror = () => {
        if (!settled) {
          settled = true;
          reject(
            new Error(
              `Nomad exec WebSocket connection failed for allocation ${allocId.slice(0, 8)}`,
            ),
          );
        }
      };

      ws.onclose = () => {
        if (!settled) {
          settled = true;
          resolve(exitCode);
        }
      };
    });
  }

  private async tailFailedTaskLogs(
    allocs: NomadAllocation[],
    onEvent?: (line: string) => void,
  ): Promise<string[]> {
    const snippets: string[] = [];
    for (const alloc of allocs) {
      const failedTasks = Object.entries(alloc.TaskStates ?? {})
        .filter(([, st]) => st.Failed || st.State === "dead")
        .map(([name]) => name);
      const taskNames =
        failedTasks.length > 0
          ? failedTasks
          : Object.keys(alloc.TaskStates ?? {}).slice(0, 1);

      for (const taskName of taskNames) {
        try {
          const raw = await this.readTaskLogs(alloc.ID, taskName, {
            stderr: true,
          });
          const lines = raw
            .split(/\r?\n/)
            .map((l) => l.trimEnd())
            .filter((l) => l.length > 0);
          const tail = lines.slice(-30);
          if (tail.length > 0) {
            const header = `[${alloc.ID.slice(0, 8)}/${taskName} stderr tail]`;
            onEvent?.(header);
            for (const line of tail) {
              onEvent?.(`  ${line}`);
            }
            snippets.push(`${header}\n${tail.join("\n")}`);
          }
        } catch {
          // Best-effort tailing; preserve primary deployment error.
        }
      }
    }
    return snippets;
  }

  async waitForDeployment(
    jobId: string,
    evalId: string,
    namespace: string,
    options: {
      pollIntervalMs?: number;
      timeoutMs?: number;
      onEvent?: (line: string) => void;
    } = {},
  ): Promise<void> {
    const pollIntervalMs = options.pollIntervalMs ?? 1500;
    const timeoutMs = options.timeoutMs ?? 300_000;
    const deadline = Date.now() + timeoutMs;
    const seenEvents = new Set<string>();

    while (Date.now() < deadline) {
      const allocs = await this.getJobAllocations(jobId, namespace);
      const evalAllocs = evalId
        ? allocs.filter((a) => a.EvalID === evalId)
        : [];

      let current: NomadAllocation[];
      let evalDeploymentId: string | undefined;
      if (evalId && evalAllocs.length > 0) {
        current = evalAllocs;
      } else if (evalId) {
        const evaluation = await this.getEvaluation(evalId, namespace);
        if (evaluation) {
          const failedTG = evaluation.FailedTGAllocs;
          if (failedTG && Object.keys(failedTG).length > 0) {
            throw new Error(
              `Nomad evaluation ${evalId.slice(0, 8)} failed placement (${Object.keys(failedTG).join(", ")}): ${JSON.stringify(failedTG)}`,
            );
          }
          if (evaluation.Status === "blocked") {
            throw new Error(
              `Nomad evaluation ${evalId.slice(0, 8)} blocked: ${evaluation.StatusDescription ?? "placement constraints or resources unavailable"}`,
            );
          }
        }
        evalDeploymentId = evaluation?.DeploymentID || undefined;
        const queuedCount = Object.values(
          evaluation?.QueuedAllocations ?? {},
        ).reduce((sum, count) => sum + count, 0);
        if (
          evaluation &&
          evaluation.Status === "complete" &&
          !evalDeploymentId &&
          queuedCount === 0
        ) {
          // No-op evaluation (unchanged job): verify currently desired allocations.
          current = allocs.filter((a) => a.DesiredStatus === "run");
        } else {
          // Evaluation is still scheduling new allocations; do not inspect stale allocs.
          current = [];
        }
      } else {
        const running = allocs.filter((a) => a.DesiredStatus === "run");
        current = running.length > 0 ? running : allocs;
      }

      for (const alloc of current) {
        const shortId = alloc.ID.slice(0, 8);
        for (const [taskName, state] of Object.entries(
          alloc.TaskStates ?? {},
        )) {
          for (const ev of state.Events ?? []) {
            const key = `${alloc.ID}:${taskName}:${ev.Time}:${ev.Type}`;
            if (seenEvents.has(key)) continue;
            seenEvents.add(key);
            const msg = ev.DisplayMessage || ev.Message || "";
            options.onEvent?.(
              `[${shortId}/${taskName}] ${ev.Type}${msg ? `: ${msg}` : ""}`,
            );
          }
        }
      }

      // Check deployment status when Nomad created one (service jobs with update stanza).
      const deploymentId =
        current.find((a) => a.DeploymentID)?.DeploymentID || evalDeploymentId;
      if (deploymentId) {
        const dep = await this.getDeployment(deploymentId, namespace);
        if (dep.Status === "successful") {
          return;
        }
        if (
          dep.Status === "failed" ||
          dep.Status === "cancelled" ||
          dep.Status === "paused"
        ) {
          const failedAllocs = current.filter(
            (a) =>
              a.ClientStatus === "failed" ||
              Object.values(a.TaskStates ?? {}).some((t) => t.Failed),
          );
          const snippets = await this.tailFailedTaskLogs(
            failedAllocs.length > 0 ? failedAllocs : current,
            options.onEvent,
          );
          const tailNote =
            snippets.length > 0 ? `\n${snippets.join("\n")}` : "";
          throw new Error(
            `Nomad deployment ${deploymentId.slice(0, 8)} ${dep.Status}: ${dep.StatusDescription ?? ""}${tailNote}`,
          );
        }
      } else if (current.length > 0) {
        // Batch or non-rolling job: check allocation states directly.
        const runningAllocs = current.filter((a) => a.DesiredStatus === "run");
        if (runningAllocs.length > 0) {
          const failed = runningAllocs.find((a) => a.ClientStatus === "failed");
          if (failed) {
            const snippets = await this.tailFailedTaskLogs(
              [failed],
              options.onEvent,
            );
            const tailNote =
              snippets.length > 0 ? `\n${snippets.join("\n")}` : "";
            throw new Error(
              `Allocation ${failed.ID.slice(0, 8)} failed: ${failed.ClientDescription ?? ""}${tailNote}`,
            );
          }
          if (
            runningAllocs.every(
              (a) =>
                a.ClientStatus === "running" || a.ClientStatus === "complete",
            )
          ) {
            return;
          }
        }
      }

      await new Promise((r) => setTimeout(r, pollIntervalMs));
    }

    throw new Error(
      `Timed out waiting for job "${jobId}" in namespace "${namespace}" to become healthy.`,
    );
  }
}
