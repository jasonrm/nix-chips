import { expect, test } from "bun:test";
import {
  mkdirSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runDeployCli } from "../deploy/cli.ts";
import { parseArgs } from "../deploy/lib/args.ts";
import {
  resolveNomadToken,
  resolveTokenCachePath,
} from "../deploy/lib/auth.ts";
import {
  detectHostSystem,
  inferEnvSlug,
  sanitizeEnvSlug,
} from "../deploy/lib/context.ts";
import {
  buildAllowedNixEnv,
  type NixRunner,
  parseMissingTargetPathsOutput,
} from "../deploy/lib/nix.ts";
import { NomadClient, type NomadJobSummary } from "../deploy/lib/nomad.ts";
import {
  areVariableItemsEqual,
  createArcanumDecryptor,
  parseDotEnv,
  resolveVariableItems,
} from "../deploy/lib/secrets.ts";
import type { DeployJobMeta } from "../deploy/lib/types.ts";

const rJson = (p: string) => JSON.parse(readFileSync(p, "utf8"));
const env = process.env;

test.skipIf(!env.DEMO_META_JSON || !env.DEMO_JOB_JSON)(
  "nomadJob Nix eval",
  () => {
    const meta = rJson(env.DEMO_META_JSON ?? "") as DeployJobMeta;
    const job = rJson(env.DEMO_JOB_JSON ?? "").Job;
    const ctx = rJson(env.DEMO_CTX_JSON ?? "") as DeployJobMeta;
    const batch = rJson(env.BATCH_JOB_JSON ?? "").Job;
    expect(meta.jobName).toBe("demo-eng-4120");
    expect(
      meta.targetDerivations.some((d) => d.drvPath?.includes("ctx-only")),
    ).toBe(true);
    expect(job.Meta.chips_managed).toBe("true");
    const g = job.TaskGroups[0];
    const ps = g.Networks[0].ReservedPorts as Array<{
      Label: string;
      Value: number;
    }>;
    const db = ps.find((p) => p.Label === "db")?.Value ?? 0;
    expect(ps.find((p) => p.Label === "cache")?.Value).toBe(db + 1);
    expect(g.Tasks.some((t: { Name: string }) => t.Name === "init-dirs")).toBe(
      true,
    );
    const ts = g.Tasks.find(
      (t: { Name: string }) => t.Name === "app",
    ).Templates;
    expect(ts[0].EmbeddedTmpl).not.toContain("toJSON");
    expect(meta.variables[0]?.bindings.DB?.key).toBe("DB_DEV");
    expect(ctx.jobName).toBe("demo-alt");
    expect(batch.TaskGroups[0].Update).toBeUndefined();
  },
);

test("args, context slugs, and nix allowlist/path-info", () => {
  expect(parseArgs(["-n=p", "-e", "eng-4120-ab", "--dry-run"]).dryRun).toBe(
    true,
  );
  expect(parseArgs(["exec", "e1", "--", "php", "-v"]).execCommand).toEqual([
    "php",
    "-v",
  ]);
  expect(parseArgs(["secrets", "sync"]).command).toBe("secrets-sync");
  expect(() => parseArgs(["--bogus"])).toThrow(/Unknown option/);
  expect(sanitizeEnvSlug("alice/ENG-42-fix")).toBe("eng-42");
  const ws = { root: "/r", branch: "eng-99-x", rev: "" };
  expect(inferEnvSlug("eng-4120-a1b2c3", ws)).toBe("eng-4120-a1b2c3");
  expect(detectHostSystem("darwin", "arm64")).toBe("aarch64-darwin");
  const nixEnv = buildAllowedNixEnv({
    PATH: "/b",
    NOMAD_TOKEN: "s",
    NIX_CHIPS_DEPLOY_ENV: "e",
  });
  expect(nixEnv).toEqual({ PATH: "/b", NIX_CHIPS_DEPLOY_ENV: "e" });
  const v2 = JSON.stringify({ version: 2, info: { "/a": {}, "/b": null } });
  expect(parseMissingTargetPathsOutput(v2, ["/a", "/b"])).toEqual(["/b"]);
  expect(parseMissingTargetPathsOutput("bad", ["/a"])).toBeNull();
});

test("secrets dotenv, bindings, equality, and missing file", async () => {
  expect(parseDotEnv("# c\nexport A=\"x\\ny\"\nB='1=2'\n")).toEqual({
    A: "x\ny",
    B: "1=2",
  });
  const spec = {
    path: "v",
    baseFile: "/b",
    envFiles: [],
    rawFiles: { K: "/k" },
    bindings: { P: { source: "/s", key: "PW" } },
    staticItems: { H: "h" },
    purgeOnRemove: true,
  };
  const items = await resolveVariableItems(spec, async (p) =>
    p === "/b" ? "A=1\n" : p === "/s" ? "PW=sec\n" : "RAW",
  );
  expect(items).toEqual({ A: "1", K: "RAW", P: "sec", H: "h" });
  expect(areVariableItemsEqual({ A: "1", B: "2" }, { B: "2", A: "1" })).toBe(
    true,
  );
  await expect(createArcanumDecryptor()("/no/such.age")).rejects.toThrow(
    /does not exist/,
  );
});

test("tsidp OIDC auth 0600 cache, reuse, and expiry refresh", async () => {
  const dir = join(
    tmpdir(),
    `chips-auth-${Date.now()}-${Math.random().toString(36).slice(2)}`,
  );
  mkdirSync(dir, { recursive: true });
  let logins = 0;
  const mockFetch = (async (u: RequestInfo | URL, init?: RequestInit) => {
    const url = String(u);
    if (url.endsWith("/auth-url")) {
      logins++;
      return Response.json({ AuthURL: "https://tsidp.test/auth" });
    }
    if (url.startsWith("https://tsidp.test")) {
      expect(init?.redirect).toBe("manual");
      const loc = "http://localhost:4649/oidc/callback?code=c&state=s&iss=i";
      return new Response(null, { status: 302, headers: { Location: loc } });
    }
    if (url.endsWith("/complete-auth")) {
      const exp = new Date(Date.now() + 9e6).toISOString();
      return Response.json({ SecretID: "tok-1", ExpirationTime: exp });
    }
    return Response.json({ AccessorID: "a" });
  }) as typeof fetch;
  const opts = {
    authMethod: "tsidp",
    nomadAddr: "http://n:4646",
    tokenCache: dir,
    fetchImpl: mockFetch,
  };
  try {
    expect(await resolveNomadToken(opts)).toBe("tok-1");
    const file = resolveTokenCachePath("http://n:4646", dir);
    expect(statSync(file).mode & 0o777).toBe(0o600);
    expect(await resolveNomadToken(opts)).toBe("tok-1");
    expect(logins).toBe(1);
    writeFileSync(
      file,
      JSON.stringify({
        SecretID: "tok-1",
        ExpirationTime: new Date(Date.now() + 1000).toISOString(),
      }),
    );
    await resolveNomadToken(opts);
    expect(logins).toBe(2);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("NomadClient region, 503 retry, UTF-8 logs, fail-fast + stderr tail", async () => {
  let n = 0;
  let seen = "";
  const c1 = new NomadClient({
    addr: "http://n:4646",
    region: "us-w",
    retryDelayMs: 1,
    fetchImpl: (async (u: RequestInfo | URL) => {
      if (++n === 1) return new Response("x", { status: 503 });
      seen = String(u);
      return Response.json([]);
    }) as typeof fetch,
  });
  await c1.listJobs("p");
  expect(n).toBe(2);
  expect(new URL(seen).searchParams.get("region")).toBe("us-w");
  const bytes = new TextEncoder().encode("hi 🚀!");
  const chunks: string[] = [];
  const c2 = new NomadClient({
    addr: "http://n:4646",
    fetchImpl: (async () =>
      new Response(
        new ReadableStream({
          start(c) {
            c.enqueue(bytes.slice(0, 5));
            c.enqueue(bytes.slice(5));
            c.close();
          },
        }),
      )) as typeof fetch,
  });
  await c2.readTaskLogs("a", "t", {
    follow: true,
    onChunk: (c) => chunks.push(c),
  });
  expect(chunks.join("")).toBe("hi 🚀!");
  const c3 = new NomadClient({
    addr: "http://n:4646",
    fetchImpl: (async (u: RequestInfo | URL) => {
      const p = new URL(String(u)).pathname;
      if (p.endsWith("/allocations"))
        return Response.json([
          {
            ID: "a1",
            Name: "d.w[0]",
            JobID: "d",
            EvalID: "e1",
            ClientStatus: "failed",
            DesiredStatus: "run",
            DeploymentID: "d1",
            TaskStates: { app: { State: "dead", Failed: true } },
          },
        ]);
      if (p.startsWith("/v1/deployment/"))
        return Response.json({
          ID: "d1",
          Status: "paused",
          StatusDescription: "unhealthy",
        });
      return new Response("boom stderr\n");
    }) as typeof fetch,
  });
  await expect(
    c3.waitForDeployment("d", "e1", "p", { pollIntervalMs: 1, timeoutMs: 500 }),
  ).rejects.toThrow(/paused.*boom stderr/s);
});

test("CLI 1-eval deploy/dry-run/conflict + zero-eval subcommands", async () => {
  const urls = [{ label: "Web", url: "https://demo.p.test" }];
  const drv = {
    ref: "/nix/store/a",
    drvPath: "/nix/store/a.drv",
    storePath: "/nix/store/a",
    system: "aarch64-darwin",
    isDerivation: true,
  };
  const meta: DeployJobMeta = {
    app: "demo",
    jobAttr: "demo",
    env: "eng-4120",
    jobName: "demo-eng-4120",
    namespace: "p",
    targetHost: "ssh-ng://h",
    targetSystem: "x86_64-linux",
    urls,
    localArtifacts: { b: drv },
    localPaths: [{ storePath: "/nix/store/cfg" }],
    targetDerivations: [
      { ...drv, attr: "deadbeef1234", system: "x86_64-linux" },
    ],
    variables: [
      {
        path: "nomad/jobs/demo",
        baseFile: "/b.age",
        envFiles: [],
        rawFiles: {},
        bindings: {},
        staticItems: { H: "h" },
        purgeOnRemove: true,
      },
    ],
    job: {
      Job: {
        ID: "demo-eng-4120",
        Name: "demo-eng-4120",
        Namespace: "p",
        TaskGroups: [
          { Name: "w", Services: [{ Tags: ["urlprefix-demo.p.test/"] }] },
        ],
      },
    },
  };
  const nixCalls: string[] = [];
  const reqs: string[] = [];
  const logs: string[] = [];
  const jobs: NomadJobSummary[] = [
    {
      ID: "demo-eng-4120",
      Name: "demo-eng-4120",
      Type: "service",
      Status: "running",
      Meta: {
        chips_managed: "true",
        chips_env: "eng-4120",
        chips_job: "demo",
        chips_purge_vars: '["nomad/jobs/demo"]',
        chips_urls: JSON.stringify(urls),
      },
    },
  ];
  const nix: NixRunner = {
    evalJob: async () => {
      nixCalls.push("eval");
      return { jobAttr: "demo", meta };
    },
    buildLocal: async () => {
      nixCalls.push("build");
    },
    copyToTarget: async (_h, ps) => {
      nixCalls.push(`copy:${ps.length}`);
    },
    realizeTarget: async () => {
      nixCalls.push("realize");
    },
  };
  const fetchImpl = (async (u: RequestInfo | URL, init?: RequestInit) => {
    const p = new URL(String(u)).pathname;
    reqs.push(`${init?.method ?? "GET"} ${p}`);
    if (p.endsWith("/plan")) return Response.json({ Diff: { Type: "Added" } });
    if (p.startsWith("/v1/var/"))
      return init?.method === "PUT"
        ? Response.json({})
        : new Response("", { status: 404 });
    if (init?.method === "DELETE") return new Response(null, { status: 204 });
    if (init?.method === "POST" && p === "/v1/jobs")
      return Response.json({ EvalID: "e1" });
    if (p.endsWith("/allocations"))
      return Response.json([
        {
          ID: "a1",
          Name: "d.w[0]",
          TaskGroup: "w",
          JobID: "demo-eng-4120",
          EvalID: "e1",
          ClientStatus: "running",
          DesiredStatus: "run",
          DeploymentID: "d1",
          TaskStates: { app: { State: "running", Failed: false } },
        },
      ]);
    if (p.endsWith("/services"))
      return Response.json([
        { ServiceName: "s", Address: "10.0.0.1", Port: 80 },
      ]);
    if (p.startsWith("/v1/client/fs/logs/")) return new Response("ok-log\n");
    if (p.startsWith("/v1/deployment/"))
      return Response.json({ ID: "d1", Status: "successful" });
    if (p === "/v1/jobs") return Response.json(jobs);
    return Response.json({
      ID: "other",
      TaskGroups: [
        { Services: [{ Tags: ["urlprefix-demo.p.test/ proto=https"] }] },
      ],
    });
  }) as typeof fetch;
  const deps = {
    hostSystem: "aarch64-darwin",
    workspace: { root: "/r", branch: "eng-4120", rev: "r1" },
    env: {
      DEPLOY_FLAKE: "/f",
      NOMAD_ADDR: "http://n:4646",
      NOMAD_TOKEN: "t",
      NOMAD_NAMESPACE: "p",
    },
    nix,
    fetchImpl,
    decryptFile: async () => "K=v\n",
    stdout: () => {},
    onLogChunk: (c: string) => logs.push(c),
    openUrl: async () => {},
  };
  expect(await runDeployCli(["--dry-run"], deps)).toBe(0);
  expect(await runDeployCli(["--json"], deps)).toBe(0);
  expect(nixCalls.sort()).toEqual([
    "build",
    "copy:2",
    "eval",
    "eval",
    "realize",
  ]);
  nixCalls.length = 0;
  for (const cmd of [
    ["ls"],
    ["open"],
    ["status", "--json"],
    ["endpoints", "--json"],
    ["logs"],
    ["rm", "--dry-run"],
    ["rm"],
  ]) {
    expect(await runDeployCli(cmd, deps)).toBe(0);
  }
  expect(nixCalls).toEqual([]);
  expect(logs.join("")).toContain("ok-log");
  expect(reqs).toContain("DELETE /v1/var/nomad/jobs/demo");
  jobs.push({
    ID: "other",
    Name: "other",
    Type: "service",
    Status: "running",
    Meta: {},
  });
  await expect(runDeployCli([], deps)).rejects.toThrow(/Route conflict.*other/);
});
