import type { NomadJobPayload } from "./types.ts";

export interface NomadClientConfig {
  addr: string;
  token?: string;
  fetchImpl?: typeof fetch;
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
  DeploymentID?: string;
  QueuedAllocations?: Record<string, number>;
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

export class NomadClient {
  private readonly baseUrl: string;
  private readonly token?: string;
  private readonly fetchImpl: typeof fetch;

  constructor(config: NomadClientConfig) {
    this.baseUrl = config.addr.replace(/\/+$/, "");
    this.token = config.token;
    this.fetchImpl = config.fetchImpl ?? fetch;
  }

  private headers(extra: Record<string, string> = {}): Record<string, string> {
    const h: Record<string, string> = { ...extra };
    if (this.token) {
      h["X-Nomad-Token"] = this.token;
    }
    return h;
  }

  private async requestJson<T>(
    method: string,
    path: string,
    body?: unknown,
  ): Promise<T> {
    const url = `${this.baseUrl}${path}`;
    const res = await this.fetchImpl(url, {
      method,
      headers: this.headers(
        body !== undefined ? { "Content-Type": "application/json" } : {},
      ),
      body: body !== undefined ? JSON.stringify(body) : undefined,
    });
    if (!res.ok) {
      const text = (await res.text()).trim();
      throw new Error(
        `Nomad ${method} ${path} failed (${res.status}): ${text || res.statusText}`,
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
    const ns = encodeURIComponent(namespace);
    return this.requestJson<NomadPlanResponse>(
      "POST",
      `/v1/job/${jobId}/plan?namespace=${ns}`,
      { Job: payload.Job, Diff: true },
    );
  }

  async runJob(
    payload: NomadJobPayload,
    namespace: string,
  ): Promise<NomadRunResponse> {
    const ns = encodeURIComponent(namespace);
    return this.requestJson<NomadRunResponse>(
      "POST",
      `/v1/jobs?namespace=${ns}`,
      payload,
    );
  }

  async stopJob(
    jobId: string,
    namespace: string,
    purge = true,
  ): Promise<void> {
    const id = encodeURIComponent(jobId);
    const ns = encodeURIComponent(namespace);
    const url = `${this.baseUrl}/v1/job/${id}?namespace=${ns}&purge=${purge}`;
    const res = await this.fetchImpl(url, {
      method: "DELETE",
      headers: this.headers(),
    });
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
    const params = new URLSearchParams({
      namespace,
      meta: "true",
    });
    if (prefix) {
      params.set("prefix", prefix);
    }
    return this.requestJson<NomadJobSummary[]>(
      "GET",
      `/v1/jobs?${params.toString()}`,
    );
  }

  async getJobAllocations(
    jobId: string,
    namespace: string,
  ): Promise<NomadAllocation[]> {
    const id = encodeURIComponent(jobId);
    const ns = encodeURIComponent(namespace);
    return this.requestJson<NomadAllocation[]>(
      "GET",
      `/v1/job/${id}/allocations?namespace=${ns}`,
    );
  }

  async getDeployment(
    deploymentId: string,
    namespace: string,
  ): Promise<NomadDeployment> {
    const id = encodeURIComponent(deploymentId);
    const ns = encodeURIComponent(namespace);
    return this.requestJson<NomadDeployment>(
      "GET",
      `/v1/deployment/${id}?namespace=${ns}`,
    );
  }

  async getEvaluation(
    evalId: string,
    namespace: string,
  ): Promise<NomadEvaluation | null> {
    const id = encodeURIComponent(evalId);
    const ns = encodeURIComponent(namespace);
    const url = `${this.baseUrl}/v1/evaluation/${id}?namespace=${ns}`;
    const res = await this.fetchImpl(url, {
      method: "GET",
      headers: this.headers(),
    });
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
    const ns = encodeURIComponent(namespace);
    const url = `${this.baseUrl}/v1/var/${encodeVarPath(path)}?namespace=${ns}`;
    const res = await this.fetchImpl(url, {
      method: "GET",
      headers: this.headers(),
    });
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
    const ns = encodeURIComponent(namespace);
    return this.requestJson<NomadVariable>(
      "PUT",
      `/v1/var/${encodeVarPath(path)}?namespace=${ns}`,
      {
        Namespace: namespace,
        Path: path,
        Items: items,
      },
    );
  }

  async deleteVariable(path: string, namespace: string): Promise<void> {
    const ns = encodeURIComponent(namespace);
    const url = `${this.baseUrl}/v1/var/${encodeVarPath(path)}?namespace=${ns}`;
    const res = await this.fetchImpl(url, {
      method: "DELETE",
      headers: this.headers(),
    });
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
    options: { stderr?: boolean; follow?: boolean; onChunk?: (text: string) => void },
  ): Promise<string> {
    const params = new URLSearchParams({
      task,
      type: options.stderr ? "stderr" : "stdout",
      plain: "true",
      follow: options.follow ? "true" : "false",
    });
    const url = `${this.baseUrl}/v1/client/fs/logs/${encodeURIComponent(allocId)}?${params.toString()}`;
    const res = await this.fetchImpl(url, {
      method: "GET",
      headers: this.headers(),
    });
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
    let full = "";
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      const chunk = decoder.decode(value, { stream: true });
      full += chunk;
      options.onChunk(chunk);
    }
    return full;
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
      const evalAllocs = evalId ? allocs.filter((a) => a.EvalID === evalId) : [];

      let current: NomadAllocation[];
      let evalDeploymentId: string | undefined;
      if (evalId && evalAllocs.length > 0) {
        current = evalAllocs;
      } else if (evalId) {
        const evaluation = await this.getEvaluation(evalId, namespace);
        evalDeploymentId = evaluation?.DeploymentID || undefined;
        const queuedCount = Object.values(evaluation?.QueuedAllocations ?? {}).reduce(
          (sum, count) => sum + count,
          0,
        );
        if (evaluation && evaluation.Status === "complete" && !evalDeploymentId && queuedCount === 0) {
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
        for (const [taskName, state] of Object.entries(alloc.TaskStates ?? {})) {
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
        if (dep.Status === "failed" || dep.Status === "cancelled") {
          throw new Error(
            `Nomad deployment ${deploymentId.slice(0, 8)} ${dep.Status}: ${dep.StatusDescription ?? ""}`,
          );
        }
      } else if (current.length > 0) {
        // Batch or non-rolling job: check allocation states directly.
        const runningAllocs = current.filter((a) => a.DesiredStatus === "run");
        if (runningAllocs.length > 0) {
          if (runningAllocs.some((a) => a.ClientStatus === "failed")) {
            const failed = runningAllocs.find((a) => a.ClientStatus === "failed")!;
            throw new Error(
              `Allocation ${failed.ID.slice(0, 8)} failed: ${failed.ClientDescription ?? ""}`,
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
