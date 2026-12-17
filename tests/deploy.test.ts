import { describe, expect, test } from "bun:test";
import {
  chmodSync,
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
  normalizeExplicitEnvSlug,
  sanitizeEnvSlug,
} from "../deploy/lib/context.ts";
import {
  buildAllowedNixEnv,
  type NixDeployEnv,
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
import type { DeployJobMeta, VariableSpec } from "../deploy/lib/types.ts";

describe("nomadJob Nix module output", () => {
  const metaPath = process.env.DEMO_META_JSON;
  const jobPath = process.env.DEMO_JOB_JSON;
  const withCtxMetaPath = process.env.DEMO_WITH_CTX_META_JSON;
  const batchJobPath = process.env.BATCH_JOB_JSON;
  const devShellEnvPath = process.env.DEMO_DEVSHELL_ENV_JSON;

  test.skipIf(
    !metaPath ||
      !jobPath ||
      !withCtxMetaPath ||
      !batchJobPath ||
      !devShellEnvPath,
  )(
    "renders valid Nomad JSON jobspec, defaults, getContext harvesting, primitives, and devShell.env",
    () => {
      if (
        !metaPath ||
        !jobPath ||
        !withCtxMetaPath ||
        !batchJobPath ||
        !devShellEnvPath
      ) {
        return;
      }
      const meta = JSON.parse(readFileSync(metaPath, "utf8")) as DeployJobMeta;
      const jobPayload = JSON.parse(readFileSync(jobPath, "utf8"));
      const withCtxMeta = JSON.parse(
        readFileSync(withCtxMetaPath, "utf8"),
      ) as DeployJobMeta;
      const batchPayload = JSON.parse(readFileSync(batchJobPath, "utf8"));
      const devShellEnv = JSON.parse(
        readFileSync(devShellEnvPath, "utf8"),
      ) as Record<string, string>;

      expect(meta.app).toBe("demo-app");
      expect(meta.jobAttr).toBe("demo");
      expect(meta.jobName).toBe("demo-app-eng-4120");
      expect(meta.namespace).toBe("preview-ns");
      expect(meta.targetHost).toBe("ssh-ng://build-host");

      // mkBuild + localArtifacts merged
      expect(Object.keys(meta.localArtifacts).sort()).toEqual([
        "bundle",
        "srcArtifact",
      ]);

      // Auto-classified noarch derivation from task.packages (`autoNoarchDrv`)
      expect(
        (meta.localDerivations ?? []).some(
          (d) => d.ref.includes("auto-noarch-assets") && d.isNoarch === true,
        ),
      ).toBe(true);

      // Context-only derivation harvested from task.script/env (`contextOnlyDrv`)
      expect(
        meta.targetDerivations.some((d) =>
          (d.drvPath ?? "").includes("context-only-runtime"),
        ),
      ).toBe(true);

      // targetDerivations includes dummyRuntimePkg + bash + coreutils from task.script
      expect(meta.targetDerivations.length).toBeGreaterThan(0);
      expect(meta.targetDerivations[0]?.attr).toMatch(/^[0-9a-f]{12}$/);

      // Job.Meta includes chips_job and chips_purge_vars
      expect(jobPayload.Job.ID).toBe("demo-app-eng-4120");
      expect(jobPayload.Job.Namespace).toBe("preview-ns");
      expect(jobPayload.Job.Datacenters).toEqual(["us-west-az1"]);
      expect(jobPayload.Job.Meta.chips_managed).toBe("true");
      expect(jobPayload.Job.Meta.chips_job).toBe("demo");
      expect(jobPayload.Job.Meta.chips_app).toBe("demo-app");
      expect(jobPayload.Job.Meta.chips_env).toBe("eng-4120");
      expect(jobPayload.Job.Meta.chips_rev).toBe("abcd1234-ef567890");
      expect(jobPayload.Job.Meta.team).toBe("platform");
      expect(JSON.parse(jobPayload.Job.Meta.chips_purge_vars)).toEqual([
        "nomad/jobs/demo-eng-4120",
      ]);

      // Defaults merged into group & tasks
      const group = jobPayload.Job.TaskGroups[0];
      expect(group.Name).toBe("web");
      expect(group.Update.AutoRevert).toBe(false);
      expect(group.Update.MinHealthyTime).toBe(5_000_000_000);

      // Deterministic static ports (stride = 3, contiguous)
      const reservedPorts = group.Networks[0].ReservedPorts as Array<{
        Label: string;
        Value: number;
      }>;
      const dbPort = reservedPorts.find((p) => p.Label === "db");
      const cachePort = reservedPorts.find((p) => p.Label === "cache");
      expect(dbPort).toBeDefined();
      expect(cachePort).toBeDefined();
      expect(dbPort?.Value).toBeGreaterThan(12999);
      expect(dbPort?.Value).toBeLessThan(20000);
      expect(cachePort?.Value).toBe((dbPort?.Value ?? 0) + 1);

      // Auto-generated init-dirs prestart task from allocDirs
      const initTask = group.Tasks.find(
        (t: { Name: string }) => t.Name === "init-dirs",
      );
      expect(initTask).toBeDefined();
      expect(initTask.User).toBe("nomad-workload");
      expect(initTask.Lifecycle).toEqual({ Hook: "prestart", Sidecar: false });
      expect(initTask.Config.args[3]).toContain("/alloc/tmp");
      expect(initTask.Config.args[3]).toContain("/alloc/cache");

      // task.script + secretEnv + envFromVars + serviceEndpoints
      const appTask = group.Tasks.find(
        (t: { Name: string }) => t.Name === "app",
      );
      expect(appTask.Driver).toBe("nix");
      expect(appTask.User).toBe("nomad-workload");
      expect(appTask.Config.command).toBe("bash");
      expect(appTask.Config.args.slice(0, 2)).toEqual(["-euo", "pipefail"]);
      expect(appTask.Config.packages).toContain("#cacert");
      expect(appTask.Config.packages).toContain(
        meta.localArtifacts.bundle?.storePath,
      );
      expect(appTask.Config.bind_read_only).toEqual([
        { "/srv/shared": "/mnt/shared" },
      ]);
      expect(appTask.Config.cap_add).toEqual(["net_bind_service"]);

      const secretTmpl = appTask.Templates.find(
        (t: { DestPath: string }) => t.DestPath === "secrets/.env",
      );
      expect(secretTmpl.Envvars).toBe(false);
      expect(secretTmpl.Perms).toBe("0600");
      expect(secretTmpl.EmbeddedTmpl).toContain("replaceAll");
      expect(secretTmpl.EmbeddedTmpl).not.toContain("toJSON");

      const envVarsTmpl = appTask.Templates.find(
        (t: { DestPath: string }) => t.DestPath === "secrets/vars-0.env",
      );
      expect(envVarsTmpl.Envvars).toBe(true);
      expect(envVarsTmpl.Perms).toBe("0600");

      const endpointsTmpl = appTask.Templates.find(
        (t: { DestPath: string }) => t.DestPath === "local/endpoints.env",
      );
      expect(endpointsTmpl.Envvars).toBe(true);
      expect(endpointsTmpl.EmbeddedTmpl).toContain(
        'nomadService "demo-eng-4120-api"',
      );
      expect(endpointsTmpl.EmbeddedTmpl).toContain("API_URL=");

      // fromFile + pick expanded into bindings
      expect(meta.variables).toHaveLength(1);
      expect(meta.variables[0]?.bindings).toEqual({
        DB_PASSWORD: {
          source: "/tmp/secrets/shared.env.age",
          key: "DB_PASSWORD_DEV",
        },
        DB_USER: {
          source: "/tmp/secrets/shared.env.age",
          key: "DB_USERNAME_DEV",
        },
      });

      // withContext output ABI
      expect(withCtxMeta.env).toBe("custom-preview");
      expect(withCtxMeta.namespace).toBe("custom-ns");
      expect(withCtxMeta.jobName).toBe("demo-app-custom-preview");
      expect(withCtxMeta.job.Job.Meta?.chips_rev).toBe("rev999");

      // batch job has Update = null
      expect(batchPayload.Job.Type).toBe("batch");
      expect(batchPayload.Job.TaskGroups[0].Update).toBeUndefined();

      // devShell.env migrated and exports DEPLOY_AUTH_METHOD + NOMAD_TOKEN_CACHE
      expect(devShellEnv.DEPLOY_FLAKE).toBe("/tmp/fake-flake");
      expect(devShellEnv.NOMAD_NAMESPACE).toBe("preview-ns");
      expect(devShellEnv.DEPLOY_TARGET_HOST).toBe("ssh-ng://build-host");
      expect(devShellEnv.DEPLOY_AUTH_METHOD).toBe("tsidp");
      expect(devShellEnv.NOMAD_TOKEN_CACHE).toBe(
        "/tmp/demo-repo/.chips/nomad-tokens",
      );
    },
  );
});

describe("parseArgs", () => {
  test("parses default deploy command with flags", () => {
    const opts = parseArgs([
      "--namespace=preview-ns",
      "--region=us-west",
      "-e",
      "eng-4120-abc1234567",
      "--dry-run",
      "--json",
      "--auth-method=tsidp",
    ]);
    expect(opts.command).toBe("run");
    expect(opts.namespace).toBe("preview-ns");
    expect(opts.region).toBe("us-west");
    expect(opts.env).toBe("eng-4120-abc1234567");
    expect(opts.dryRun).toBe(true);
    expect(opts.json).toBe(true);
    expect(opts.authMethod).toBe("tsidp");
  });

  test("parses subcommands including status, endpoints, exec, logs, ls, rm, secrets sync", () => {
    expect(parseArgs(["my-branch"]).env).toBe("my-branch");

    const ls = parseArgs(["ls", "--all", "--json"]);
    expect(ls.command).toBe("ls");
    expect(ls.all).toBe(true);
    expect(ls.json).toBe(true);

    const status = parseArgs(["status", "eng-1234", "-g", "app", "--json"]);
    expect(status.command).toBe("status");
    expect(status.env).toBe("eng-1234");
    expect(status.group).toBe("app");
    expect(status.json).toBe(true);

    const endpoints = parseArgs(["endpoints", "eng-1234", "--json"]);
    expect(endpoints.command).toBe("endpoints");
    expect(endpoints.env).toBe("eng-1234");
    expect(endpoints.json).toBe(true);

    const rm = parseArgs(["rm", "eng-1234", "-n", "preview", "--dry-run"]);
    expect(rm.command).toBe("rm");
    expect(rm.env).toBe("eng-1234");
    expect(rm.namespace).toBe("preview");
    expect(rm.dryRun).toBe(true);

    const logs = parseArgs([
      "logs",
      "eng-1234",
      "web",
      "--group",
      "workers",
      "--all",
      "--stderr",
      "--follow",
    ]);
    expect(logs.command).toBe("logs");
    expect(logs.env).toBe("eng-1234");
    expect(logs.task).toBe("web");
    expect(logs.group).toBe("workers");
    expect(logs.all).toBe(true);
    expect(logs.stderr).toBe(true);
    expect(logs.follow).toBe(true);

    const execNoEnv = parseArgs([
      "exec",
      "--task",
      "php-fpm",
      "--",
      "php",
      "-v",
    ]);
    expect(execNoEnv.command).toBe("exec");
    expect(execNoEnv.env).toBeUndefined();
    expect(execNoEnv.task).toBe("php-fpm");
    expect(execNoEnv.execCommand).toEqual(["php", "-v"]);

    const execWithEnv = parseArgs([
      "exec",
      "eng-4120",
      "-g",
      "app",
      "--",
      "ls",
      "-la",
    ]);
    expect(execWithEnv.command).toBe("exec");
    expect(execWithEnv.env).toBe("eng-4120");
    expect(execWithEnv.group).toBe("app");
    expect(execWithEnv.execCommand).toEqual(["ls", "-la"]);

    const sec = parseArgs(["secrets", "sync", "eng-1234", "--dry-run"]);
    expect(sec.command).toBe("secrets-sync");
    expect(sec.env).toBe("eng-1234");
    expect(sec.dryRun).toBe(true);
  });

  test("throws on unknown flag, missing flag value, or bad secrets subcommand", () => {
    expect(() => parseArgs(["--bogus"])).toThrow(/Unknown option/);
    expect(() => parseArgs(["--env"])).toThrow(/Missing value/);
    expect(() => parseArgs(["secrets", "bogus"])).toThrow(
      /Unknown secrets subcommand/,
    );
  });
});

describe("context slug inference", () => {
  test("extracts ticket prefixes for branches and preserves explicit slugs without truncation", () => {
    expect(sanitizeEnvSlug("eng-3189-dynamic-previews")).toBe("eng-3189");
    expect(sanitizeEnvSlug("alice/ENG-42-fix-stuff")).toBe("eng-42");
    expect(sanitizeEnvSlug("feat/My_Experiment!!")).toBe("feat-my-experiment");
    expect(
      sanitizeEnvSlug("a-very-long-branch-name-that-exceeds-dns-label-limits"),
    ).toBe("a-very-long-branch-name-that-exc");

    // Regression: explicit --env MUST NEVER be truncated by TICKET_PATTERN
    expect(normalizeExplicitEnvSlug("eng-4120-a1b2c3d4e5")).toBe(
      "eng-4120-a1b2c3d4e5",
    );
    expect(
      normalizeExplicitEnvSlug("agent-feature-branch-0123456789abcdef"),
    ).toBe("agent-feature-branch-0123456789abcdef");
  });

  test("infers env from explicit (no ticket truncation) > branch (ticket extracted) > workspace dir", () => {
    const ws = { root: "/tmp/my-app", branch: "eng-99-test", rev: "abc" };
    expect(inferEnvSlug("eng-4120-9f8e7d6c5b", ws)).toBe("eng-4120-9f8e7d6c5b");
    expect(inferEnvSlug(undefined, ws)).toBe("eng-99");
    expect(
      inferEnvSlug(undefined, { root: "/tmp/My_Repo", branch: null, rev: "" }),
    ).toBe("my-repo");
    expect(detectHostSystem("darwin", "arm64")).toBe("aarch64-darwin");
    expect(detectHostSystem("linux", "x64")).toBe("x86_64-linux");
  });
});

describe("nix env allowlist & path-info parsing", () => {
  test("buildAllowedNixEnv strips secrets and passes only allowlisted + NIX_CHIPS_DEPLOY_* vars", () => {
    const filtered = buildAllowedNixEnv(
      {
        PATH: "/usr/bin",
        HOME: "/Users/test",
        SSH_AUTH_SOCK: "/tmp/ssh.sock",
        NOMAD_TOKEN: "super-secret-token",
        ARCANUM_IDENTITY: "/Users/test/.ssh/id_ed25519",
        AWS_SECRET_ACCESS_KEY: "aws-secret",
      },
      {
        NIX_CHIPS_DEPLOY_ENV: "eng-4120",
        NIX_CHIPS_DEPLOY_SRC: "/tmp/repo",
        LEAKED_EXTRA: "nope",
      },
    );

    expect(filtered).toEqual({
      PATH: "/usr/bin",
      HOME: "/Users/test",
      SSH_AUTH_SOCK: "/tmp/ssh.sock",
      NIX_CHIPS_DEPLOY_ENV: "eng-4120",
      NIX_CHIPS_DEPLOY_SRC: "/tmp/repo",
    });
  });

  test("parseMissingTargetPathsOutput handles partial missing paths across Nix JSON formats", () => {
    const p1 = "/nix/store/aaa-present";
    const p2 = "/nix/store/bbb-missing";

    // Nix path-info map format
    expect(
      parseMissingTargetPathsOutput(
        JSON.stringify({ [p1]: { narSize: 123 }, [p2]: null }),
        [p1, p2],
      ),
    ).toEqual([p2]);

    // Nix path-info v2 info map format
    expect(
      parseMissingTargetPathsOutput(
        JSON.stringify({
          version: 2,
          info: { [p1]: { narSize: 123 }, [p2]: null },
        }),
        [p1, p2],
      ),
    ).toEqual([p2]);

    // Array format
    expect(
      parseMissingTargetPathsOutput(
        JSON.stringify([
          { path: p1, valid: true },
          { path: p2, valid: false },
        ]),
        [p1, p2],
      ),
    ).toEqual([p2]);

    // Unparseable output returns null (caller falls back to realizing all)
    expect(
      parseMissingTargetPathsOutput("ssh: connection refused", [p1, p2]),
    ).toBeNull();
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
      return files[p] ?? "";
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
    expect(calls.filter((c) => c === "/s/shared.env.age")).toHaveLength(1);
  });

  test("compares variable items accurately for diff-aware sync", () => {
    expect(areVariableItemsEqual({ A: "1", B: "2" }, { B: "2", A: "1" })).toBe(
      true,
    );
    expect(areVariableItemsEqual({ A: "1" }, { A: "1", B: "2" })).toBe(false);
    expect(areVariableItemsEqual({ A: "1" }, { A: "2" })).toBe(false);
    expect(areVariableItemsEqual(null, {})).toBe(false);
  });

  test("reports missing binding key without leaking secret values and validates ciphertext existence", async () => {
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

    const decryptor = createArcanumDecryptor();
    await expect(decryptor("/nonexistent/secret.env.age")).rejects.toThrow(
      /does not exist/,
    );
  });
});

describe("tsidp OIDC auth", () => {
  test("authenticates via tsidp OIDC with redirect: manual, writes 0600 cache, and reuses valid cache", async () => {
    const cacheDir = join(
      tmpdir(),
      `chips-auth-test-${Date.now()}-${Math.random().toString(36).slice(2)}`,
    );
    mkdirSync(cacheDir, { recursive: true });
    try {
      const seenRequests: Array<{
        url: string;
        method: string;
        redirect?: string;
      }> = [];
      let loginCount = 0;

      const mockFetch = (async (
        input: RequestInfo | URL,
        init?: RequestInit,
      ) => {
        const url = typeof input === "string" ? input : input.toString();
        const method = init?.method ?? "GET";
        seenRequests.push({ url, method, redirect: init?.redirect });

        if (url.endsWith("/v1/acl/oidc/auth-url")) {
          loginCount += 1;
          return Response.json({
            AuthURL: "https://tsidp.tailnet.ts.net/authorize?state=st1",
          });
        }
        if (url.startsWith("https://tsidp.tailnet.ts.net/authorize")) {
          return new Response(null, {
            status: 302,
            headers: {
              Location:
                "http://localhost:4649/oidc/callback?code=oidc-code-1&state=st1&iss=https://tsidp.tailnet.ts.net",
            },
          });
        }
        if (url.endsWith("/v1/acl/oidc/complete-auth")) {
          return Response.json({
            SecretID: "nomad-tok-tsidp-123",
            ExpirationTime: new Date(
              Date.now() + 12 * 3600 * 1000,
            ).toISOString(),
          });
        }
        if (url.endsWith("/v1/acl/token/self")) {
          const hdrs = new Headers(init?.headers);
          if (hdrs.get("X-Nomad-Token") === "nomad-tok-tsidp-123") {
            return Response.json({ AccessorID: "acc-1" });
          }
          return new Response("invalid", { status: 403 });
        }
        return new Response("not found", { status: 404 });
      }) as typeof fetch;

      const token1 = await resolveNomadToken({
        authMethod: "tsidp",
        nomadAddr: "http://127.0.0.1:4646",
        tokenCache: cacheDir,
        fetchImpl: mockFetch,
      });
      expect(token1).toBe("nomad-tok-tsidp-123");
      expect(loginCount).toBe(1);
      expect(
        seenRequests.find((r) => r.url.includes("tsidp.tailnet.ts.net"))
          ?.redirect,
      ).toBe("manual");

      const cacheFile = resolveTokenCachePath(
        "http://127.0.0.1:4646",
        cacheDir,
      );
      expect(statSync(cacheFile).mode & 0o777).toBe(0o600);

      // Second call reuses verified cached token without triggering OIDC login
      const token2 = await resolveNomadToken({
        authMethod: "tsidp",
        nomadAddr: "http://127.0.0.1:4646",
        tokenCache: cacheDir,
        fetchImpl: mockFetch,
      });
      expect(token2).toBe("nomad-tok-tsidp-123");
      expect(loginCount).toBe(1);

      // Expiring token triggers refresh
      chmodSync(cacheFile, 0o600);
      writeFileSync(
        cacheFile,
        JSON.stringify({
          SecretID: "nomad-tok-tsidp-123",
          ExpirationTime: new Date(Date.now() + 60_000).toISOString(),
        }),
      );
      const token3 = await resolveNomadToken({
        authMethod: "tsidp",
        nomadAddr: "http://127.0.0.1:4646",
        tokenCache: cacheDir,
        fetchImpl: mockFetch,
      });
      expect(token3).toBe("nomad-tok-tsidp-123");
      expect(loginCount).toBe(2);
    } finally {
      rmSync(cacheDir, { recursive: true, force: true });
    }
  });
});

describe("deploy CLI orchestration with mock Nomad API", () => {
  function makeFixture() {
    const meta: DeployJobMeta = {
      app: "demo",
      jobAttr: "demo",
      env: "eng-4120",
      envScoped: true,
      jobName: "demo-eng-4120",
      namespace: "preview-ns",
      region: "global",
      targetHost: "ssh-ng://build-host",
      targetSystem: "x86_64-linux",
      hostSystem: "aarch64-darwin",
      urls: [
        { label: "Web", url: "https://demo.eng-4120.preview.example.com" },
      ],
      localArtifacts: {
        bundle: {
          ref: "/nix/store/aaa-bundle",
          drvPath: "/nix/store/aaa-bundle.drv",
          storePath: "/nix/store/aaa-bundle",
          system: "aarch64-darwin",
          isDerivation: true,
        },
      },
      localDerivations: [
        {
          ref: "/nix/store/aaa-bundle",
          drvPath: "/nix/store/aaa-bundle.drv",
          storePath: "/nix/store/aaa-bundle",
          system: "aarch64-darwin",
          isDerivation: true,
          isNoarch: true,
        },
      ],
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
            chips_job: "demo",
            chips_app: "demo",
            chips_env: "eng-4120",
            chips_purge_vars: JSON.stringify(["nomad/jobs/demo-eng-4120"]),
            chips_urls: JSON.stringify([
              {
                label: "Web",
                url: "https://demo.eng-4120.preview.example.com",
              },
            ]),
          },
          TaskGroups: [
            {
              Name: "web",
              Services: [
                {
                  Name: "demo-eng-4120-web",
                  Tags: ["urlprefix-demo.eng-4120.preview.example.com/"],
                },
              ],
            },
          ],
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
      async evalSingleJobMeta(_f, _s, explicitJob, _env: NixDeployEnv) {
        nixCalls.push(`evalSingleJobMeta:${explicitJob ?? "auto"}`);
        return { jobAttr: explicitJob ?? "demo", meta };
      },
      async buildLocalArtifacts(_f, _s, _j, names, _env, drvs) {
        nixCalls.push(`buildLocal:${names.join(",")}:${(drvs ?? []).length}`);
      },
      async copyPathsToTarget(host, paths) {
        nixCalls.push(`copy:${host}:${paths.join(",")}`);
      },
      async realizeTargetPackages(_f, _s, _j, host, attrs, _env, drvs) {
        nixCalls.push(
          `realize:${host}:${attrs.join(",")}:${(drvs ?? []).length}`,
        );
      },
    };

    const requests: Array<{
      method: string;
      url: string;
      token: string | null;
      body: unknown;
    }> = [];

    const existingVars: Record<string, Record<string, string>> = {};
    const jobSummaries: NomadJobSummary[] = [
      {
        ID: "demo-eng-4120",
        Name: "demo-eng-4120",
        Type: "service",
        Status: "running",
        Meta: {
          chips_managed: "true",
          chips_job: "demo",
          chips_app: "demo",
          chips_env: "eng-4120",
          chips_rev: "abc123",
          chips_purge_vars: JSON.stringify(["nomad/jobs/demo-eng-4120"]),
          chips_urls: JSON.stringify(meta.urls),
        },
      },
    ];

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
      if (method === "GET" && parsed.pathname.startsWith("/v1/var/")) {
        const varPath = decodeURIComponent(
          parsed.pathname.slice("/v1/var/".length),
        );
        if (existingVars[varPath]) {
          return Response.json({ Path: varPath, Items: existingVars[varPath] });
        }
        return new Response("not found", { status: 404 });
      }
      if (method === "PUT" && parsed.pathname.startsWith("/v1/var/")) {
        const varPath = decodeURIComponent(
          parsed.pathname.slice("/v1/var/".length),
        );
        existingVars[varPath] = body.Items;
        return Response.json({ Path: varPath, Items: body.Items });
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
            TaskGroup: "web",
            JobID: "demo-eng-4120",
            EvalID: "eval-123",
            ClientStatus: "running",
            DesiredStatus: "run",
            DeploymentID: "dep-11111111",
            CreateTime: 10,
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
          {
            ID: "alloc-88888888",
            Name: "demo-eng-4120.workers[0]",
            TaskGroup: "workers",
            JobID: "demo-eng-4120",
            EvalID: "eval-123",
            ClientStatus: "running",
            DesiredStatus: "run",
            CreateTime: 11,
            TaskStates: {
              "worker-a": {
                State: "running",
                Failed: false,
              },
            },
          },
        ]);
      }
      if (method === "GET" && parsed.pathname.endsWith("/services")) {
        return Response.json([
          {
            ServiceName: "demo-eng-4120-web",
            Address: "10.0.0.5",
            Port: 23456,
            Tags: ["urlprefix-demo.eng-4120.preview.example.com/"],
            AllocID: "alloc-99999999",
          },
        ]);
      }
      if (
        method === "GET" &&
        parsed.pathname.startsWith("/v1/client/fs/logs/")
      ) {
        const allocId = parsed.pathname.split("/").pop();
        const task = parsed.searchParams.get("task");
        return new Response(`log line from ${allocId}/${task}\n`, {
          status: 200,
        });
      }
      if (method === "GET" && parsed.pathname.startsWith("/v1/deployment/")) {
        return Response.json({
          ID: "dep-11111111",
          JobID: "demo-eng-4120",
          Status: "successful",
        });
      }
      if (method === "GET" && parsed.pathname === "/v1/jobs") {
        return Response.json(jobSummaries);
      }
      if (method === "GET" && parsed.pathname === "/v1/job/demo-eng-4120") {
        return Response.json(meta.job.Job);
      }
      return new Response("not found", { status: 404 });
    }) as typeof fetch;

    const output: string[] = [];
    const logChunks: string[] = [];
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
      onLogChunk: (chunk: string) => logChunks.push(chunk),
      stdout: (line: string) => output.push(line),
      stderr: (line: string) => output.push(`ERR:${line}`),
    };

    return {
      meta,
      nixCalls,
      requests,
      output,
      logChunks,
      existingVars,
      jobSummaries,
      baseDeps,
    };
  }

  test("--dry-run performs 1 eval and plans without building, syncing secrets, or submitting", async () => {
    const { nixCalls, requests, output, baseDeps } = makeFixture();
    const code = await runDeployCli(["--dry-run"], baseDeps);
    expect(code).toBe(0);
    expect(nixCalls).toEqual(["evalSingleJobMeta:auto"]);
    expect(
      requests.map((r) => `${r.method} ${new URL(r.url).pathname}`),
    ).toEqual(["GET /v1/jobs", "POST /v1/job/demo-eng-4120/plan"]);
    expect(requests[0]?.token).toBe("tok-secret");
    expect(output.join("\n")).toContain("nomad plan diff:  Added");
  });

  test("full deploy builds locally, copies, realizes remotely, syncs secrets, runs job, and emits --json", async () => {
    const { nixCalls, requests, output, baseDeps } = makeFixture();
    const code = await runDeployCli(["--json"], baseDeps);
    expect(code).toBe(0);
    expect(nixCalls[0]).toBe("evalSingleJobMeta:auto");
    expect(nixCalls).toContain("buildLocal:bundle:1");
    expect(nixCalls).toContain(
      "copy:ssh-ng://build-host:/nix/store/aaa-bundle",
    );
    expect(nixCalls).toContain("realize:ssh-ng://build-host:deadbeef1234:1");
    expect(nixCalls).toHaveLength(4);

    const varPuts = requests.filter((r) => r.method === "PUT");
    expect(varPuts).toHaveLength(2);
    const jobVar = varPuts.find((r) =>
      r.url.includes("/v1/var/nomad/jobs/demo-eng-4120"),
    );
    expect(
      (jobVar?.body as { Items?: Record<string, string> } | undefined)?.Items,
    ).toEqual({
      APP_KEY: "from-arcanum",
      DB_HOST: "db.internal",
    });

    expect(
      requests.some((r) => r.method === "POST" && r.url.includes("/v1/jobs")),
    ).toBe(true);
    const parsed = JSON.parse(output.join("\n"));
    expect(parsed.jobName).toBe("demo-eng-4120");
    expect(parsed.evalId).toBe("eval-123");
    expect(parsed.urls[0].url).toBe(
      "https://demo.eng-4120.preview.example.com",
    );
  });

  test("aborts pre-flight on duplicate urlprefix- route conflict in namespace", async () => {
    const { nixCalls, requests, jobSummaries, baseDeps } = makeFixture();
    jobSummaries.push({
      ID: "other-job-eng-4120",
      Name: "other-job-eng-4120",
      Type: "service",
      Status: "running",
      Meta: {
        chips_managed: "true",
        chips_env: "eng-4120",
        chips_job: "other",
        chips_app: "other",
        chips_purge_vars: "[]",
        chips_urls: "[]",
      },
    });
    const prevFactory = baseDeps.nomadFactory;
    baseDeps.nomadFactory = (addr: string, token?: string) => {
      const client = prevFactory(addr, token);
      client.getJob = async (id: string) => {
        if (id === "other-job-eng-4120") {
          return {
            ID: "other-job-eng-4120",
            Name: "other-job-eng-4120",
            TaskGroups: [
              {
                Name: "web",
                Services: [
                  {
                    Name: "conflict",
                    Tags: ["urlprefix-demo.eng-4120.preview.example.com/"],
                  },
                ],
              },
            ],
          };
        }
        return null;
      };
      return client;
    };

    await expect(runDeployCli([], baseDeps)).rejects.toThrow(
      /Route conflict.*urlprefix-demo\.eng-4120\.preview\.example\.com\/.*other-job-eng-4120/,
    );
    // Did not build or mutate variables or submit job!
    expect(nixCalls).toEqual(["evalSingleJobMeta:auto"]);
    expect(
      requests.some((r) => r.method === "PUT" || r.method === "POST"),
    ).toBe(false);
  });

  test("build failure aborts before mutating live Nomad variables", async () => {
    const { requests, baseDeps } = makeFixture();
    baseDeps.nix.buildLocalArtifacts = async () => {
      throw new Error("nix build boom");
    };
    await expect(runDeployCli([], baseDeps)).rejects.toThrow(/nix build boom/);
    expect(requests.some((r) => r.method === "PUT")).toBe(false);
    expect(requests.some((r) => r.method === "POST")).toBe(false);
  });

  test("diff-aware secrets sync skips putVariable when items match and respects --dry-run", async () => {
    const { requests, existingVars, output, baseDeps } = makeFixture();
    existingVars["nomad/jobs/demo-eng-4120"] = {
      APP_KEY: "from-arcanum",
      DB_HOST: "db.internal",
    };

    const dryCode = await runDeployCli(
      ["secrets", "sync", "--dry-run"],
      baseDeps,
    );
    expect(dryCode).toBe(0);
    expect(requests.some((r) => r.method === "PUT")).toBe(false);
    expect(output.join("\n")).toContain("unchanged");
    expect(output.join("\n")).toContain("dry-run: would create");

    output.length = 0;
    const syncCode = await runDeployCli(["secrets", "sync"], baseDeps);
    expect(syncCode).toBe(0);
    const putUrls = requests
      .filter((r) => r.method === "PUT")
      .map((r) => r.url);
    expect(putUrls).toHaveLength(1);
    expect(putUrls[0]).toContain("/v1/var/nomad/jobs");
  });

  test("zero-eval ls requires --all for unmanaged jobs and formats managed jobs", async () => {
    const { nixCalls, output, jobSummaries, baseDeps } = makeFixture();
    jobSummaries.push({
      ID: "unmanaged-job",
      Name: "unmanaged-job",
      Type: "service",
      Status: "running",
      Meta: {},
    });

    expect(await runDeployCli(["ls"], baseDeps)).toBe(0);
    expect(nixCalls).toEqual([]);
    expect(output).toHaveLength(1);
    expect(output[0]).toContain("demo-eng-4120");
    expect(output[0]).toContain("https://demo.eng-4120.preview.example.com");

    output.length = 0;
    expect(await runDeployCli(["ls", "--all"], baseDeps)).toBe(0);
    expect(output).toHaveLength(2);
    expect(output.join("\n")).toContain("unmanaged-job");

    // Without --all and no managed jobs, does NOT fall back to unmanaged
    jobSummaries.shift();
    output.length = 0;
    expect(await runDeployCli(["ls"], baseDeps)).toBe(0);
    expect(output[0]).toContain("Pass --all to include unmanaged jobs");
  });

  test("zero-eval rm respects --dry-run and purges job + chips_purge_vars without nix eval", async () => {
    const { nixCalls, requests, output, baseDeps } = makeFixture();

    expect(await runDeployCli(["rm", "--dry-run"], baseDeps)).toBe(0);
    expect(nixCalls).toEqual([]);
    expect(requests.some((r) => r.method === "DELETE")).toBe(false);
    expect(output.join("\n")).toContain("Dry run: would stop and purge");

    expect(await runDeployCli(["rm"], baseDeps)).toBe(0);
    expect(nixCalls).toEqual([]);
    const deletes = requests
      .filter((r) => r.method === "DELETE")
      .map((r) => new URL(r.url).pathname);
    expect(deletes).toEqual([
      "/v1/job/demo-eng-4120",
      "/v1/var/nomad/jobs/demo-eng-4120",
    ]);
  });

  test("zero-eval open, status, endpoints, logs (multi-group & --all), and exec work without nix eval", async () => {
    const { nixCalls, output, logChunks, baseDeps } = makeFixture();
    let openedUrl = "";
    const depsWithOpen = {
      ...baseDeps,
      openUrl: async (url: string) => {
        openedUrl = url;
      },
    };

    expect(await runDeployCli(["open"], depsWithOpen)).toBe(0);
    expect(openedUrl).toBe("https://demo.eng-4120.preview.example.com");

    output.length = 0;
    expect(await runDeployCli(["status", "--json"], depsWithOpen)).toBe(0);
    const statusJson = JSON.parse(output.join("\n"));
    expect(statusJson.job.ID).toBe("demo-eng-4120");
    expect(statusJson.allocations).toHaveLength(2);

    output.length = 0;
    expect(await runDeployCli(["endpoints", "--json"], depsWithOpen)).toBe(0);
    const endpointsJson = JSON.parse(output.join("\n"));
    expect(endpointsJson.endpoints).toEqual([
      {
        service: "demo-eng-4120-web",
        address: "10.0.0.5",
        port: 23456,
        tags: ["urlprefix-demo.eng-4120.preview.example.com/"],
        allocId: "alloc-99999999",
      },
    ]);

    // Multi-group logs: selecting --task worker-a picks alloc-88888888 in groups.workers!
    logChunks.length = 0;
    expect(
      await runDeployCli(["logs", "--task", "worker-a"], depsWithOpen),
    ).toBe(0);
    expect(logChunks.join("")).toContain("alloc-88888888/worker-a");

    // Multi-group logs --all streams across groups with prefix
    logChunks.length = 0;
    expect(await runDeployCli(["logs", "--all"], depsWithOpen)).toBe(0);
    expect(logChunks.join("")).toContain("[web/app]");
    expect(logChunks.join("")).toContain("[workers/worker-a]");

    // Zero-eval exec
    let execCalled: { allocId: string; task: string; cmd: string[] } | null =
      null;
    const prevFactory = depsWithOpen.nomadFactory;
    depsWithOpen.nomadFactory = (addr: string, token?: string) => {
      const client = prevFactory(addr, token);
      client.execInAllocation = async (allocId, task, cmd) => {
        execCalled = { allocId, task, cmd };
        return 0;
      };
      return client;
    };
    expect(
      await runDeployCli(
        ["exec", "--task", "worker-a", "--", "php", "-v"],
        depsWithOpen,
      ),
    ).toBe(0);
    expect(execCalled).toEqual({
      allocId: "alloc-88888888",
      task: "worker-a",
      cmd: ["php", "-v"],
    });

    expect(nixCalls).toEqual([]);
  });

  test("waitForDeployment fails fast on FailedTGAllocs / blocked / paused and auto-tails stderr on failure", async () => {
    const blockedClient = new NomadClient({
      addr: "http://127.0.0.1:4646",
      fetchImpl: (async (input: RequestInfo | URL) => {
        const parsed = new URL(
          typeof input === "string" ? input : input.toString(),
        );
        if (parsed.pathname.endsWith("/allocations")) {
          return Response.json([]);
        }
        if (parsed.pathname.startsWith("/v1/evaluation/")) {
          return Response.json({
            ID: "eval-blocked",
            Status: "complete",
            FailedTGAllocs: { web: { CoalescedFailures: 1 } },
          });
        }
        return new Response("not found", { status: 404 });
      }) as typeof fetch,
    });

    await expect(
      blockedClient.waitForDeployment("demo", "eval-blocked", "preview", {
        pollIntervalMs: 5,
        timeoutMs: 1000,
      }),
    ).rejects.toThrow(/failed placement \(web\)/);

    const events: string[] = [];
    const failedDepClient = new NomadClient({
      addr: "http://127.0.0.1:4646",
      fetchImpl: (async (input: RequestInfo | URL) => {
        const parsed = new URL(
          typeof input === "string" ? input : input.toString(),
        );
        if (parsed.pathname.endsWith("/allocations")) {
          return Response.json([
            {
              ID: "alloc-fail-1",
              Name: "demo.web[0]",
              JobID: "demo",
              EvalID: "eval-fail",
              ClientStatus: "failed",
              DesiredStatus: "run",
              DeploymentID: "dep-fail-1",
              TaskStates: {
                app: { State: "dead", Failed: true },
              },
            },
          ]);
        }
        if (parsed.pathname.startsWith("/v1/deployment/")) {
          return Response.json({
            ID: "dep-fail-1",
            JobID: "demo",
            Status: "paused",
            StatusDescription: "Deployment paused due to unhealthy allocs",
          });
        }
        if (parsed.pathname.startsWith("/v1/client/fs/logs/")) {
          return new Response("Fatal error: database connection refused\n", {
            status: 200,
          });
        }
        return new Response("not found", { status: 404 });
      }) as typeof fetch,
    });

    await expect(
      failedDepClient.waitForDeployment("demo", "eval-fail", "preview", {
        pollIntervalMs: 5,
        timeoutMs: 1000,
        onEvent: (line) => events.push(line),
      }),
    ).rejects.toThrow(/paused.*Fatal error: database connection refused/s);
    expect(events.join("\n")).toContain(
      "Fatal error: database connection refused",
    );
  });

  test("readTaskLogs flushes multi-byte UTF-8 and does not accumulate OOM buffer when streaming", async () => {
    const encoder = new TextEncoder();
    const emojiBytes = encoder.encode("hello 🚀 world");
    // Split mid-UTF-8 sequence (🚀 is 4 bytes at indices 6..9)
    const part1 = emojiBytes.slice(0, 8);
    const part2 = emojiBytes.slice(8);

    const client = new NomadClient({
      addr: "http://127.0.0.1:4646",
      fetchImpl: (async () => {
        const stream = new ReadableStream<Uint8Array>({
          start(controller) {
            controller.enqueue(part1);
            controller.enqueue(part2);
            controller.close();
          },
        });
        return new Response(stream, { status: 200 });
      }) as typeof fetch,
    });

    const received: string[] = [];
    const ret = await client.readTaskLogs("alloc-1", "app", {
      follow: true,
      onChunk: (c) => received.push(c),
    });
    expect(ret).toBe("");
    expect(received.join("")).toBe("hello 🚀 world");
  });

  test("NomadClient appends NOMAD_REGION query param and retries transient 503", async () => {
    let attempts = 0;
    let seenUrl = "";
    const client = new NomadClient({
      addr: "http://127.0.0.1:4646",
      region: "us-west",
      retryDelayMs: 5,
      fetchImpl: (async (input: RequestInfo | URL) => {
        attempts += 1;
        seenUrl = typeof input === "string" ? input : input.toString();
        if (attempts === 1) {
          return new Response("busy", { status: 503 });
        }
        return Response.json([]);
      }) as typeof fetch,
    });

    const jobs = await client.listJobs("preview-ns");
    expect(jobs).toEqual([]);
    expect(attempts).toBe(2);
    expect(new URL(seenUrl).searchParams.get("region")).toBe("us-west");
  });

  test("copies meta.localPaths to targetHost when localArtifacts and localDerivations are empty", async () => {
    const { meta, nixCalls, baseDeps } = makeFixture();
    meta.localArtifacts = {};
    meta.localDerivations = [];
    meta.localPaths = [{ storePath: "/nix/store/ccc-config.yaml" }];

    expect(await runDeployCli(["--json"], baseDeps)).toBe(0);
    expect(nixCalls).toContain(
      "copy:ssh-ng://build-host:/nix/store/ccc-config.yaml",
    );
  });

  test("aborts pre-flight on duplicate urlprefix- route even when trailing Fabio options differ", async () => {
    const { jobSummaries, baseDeps } = makeFixture();
    jobSummaries.push({
      ID: "other-job-eng-4120",
      Name: "other-job-eng-4120",
      Type: "service",
      Status: "running",
      Meta: {
        chips_managed: "true",
        chips_env: "eng-4120",
        chips_job: "other",
        chips_app: "other",
        chips_purge_vars: "[]",
        chips_urls: "[]",
      },
    });
    const prevFactory = baseDeps.nomadFactory;
    baseDeps.nomadFactory = (addr: string, token?: string) => {
      const client = prevFactory(addr, token);
      client.getJob = async (id: string) => {
        if (id === "other-job-eng-4120") {
          return {
            ID: "other-job-eng-4120",
            Name: "other-job-eng-4120",
            TaskGroups: [
              {
                Name: "web",
                Services: [
                  {
                    Name: "conflict",
                    Tags: [
                      "urlprefix-demo.eng-4120.preview.example.com/ proto=https",
                    ],
                  },
                ],
              },
            ],
          };
        }
        return null;
      };
      return client;
    };

    await expect(runDeployCli([], baseDeps)).rejects.toThrow(
      /Route conflict.*other-job-eng-4120/,
    );
  });

  test("zero-eval subcommands reject unmanaged jobs even when managed jobs are absent", async () => {
    const { jobSummaries, baseDeps } = makeFixture();
    jobSummaries.splice(0, jobSummaries.length, {
      ID: "unmanaged-job",
      Name: "unmanaged-job",
      Type: "service",
      Status: "running",
      Meta: {},
    });

    await expect(
      runDeployCli(["rm", "unmanaged-job"], baseDeps),
    ).rejects.toThrow(/No nix-chips managed job found/);
    await expect(
      runDeployCli(["status", "unmanaged-job"], baseDeps),
    ).rejects.toThrow(/No nix-chips managed job found/);
  });

  test("unmanaged route conflict aborts pre-flight without recommending deploy rm", async () => {
    const { jobSummaries, baseDeps } = makeFixture();
    jobSummaries.push({
      ID: "external-ingress-job",
      Name: "external-ingress-job",
      Type: "service",
      Status: "running",
      Meta: {},
    });
    const prevFactory = baseDeps.nomadFactory;
    baseDeps.nomadFactory = (addr: string, token?: string) => {
      const client = prevFactory(addr, token);
      client.getJob = async (id: string) => {
        if (id === "external-ingress-job") {
          return {
            ID: "external-ingress-job",
            Name: "external-ingress-job",
            TaskGroups: [
              {
                Name: "web",
                Services: [
                  {
                    Name: "external-web",
                    Tags: ["urlprefix-demo.eng-4120.preview.example.com/"],
                  },
                ],
              },
            ],
          };
        }
        return null;
      };
      return client;
    };

    let errorMessage = "";
    try {
      await runDeployCli([], baseDeps);
    } catch (err) {
      errorMessage = err instanceof Error ? err.message : String(err);
    }
    expect(errorMessage).toContain("Route conflict");
    expect(errorMessage).toContain("external-ingress-job");
    expect(errorMessage).toContain("unmanaged");
    expect(errorMessage).not.toContain("deploy rm");
  });

  test("managed route conflict reports conflicting job and namespace without emitting unsafe deploy rm hint", async () => {
    const { jobSummaries, baseDeps } = makeFixture();
    const depsWithJobEnv = {
      ...baseDeps,
      env: {
        ...baseDeps.env,
        DEPLOY_JOB: "demo",
      } as Record<string, string | undefined>,
    };
    jobSummaries.push({
      ID: "other-eng-4120",
      Name: "other-eng-4120",
      Type: "service",
      Status: "running",
      Meta: {
        chips_managed: "true",
        chips_env: "eng-4120",
        chips_job: "other",
        chips_app: "other",
        chips_purge_vars: JSON.stringify(["nomad/jobs/other-eng-4120"]),
        chips_urls: "[]",
      },
    });
    const prevFactory = depsWithJobEnv.nomadFactory;
    depsWithJobEnv.nomadFactory = (addr: string, token?: string) => {
      const client = prevFactory(addr, token);
      client.getJob = async (id: string) => {
        if (id === "other-eng-4120") {
          return {
            ID: "other-eng-4120",
            Name: "other-eng-4120",
            TaskGroups: [
              {
                Name: "web",
                Services: [
                  {
                    Name: "other-web",
                    Tags: ["urlprefix-demo.eng-4120.preview.example.com/"],
                  },
                ],
              },
            ],
          };
        }
        return null;
      };
      return client;
    };

    let errorMessage = "";
    try {
      await runDeployCli([], depsWithJobEnv);
    } catch (err) {
      errorMessage = err instanceof Error ? err.message : String(err);
    }
    expect(errorMessage).toContain("Route conflict");
    expect(errorMessage).toContain("other-eng-4120");
    expect(errorMessage).toContain('namespace "preview-ns"');
    expect(errorMessage).not.toContain("deploy rm");
  });
});
