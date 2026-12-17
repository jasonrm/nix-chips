import { existsSync } from "node:fs";
import { basename, resolve } from "node:path";

export type WorkspaceInfo = {
  root: string;
  branch: string | null;
  rev: string;
};

const TICKET_RE = /(?:^|[^a-z0-9])([a-z]{2,6}-\d+)(?=$|[^a-z0-9])/i;

function dnsLabel(raw: string, max: number): string {
  const s = raw
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, max)
    .replace(/-+$/g, "");
  if (!s) throw new Error(`Invalid DNS env slug from "${raw}".`);
  return s;
}

export const sanitizeEnvSlug = (raw: string) =>
  dnsLabel(raw.trim().match(TICKET_RE)?.[1] ?? raw, 32);

export const normalizeExplicitEnvSlug = (raw: string) => dnsLabel(raw, 63);

export function detectHostSystem(
  platform: string = process.platform,
  arch: string = process.arch,
): string {
  const a = arch === "arm64" ? "aarch64" : arch === "x64" ? "x86_64" : arch;
  return `${a}-${platform === "darwin" ? "darwin" : "linux"}`;
}

function runQuiet(cmd: string[], cwd: string): string | null {
  try {
    const p = Bun.spawnSync(cmd, {
      cwd,
      stdout: "pipe",
      stderr: "pipe",
      env: { ...process.env, PAGER: "cat" },
    });
    return p.exitCode === 0 ? p.stdout.toString().trim() || null : null;
  } catch {
    return null;
  }
}

export function detectWorkspaceInfo(cwd: string): WorkspaceInfo {
  const jj = (d: string, ...a: string[]) =>
    runQuiet(["jj", "--no-pager", ...a], d);
  const jjRoot = jj(cwd, "root");
  if (jjRoot) {
    const bmTpl = 'local_bookmarks.map(|b| b.name()).join("\\n") ++ "\\n"';
    const bm = (
      jj(
        jjRoot,
        "log",
        "-r",
        "heads(::@ & bookmarks())",
        "--no-graph",
        "-T",
        bmTpl,
      ) ?? ""
    )
      .split(/\r?\n/)
      .map((s) => s.trim())
      .filter(Boolean);
    const branch = bm.find((b) => b !== "main" && b !== "master") ?? bm[0];
    const revTpl = 'change_id.short(8) ++ "-" ++ commit_id.short(8)';
    const rev = jj(jjRoot, "log", "-r", "@", "--no-graph", "-T", revTpl) ?? "";
    return { root: jjRoot, branch: branch ?? null, rev };
  }
  const git = (d: string, ...a: string[]) => runQuiet(["git", ...a], d);
  const gitRoot = git(cwd, "rev-parse", "--show-toplevel");
  if (gitRoot) {
    const b = git(gitRoot, "rev-parse", "--abbrev-ref", "HEAD");
    const rev = git(gitRoot, "rev-parse", "--short=8", "HEAD") ?? "";
    return { root: gitRoot, branch: b && b !== "HEAD" ? b : null, rev };
  }
  return { root: resolve(cwd), branch: null, rev: "" };
}

export const inferEnvSlug = (env: string | undefined, ws: WorkspaceInfo) =>
  env?.trim()
    ? normalizeExplicitEnvSlug(env)
    : sanitizeEnvSlug(ws.branch ?? basename(ws.root));

export function resolveFlakeRef(
  explicit: string | undefined,
  fromEnv: string | undefined,
  wsRoot: string,
): string {
  const ref = explicit ?? fromEnv;
  if (ref) {
    return /^(github:|git\+|path:|flake:)/.test(ref)
      ? ref
      : `path:${resolve(ref)}`;
  }
  if (existsSync(resolve(wsRoot, "flake.nix")))
    return `path:${resolve(wsRoot)}`;
  throw new Error(`No flake.nix in ${wsRoot} and DEPLOY_FLAKE is unset.`);
}
