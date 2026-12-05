import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { runDeployCli } from "../deploy/cli.ts";
import { parseArgs } from "../deploy/lib/args.ts";
import {
  detectHostSystem,
  inferEnvSlug,
  sanitizeEnvSlug,
} from "../deploy/lib/context.ts";
import type { NixDeployEnv, NixRunner } from "../deploy/lib/nix.ts";
import { NomadClient } from "../deploy/lib/nomad.ts";
import { parseDotEnv, resolveVariableItems } from "../deploy/lib/secrets.ts";
import type { DeployJobMeta, VariableSpec } from "../deploy/lib/types.ts";

describe("nomadJob Nix module output", () => {
  const metaPath = process.env.DEMO_META_JSON;
  const jobPath = process.env.DEMO_JOB_JSON;
  const devShellEnvPath = process.env.DEMO_DEVSHELL_ENV_JSON;

  test.skipIf(!metaPath || !jobPath)(
    "renders valid Nomad JSON jobspec, HAProxy tags, package separation, and Arcanum manifest",
    () => {
      const meta = JSON.parse(readFileSync(metaPath!, "utf8")) as DeployJobMeta;
      const jobPayload = JSON.parse(readFileSync(jobPath!, "utf8"));
      const devShellEnv = JSON.parse(
        readFileSync(devShellEnvPath!, "utf8"),
      ) as string[];

      expect(meta.jobName).toBe("demo-eng-4120");
      expect(meta.namespace).toBe("preview-ns");
      expect(meta.targetHost).toBe("ssh-ng://build-host");
      expect(Object.keys(meta.localArtifacts)).toEqual(["bundle"]);
      expect(meta.targetDerivations.length).toBe(1);
      expect(meta.targetDerivations[0]!.storePath).not.toBe(
        meta.localArtifacts.bundle!.storePath,
      );
      expect(meta.targetDerivations[0]!.attr).toMatch(/^[0-9a-f]{12}$/);

      expect(jobPayload.Job.ID).toBe("demo-eng-4120");
      expect(jobPayload.Job.Namespace).toBe("preview-ns");
      expect(jobPayload.Job.Meta.chips_managed).toBe("true");
      expect(jobPayload.Job.Meta.chips_env).toBe("eng-4120");
      expect(jobPayload.Job.Meta.chips_rev).toBe("abcd1234-ef567890");

      const group = jobPayload.Job.TaskGroups[0];
      expect(group.Name).toBe("web");
      expect(group.Update.MinHealthyTime).toBe(5_000_000_000);

      const frontendSvc = group.Services.find(
        (s: { Name: string }) => s.Name === "demo-eng-4120-frontend",
      );
      expect(frontendSvc.Tags).toContain(
        "urlprefix-suffix-.eng-4120.preview.example.com/",
      );
      expect(frontendSvc.Tags).toContain(
        "tls-domain-*.app.eng-4120.preview.example.com",
      );
      expect(frontendSvc.Checks[0].Interval).toBe(10_000_000_000);

      const apiSvc = group.Services.find(
        (s: { Name: string }) => s.Name === "demo-eng-4120-api",
      );
      expect(apiSvc.Tags).toContain(
        "urlprefix-api.eng-4120.preview.example.com/",
      );

      const appTask = group.Tasks[0];
      expect(appTask.Driver).toBe("nix");
      expect(appTask.Config.packages).toContain("#cacert");
      expect(appTask.Config.packages).toContain(
        meta.localArtifacts.bundle!.storePath,
      );
      expect(appTask.Config.bind_read_only).toEqual([
        { "/srv/shared": "/mnt/shared" },
      ]);
      expect(appTask.Config.cap_add).toEqual(["net_bind_service"]);
      expect(appTask.Templates[0].DestPath).toBe("secrets/.env");
      expect(appTask.Templates[0].Envvars).toBe(true);

      expect(meta.variables).toHaveLength(1);
      expect(meta.variables[0]!.path).toBe("nomad/jobs/demo-eng-4120");
      expect(meta.variables[0]!.baseFile).toBe("/tmp/secrets/base.env.age");
      expect(meta.variables[0]!.purgeOnRemove).toBe(true);

      expect(devShellEnv).toContain("DEPLOY_FLAKE=/tmp/fake-flake");
      expect(devShellEnv).toContain("NOMAD_NAMESPACE=preview-ns");
      expect(devShellEnv).toContain("DEPLOY_TARGET_HOST=ssh-ng://build-host");
    },
  );
});

describe("parseArgs", () => {
  test("parses default deploy command with flags", () => {
    const opts = parseArgs([
      "--namespace=preview-ns",
      "-e",
      "eng-4120",
      "--dry-run",
    ]);
    expect(opts.command).toBe("run");
    expect(opts.namespace).toBe("preview-ns");
    expect(opts.env).toBe("eng-4120");
    expect(opts.dryRun).toBe(true);
  });

  test("parses positional env for deploy and subcommands", () => {
    expect(parseArgs(["my-branch"]).env).toBe("my-branch");

    const rm = parseArgs(["rm", "eng-1234", "-n", "preview"]);
    expect(rm.command).toBe("rm");
    expect(rm.env).toBe("eng-1234");
    expect(rm.namespace).toBe("preview");

    const logs = parseArgs([
      "logs",
      "eng-1234",
      "web",
      "--stderr",
      "--follow",
    ]);
    expect(logs.command).toBe("logs");
    expect(logs.env).toBe("eng-1234");
    expect(logs.task).toBe("web");
    expect(logs.stderr).toBe(true);
    expect(logs.follow).toBe(true);

    const sec = parseArgs(["secrets", "sync", "eng-1234"]);
    expect(sec.command).toBe("secrets-sync");
    expect(sec.env).toBe("eng-1234");
  });

  test("throws on unknown flag or bad secrets subcommand", () => {
    expect(() => parseArgs(["--bogus"])).toThrow(/Unknown option/);
    expect(() => parseArgs(["secrets", "bogus"])).toThrow(
      /Unknown secrets subcommand/,
    );
  });
});

describe("context slug inference", () => {
  test("extracts ticket prefixes and sanitizes arbitrary branch names", () => {
    expect(sanitizeEnvSlug("eng-3189-dynamic-previews")).toBe("eng-3189");
    expect(sanitizeEnvSlug("alice/ENG-42-fix-stuff")).toBe("eng-42");
    expect(sanitizeEnvSlug("feat/My_Experiment!!")).toBe("feat-my-experiment");
    expect(
      sanitizeEnvSlug("a-very-long-branch-name-that-exceeds-dns-label-limits"),
    ).toBe("a-very-long-branch-name-that-exc");
  });

  test("infers env from explicit > branch > workspace dir", () => {
    const ws = { root: "/tmp/my-app", branch: "eng-99-test", rev: "abc" };
    expect(inferEnvSlug("custom", ws)).toBe("custom");
    expect(inferEnvSlug(undefined, ws)).toBe("eng-99");
    expect(
      inferEnvSlug(undefined, { root: "/tmp/My_Repo", branch: null, rev: "" }),
    ).toBe("my-repo");
    expect(detectHostSystem("darwin", "arm64")).toBe("aarch64-darwin");
    expect(detectHostSystem("linux", "x64")).toBe("x86_64-linux");
  });
});

describe("secrets resolution", () => {
  test("parses dotenv files accurately", () => {
    const parsed = parseDotEnv(`
      # comment
      FOO=bar
      export BAZ="hello\\nworld"
      SINGLE='a=b=c'
      EMPTY=
    `);
    expect(parsed).toEqual({
      FOO: "bar",
      BAZ: "hello\nworld",
      SINGLE: "a=b=c",
      EMPTY: "",
    });
  });

  test("merges baseFile, envFiles, rawFiles, bindings, staticItems and caches decrypts", async () => {
    const calls: string[] = [];
    const files: Record<string, string> = {
      "/s/base.env.age": "A=1\nB=2\nDB_HOST=old\n",
      "/s/extra.env.age": "B=20\nC=3\n",
      "/s/shared.env.age": "PASS_DEV=s3cr3t\nUSER_DEV=devuser\n",
      "/s/key.age": "-----BEGIN KEY-----\nabc\n",
    };
    const decrypt = async (p: string) => {
      calls.push(p);
      return files[p]!;
    };

    const spec: VariableSpec = {
      path: "nomad/jobs/demo",
      baseFile: "/s/base.env.age",
      envFiles: ["/s/extra.env.age"],
      rawFiles: { TLS_KEY: "/s/key.age" },
      bindings: {
        DB_USERNAME: { source: "/s/shared.env.age", key: "USER_DEV" },
        DB_PASSWORD: { source: "/s/shared.env.age", key: "PASS_DEV" },
      },
      staticItems: { DB_HOST: "db.internal" },
      purgeOnRemove: true,
    };

    const items = await resolveVariableItems(spec, decrypt);
    expect(items).toEqual({
      A: "1",
      B: "20",
      C: "3",
      TLS_KEY: "-----BEGIN KEY-----\nabc\n",
      DB_USERNAME: "devuser",
      DB_PASSWORD: "s3cr3t",
      DB_HOST: "db.internal",
    });
    // shared.env.age decrypted only once for 2 bindings
    expect(calls.filter((c) => c === "/s/shared.env.age")).toHaveLength(1);
  });

  test("reports missing binding key without leaking secret values", async () => {
    const spec: VariableSpec = {
      path: "nomad/jobs/demo",
      baseFile: null,
      envFiles: [],
      rawFiles: {},
      bindings: {
        MISSING: { source: "/s/shared.env.age", key: "NOPE" },
      },
      staticItems: {},
      purgeOnRemove: false,
    };
    await expect(
      resolveVariableItems(spec, async () => "OTHER=super-secret-value\n"),
    ).rejects.toThrow(/key "NOPE".*\/s\/shared\.env\.age/);
  });
});

describe("deploy CLI orchestration with mock Nomad API", () => {
  function makeFixture() {
    const meta: DeployJobMeta = {
      app: "demo",
      env: "eng-4120",
      envScoped: true,
      jobName: "demo-eng-4120",
      namespace: "preview-ns",
      region: "global",
      targetHost: "ssh-ng://build-host",
      targetSystem: "x86_64-linux",
      hostSystem: "aarch64-darwin",
      urls: [{ label: "Web", url: "https://demo.eng-4120.preview.example.com" }],
      localArtifacts: {
        bundle: {
          ref: "/nix/store/aaa-bundle",
          drvPath: "/nix/store/aaa-bundle.drv",
          storePath: "/nix/store/aaa-bundle",
          system: "aarch64-darwin",
          isDerivation: true,
        },
      },
      targetDerivations: [
        {
          attr: "deadbeef1234",
          ref: "/nix/store/bbb-runtime",
          drvPath: "/nix/store/bbb-runtime.drv",
          storePath: "/nix/store/bbb-runtime",
          system: "x86_64-linux",
          isDerivation: true,
        },
      ],
      variables: [
        {
          path: "nomad/jobs/demo-eng-4120",
          baseFile: "/s/base.env.age",
          envFiles: [],
          rawFiles: {},
          bindings: {},
          staticItems: { DB_HOST: "db.internal" },
          purgeOnRemove: true,
        },
        {
          path: "nomad/jobs",
          baseFile: null,
          envFiles: [],
          rawFiles: {},
          bindings: {},
          staticItems: { SHARED: "yes" },
          purgeOnRemove: false,
        },
      ],
      job: {
        Job: {
          ID: "demo-eng-4120",
          Name: "demo-eng-4120",
          Namespace: "preview-ns",
          Meta: {
            chips_managed: "true",
            chips_urls: JSON.stringify([
              { label: "Web", url: "https://demo.eng-4120.preview.example.com" },
            ]),
          },
        },
      },
    };

    const nixCalls: string[] = [];
    const nix: NixRunner = {
      async listJobs() {
        nixCalls.push("listJobs");
        return ["demo"];
      },
      async evalJobMeta(_f, _s, _j, _env: NixDeployEnv) {
        nixCalls.push("evalJobMeta");
        return meta;
      },
      async buildLocalArtifacts(_f, _s, _j, names) {
        nixCalls.push(`buildLocal:${names.join(",")}`);
      },
      async copyPathsToTarget(host, paths) {
        nixCalls.push(`copy:${host}:${paths.join(",")}`);
      },
      async realizeTargetPackages(_f, _s, _j, host, attrs) {
        nixCalls.push(`realize:${host}:${attrs.join(",")}`);
      },
    };

    const requests: Array<{
      method: string;
      url: string;
      token: string | null;
      body: unknown;
    }> = [];

    const mockFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      const headers = new Headers(init?.headers);
      const body = init?.body ? JSON.parse(String(init.body)) : null;
      requests.push({
        method,
        url,
        token: headers.get("X-Nomad-Token"),
        body,
      });

      const parsed = new URL(url);
      if (method === "POST" && parsed.pathname.endsWith("/plan")) {
        return Response.json({ Diff: { Type: "Added" } });
      }
      if (method === "PUT" && parsed.pathname.startsWith("/v1/var/")) {
        return Response.json({ Path: parsed.pathname, Items: body.Items });
      }
      if (method === "DELETE") {
        return new Response(null, { status: 204 });
      }
      if (method === "POST" && parsed.pathname === "/v1/jobs") {
        return Response.json({ EvalID: "eval-123" });
      }
      if (method === "GET" && parsed.pathname.endsWith("/allocations")) {
        return Response.json([
          {
            ID: "alloc-99999999",
            Name: "demo-eng-4120.web[0]",
            JobID: "demo-eng-4120",
            EvalID: "eval-123",
            ClientStatus: "running",
            DesiredStatus: "run",
            DeploymentID: "dep-11111111",
            TaskStates: {
              app: {
                State: "running",
                Failed: false,
                Events: [
                  { Type: "Started", Time: 1, DisplayMessage: "Task started" },
                ],
              },
            },
          },
        ]);
      }
      if (method === "GET" && parsed.pathname.startsWith("/v1/deployment/")) {
        return Response.json({
          ID: "dep-11111111",
          JobID: "demo-eng-4120",
          Status: "successful",
        });
      }
      if (method === "GET" && parsed.pathname === "/v1/jobs") {
        return Response.json([
          {
            ID: "demo-eng-4120",
            Name: "demo-eng-4120",
            Type: "service",
            Status: "running",
            Meta: {
              chips_managed: "true",
              chips_rev: "abc123",
              chips_urls: JSON.stringify(meta.urls),
            },
          },
        ]);
      }
      return new Response("not found", { status: 404 });
    }) as typeof fetch;

    const output: string[] = [];
    const baseDeps = {
      cwd: "/tmp/repo",
      hostSystem: "aarch64-darwin",
      workspace: { root: "/tmp/repo", branch: "eng-4120-test", rev: "abc123" },
      env: {
        DEPLOY_FLAKE: "/tmp/flake",
        NOMAD_ADDR: "http://127.0.0.1:4646",
        NOMAD_TOKEN: "tok-secret",
        NOMAD_NAMESPACE: "preview-ns",
      },
      nix,
      nomadFactory: (addr: string, token?: string) =>
        new NomadClient({ addr, token, fetchImpl: mockFetch }),
      decryptFile: async () => "APP_KEY=from-arcanum\n",
      stdout: (line: string) => output.push(line),
      stderr: (line: string) => output.push(`ERR:${line}`),
    };

    return { nixCalls, requests, output, baseDeps };
  }

  test("--dry-run plans without building, syncing secrets, or submitting", async () => {
    const { nixCalls, requests, output, baseDeps } = makeFixture();
    const code = await runDeployCli(["--dry-run"], baseDeps);
    expect(code).toBe(0);
    expect(nixCalls).toEqual(["listJobs", "evalJobMeta"]);
    expect(requests.map((r) => `${r.method} ${new URL(r.url).pathname}`)).toEqual(
      ["POST /v1/job/demo-eng-4120/plan"],
    );
    expect(requests[0]!.token).toBe("tok-secret");
    expect(output.join("\n")).toContain("nomad plan diff:  Added");
  });

  test("full deploy builds locally, copies, realizes remotely, syncs secrets, runs job, and prints URLs", async () => {
    const { nixCalls, requests, output, baseDeps } = makeFixture();
    const code = await runDeployCli([], baseDeps);
    expect(code).toBe(0);
    expect(nixCalls).toContain("buildLocal:bundle");
    expect(nixCalls).toContain("copy:ssh-ng://build-host:/nix/store/aaa-bundle");
    expect(nixCalls).toContain("realize:ssh-ng://build-host:deadbeef1234");

    const varPuts = requests.filter((r) => r.method === "PUT");
    expect(varPuts).toHaveLength(2);
    const jobVar = varPuts.find((r) =>
      r.url.includes("/v1/var/nomad/jobs/demo-eng-4120"),
    );
    expect((jobVar!.body as { Items: Record<string, string> }).Items).toEqual({
      APP_KEY: "from-arcanum",
      DB_HOST: "db.internal",
    });

    expect(requests.some((r) => r.method === "POST" && r.url.includes("/v1/jobs"))).toBe(
      true,
    );
    expect(output.join("\n")).toContain(
      "https://demo.eng-4120.preview.example.com",
    );
  });

  test("skips remote realization when target store paths already exist on targetHost", async () => {
    const { nixCalls, output, baseDeps } = makeFixture();
    baseDeps.nix.findMissingTargetPaths = async () => [];
    const code = await runDeployCli([], baseDeps);
    expect(code).toBe(0);
    expect(nixCalls.some((c) => c.startsWith("realize:"))).toBe(false);
    expect(output.join("\n")).toContain("already present on ssh-ng://build-host");
  });

  test("deploy rm purges job and only purgeOnRemove variables", async () => {
    const { requests, baseDeps } = makeFixture();
    const code = await runDeployCli(["rm"], baseDeps);
    expect(code).toBe(0);
    const deletes = requests
      .filter((r) => r.method === "DELETE")
      .map((r) => new URL(r.url).pathname);
    expect(deletes).toEqual([
      "/v1/job/demo-eng-4120",
      "/v1/var/nomad/jobs/demo-eng-4120",
    ]);
  });

  test("deploy ls formats managed jobs and URLs", async () => {
    const { output, baseDeps } = makeFixture();
    const code = await runDeployCli(["ls"], baseDeps);
    expect(code).toBe(0);
    expect(output[0]).toContain("demo-eng-4120");
    expect(output[0]).toContain("https://demo.eng-4120.preview.example.com");
  });

  test("waitForDeployment ignores stale failed allocations from earlier evaluations", async () => {
    let poll = 0;
    const client = new NomadClient({
      addr: "http://127.0.0.1:4646",
      fetchImpl: (async (input: RequestInfo | URL) => {
        const parsed = new URL(
          typeof input === "string" ? input : input.toString(),
        );
        if (parsed.pathname.endsWith("/allocations")) {
          poll += 1;
          const staleFailed = {
            ID: "old-failed-1",
            Name: "demo.app[0]",
            JobID: "demo",
            EvalID: "eval-old",
            ClientStatus: "failed",
            DesiredStatus: "run",
            ClientDescription: "Failed tasks",
          };
          if (poll === 1) {
            return Response.json([staleFailed]);
          }
          return Response.json([
            staleFailed,
            {
              ID: "new-ok-2",
              Name: "demo.app[0]",
              JobID: "demo",
              EvalID: "eval-new",
              ClientStatus: "running",
              DesiredStatus: "run",
            },
          ]);
        }
        if (parsed.pathname.startsWith("/v1/evaluation/")) {
          return Response.json({
            ID: "eval-new",
            Status: "pending",
          });
        }
        return new Response("not found", { status: 404 });
      }) as typeof fetch,
    });

    await expect(
      client.waitForDeployment("demo", "eval-new", "preview", {
        pollIntervalMs: 5,
        timeoutMs: 2000,
      }),
    ).resolves.toBeUndefined();
    expect(poll).toBe(2);
  });
});
