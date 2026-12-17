import type { CliOptions, Subcommand } from "./types.ts";

export const USAGE = `Usage: deploy [command] [options]
Commands: [env] | ls | status | endpoints | logs [e] [t] | exec [e] -- <cmd> | open | rm | secrets sync
Options: -n/--namespace --region -e/--env -j/--job -f/--flake --src --target-host --target-system
  --base-domain --nomad-addr --nomad-token --auth-method (none|tsidp) --arcanum-identity
  --dry-run --skip-secrets --skip-build --no-wait --json -a/--all -g/--group --task --stderr --follow -h`;

const STR = new Set([
  "namespace",
  "region",
  "env",
  "job",
  "flake",
  "src",
  "targetHost",
  "targetSystem",
  "baseDomain",
  "nomadAddr",
  "nomadToken",
  "authMethod",
  "arcanumIdentity",
  "group",
  "task",
]);
const BOOL = new Set([
  "dryRun",
  "skipSecrets",
  "skipBuild",
  "noWait",
  "json",
  "all",
  "stderr",
  "follow",
]);
const SHORT: Record<string, string> = {
  n: "namespace",
  e: "env",
  j: "job",
  f: "flake",
  g: "group",
  a: "all",
};
const CMDS: Record<string, Subcommand> = {
  help: "help",
  ls: "ls",
  list: "ls",
  logs: "logs",
  open: "open",
  rm: "rm",
  delete: "rm",
  destroy: "rm",
  status: "status",
  endpoints: "endpoints",
  exec: "exec",
  run: "run",
};

export function parseArgs(argv: string[]): CliOptions {
  const opts: CliOptions = {
    command: "run",
    positional: [],
    execCommand: [],
    dryRun: false,
    skipSecrets: false,
    skipBuild: false,
    noWait: false,
    json: false,
    all: false,
    stderr: false,
    follow: false,
  };
  const bag = opts as unknown as Record<string, unknown>;
  let afterDash = false;
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === undefined) continue;
    if (!afterDash && arg === "--") {
      afterDash = true;
      continue;
    }
    if (afterDash) {
      opts.execCommand.push(arg);
      continue;
    }
    if (!arg.startsWith("-")) {
      opts.positional.push(arg);
      continue;
    }
    const eq = arg.indexOf("=");
    const flag = eq >= 0 ? arg.slice(0, eq) : arg;
    if (flag === "-h" || flag === "--help") return { ...opts, command: "help" };
    const key = flag.startsWith("--")
      ? flag.slice(2).replace(/-([a-z])/g, (_, c: string) => c.toUpperCase())
      : SHORT[flag.slice(1)];
    if (key && BOOL.has(key)) {
      bag[key] = true;
    } else if (key && STR.has(key)) {
      const val = eq >= 0 ? arg.slice(eq + 1) : argv[++i];
      if (val === undefined) throw new Error(`Missing value for ${flag}`);
      bag[key] = val;
    } else {
      throw new Error(`Unknown option: ${flag}`);
    }
  }
  const [first, second] = opts.positional;
  if (first === "secrets") {
    if (second !== "sync") {
      throw new Error(`Unknown secrets subcommand: ${second ?? ""}`);
    }
    opts.command = "secrets-sync";
    opts.positional.splice(0, 2);
  } else if (first && CMDS[first]) {
    opts.command = CMDS[first];
    opts.positional.shift();
  }
  if (!opts.env && opts.positional[0] && opts.command !== "ls") {
    opts.env = opts.positional[0];
  }
  if (opts.command === "logs" && !opts.task && opts.positional[1]) {
    opts.task = opts.positional[1];
  }
  return opts;
}
