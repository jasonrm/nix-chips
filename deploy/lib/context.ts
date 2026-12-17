import { existsSync } from "node:fs";
import { basename, resolve } from "node:path";

export interface WorkspaceInfo {
  root: string;
  branch: string | null;
  rev: string;
}

const TICKET_PATTERN = /(?:^|[^a-z0-9])([a-z]{2,6}-\d+)(?=$|[^a-z0-9])/i;

/**
 * Convert an inferred branch, bookmark, or workspace name into a valid
 * lowercase DNS label (<= 32 chars, internal hyphens only).
 * If a ticket prefix like `eng-3189` is present, prefer that compact slug.
 */
export function sanitizeEnvSlug(raw: string): string {
  const trimmed = raw.trim();
  const ticketMatch = trimmed.match(TICKET_PATTERN);
  const base = ticketMatch?.[1] ?? trimmed;

  const slug = base
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 32)
    .replace(/-+$/g, "");

  if (!slug) {
    throw new Error(
      `Cannot derive a valid DNS environment slug from "${raw}".`,
    );
  }
  return slug;
}

/**
 * Normalize an explicit `--env` slug into a valid lowercase DNS label
 * without applying TICKET_PATTERN truncation (preserving suffixes like
 * `eng-4120-<10-hex>`).
 */
export function normalizeExplicitEnvSlug(raw: string): string {
  const slug = raw
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 63)
    .replace(/-+$/g, "");

  if (!slug) {
    throw new Error(
      `Cannot derive a valid DNS environment slug from "${raw}".`,
    );
  }
  return slug;
}

export function detectHostSystem(
  platform: string = process.platform,
  arch: string = process.arch,
): string {
  const nixArch =
    arch === "arm64" ? "aarch64" : arch === "x64" ? "x86_64" : arch;
  const nixOs = platform === "darwin" ? "darwin" : "linux";
  return `${nixArch}-${nixOs}`;
}

function runQuiet(cmd: string[], cwd: string): string | null {
  try {
    const proc = Bun.spawnSync(cmd, {
      cwd,
      stdout: "pipe",
      stderr: "pipe",
      env: { ...process.env, PAGER: "cat" },
    });
    if (proc.exitCode !== 0) {
      return null;
    }
    const text = proc.stdout.toString().trim();
    return text.length > 0 ? text : null;
  } catch {
    return null;
  }
}

export function detectWorkspaceInfo(cwd: string): WorkspaceInfo {
  const jjRoot = runQuiet(["jj", "--no-pager", "root"], cwd);
  if (jjRoot) {
    // Prefer the closest bookmark on @ or its nearest bookmarked ancestor.
    const bookmarksRaw = runQuiet(
      [
        "jj",
        "--no-pager",
        "log",
        "-r",
        "heads(::@ & bookmarks())",
        "--no-graph",
        "-T",
        'local_bookmarks.map(|b| b.name()).join("\\n") ++ "\\n"',
      ],
      jjRoot,
    );
    const bookmarks = (bookmarksRaw ?? "")
      .split(/\r?\n/)
      .map((s) => s.trim())
      .filter((s) => s.length > 0);
    const preferred =
      bookmarks.find((b) => b !== "main" && b !== "master") ??
      bookmarks[0] ??
      null;
    const rev =
      runQuiet(
        [
          "jj",
          "--no-pager",
          "log",
          "-r",
          "@",
          "--no-graph",
          "-T",
          'change_id.short(8) ++ "-" ++ commit_id.short(8)',
        ],
        jjRoot,
      ) ?? "";
    return {
      root: jjRoot,
      branch: preferred,
      rev,
    };
  }

  const gitRoot = runQuiet(["git", "rev-parse", "--show-toplevel"], cwd);
  if (gitRoot) {
    const branch = runQuiet(
      ["git", "rev-parse", "--abbrev-ref", "HEAD"],
      gitRoot,
    );
    const rev =
      runQuiet(["git", "rev-parse", "--short=8", "HEAD"], gitRoot) ?? "";
    return {
      root: gitRoot,
      branch: branch && branch !== "HEAD" ? branch : null,
      rev,
    };
  }

  return {
    root: resolve(cwd),
    branch: null,
    rev: "",
  };
}

export function inferEnvSlug(
  explicitEnv: string | undefined,
  workspace: WorkspaceInfo,
): string {
  if (explicitEnv !== undefined && explicitEnv.trim() !== "") {
    return normalizeExplicitEnvSlug(explicitEnv);
  }
  if (workspace.branch) {
    return sanitizeEnvSlug(workspace.branch);
  }
  return sanitizeEnvSlug(basename(workspace.root));
}

export function resolveFlakeRef(
  explicitFlake: string | undefined,
  envFlake: string | undefined,
  workspaceRoot: string,
): string {
  const chosen = explicitFlake ?? envFlake;
  if (chosen) {
    if (
      chosen.startsWith("github:") ||
      chosen.startsWith("git+") ||
      chosen.startsWith("path:") ||
      chosen.startsWith("flake:")
    ) {
      return chosen;
    }
    return `path:${resolve(chosen)}`;
  }

  if (existsSync(resolve(workspaceRoot, "flake.nix"))) {
    return `path:${resolve(workspaceRoot)}`;
  }

  throw new Error(
    `No flake.nix found in ${workspaceRoot} and DEPLOY_FLAKE is not set. Pass --flake <path> or enable programs.deploy in your devShell.`,
  );
}
