import type { CliOptions, Subcommand } from "./types.ts";

export const USAGE = `Usage: deploy [command] [options]

Commands:
  deploy [env]                 Build, sync secrets, and deploy (default)
  deploy ls                    List nix-chips managed jobs in the namespace
  deploy status [env]          Show allocation and task status for a deployed job
  deploy endpoints [env]       Show registered service endpoints for a deployed job
  deploy logs [env] [task]     Show or follow task logs for a deployed job
  deploy exec [env] -- <cmd>   Execute a command inside a running allocation task
  deploy open [env]            Open the primary URL for a deployed job
  deploy rm [env]              Stop and purge a job (and purgeable Nomad Variables)
  deploy secrets sync [env]    Decrypt Arcanum secrets and sync Nomad Variables only
  deploy help                  Show this help message

Options:
  -n, --namespace <name>       Target Nomad namespace (env: NOMAD_NAMESPACE)
      --region <name>          Target Nomad region (env: NOMAD_REGION)
  -e, --env <slug>             Preview environment slug (inferred from jj/git if omitted)
  -j, --job <attr>             nomadJobs.<attr> to deploy (env: DEPLOY_JOB)
  -f, --flake <path-or-ref>    Flake containing nomadJobs (env: DEPLOY_FLAKE, default: .)
      --src <dir>              Source directory passed as deploy.src (default: workspace root)
      --target-host <uri>      Nix SSH store URI (env: DEPLOY_TARGET_HOST)
      --target-system <arch>   Target system arch (env: DEPLOY_TARGET_SYSTEM, default: x86_64-linux)
      --base-domain <domain>   Preview base domain (env: DEPLOY_BASE_DOMAIN)
      --nomad-addr <url>       Nomad HTTP API URL (env: NOMAD_ADDR)
      --nomad-token <token>    Nomad ACL token (env: NOMAD_TOKEN)
      --auth-method <method>   Auth method when NOMAD_TOKEN is unset: none | tsidp (env: DEPLOY_AUTH_METHOD)
      --arcanum-identity <p>   SSH private key for arcanum decrypt (env: ARCANUM_IDENTITY)
      --dry-run                Preview plan/diff without mutating Nomad or running builds
      --skip-secrets           Skip Arcanum -> Nomad Variable sync
      --skip-build             Skip Nix builds and nix copy; submit evaluated job only
      --no-wait                Return immediately after submitting the Nomad job
      --json                   Emit machine-readable JSON output
  -a, --all                    Include unmanaged jobs (ls) or all matching tasks/groups (logs)
  -g, --group <name>           Target task group (logs, exec, status)
      --task <name>            Task name for \`deploy logs\` or \`deploy exec\`
      --stderr                 Read stderr instead of stdout for \`deploy logs\`
      --follow                 Follow log output for \`deploy logs\`
  -h, --help                   Show this help message
`;

function takeValue(
  argv: string[],
  index: number,
  flag: string,
  inlineValue?: string,
): { value: string; nextIndex: number } {
  if (inlineValue !== undefined) {
    return { value: inlineValue, nextIndex: index };
  }
  const next = argv[index + 1];
  if (next === undefined) {
    throw new Error(`Missing value for ${flag}`);
  }
  return { value: next, nextIndex: index + 1 };
}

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

  let stopFlags = false;
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === undefined) continue;
    if (!stopFlags && arg === "--") {
      stopFlags = true;
      continue;
    }
    if (stopFlags) {
      opts.execCommand.push(arg);
      continue;
    }
    if (arg.startsWith("-")) {
      const eq = arg.indexOf("=");
      const flag = eq >= 0 ? arg.slice(0, eq) : arg;
      const inline = eq >= 0 ? arg.slice(eq + 1) : undefined;

      switch (flag) {
        case "-h":
        case "--help":
          opts.command = "help";
          return opts;
        case "-n":
        case "--namespace": {
          const r = takeValue(argv, i, flag, inline);
          opts.namespace = r.value;
          i = r.nextIndex;
          break;
        }
        case "--region": {
          const r = takeValue(argv, i, flag, inline);
          opts.region = r.value;
          i = r.nextIndex;
          break;
        }
        case "-e":
        case "--env": {
          const r = takeValue(argv, i, flag, inline);
          opts.env = r.value;
          i = r.nextIndex;
          break;
        }
        case "-j":
        case "--job": {
          const r = takeValue(argv, i, flag, inline);
          opts.job = r.value;
          i = r.nextIndex;
          break;
        }
        case "-f":
        case "--flake": {
          const r = takeValue(argv, i, flag, inline);
          opts.flake = r.value;
          i = r.nextIndex;
          break;
        }
        case "--src": {
          const r = takeValue(argv, i, flag, inline);
          opts.src = r.value;
          i = r.nextIndex;
          break;
        }
        case "--target-host": {
          const r = takeValue(argv, i, flag, inline);
          opts.targetHost = r.value;
          i = r.nextIndex;
          break;
        }
        case "--target-system": {
          const r = takeValue(argv, i, flag, inline);
          opts.targetSystem = r.value;
          i = r.nextIndex;
          break;
        }
        case "--base-domain": {
          const r = takeValue(argv, i, flag, inline);
          opts.baseDomain = r.value;
          i = r.nextIndex;
          break;
        }
        case "--nomad-addr": {
          const r = takeValue(argv, i, flag, inline);
          opts.nomadAddr = r.value;
          i = r.nextIndex;
          break;
        }
        case "--nomad-token": {
          const r = takeValue(argv, i, flag, inline);
          opts.nomadToken = r.value;
          i = r.nextIndex;
          break;
        }
        case "--auth-method": {
          const r = takeValue(argv, i, flag, inline);
          opts.authMethod = r.value;
          i = r.nextIndex;
          break;
        }
        case "--arcanum-identity": {
          const r = takeValue(argv, i, flag, inline);
          opts.arcanumIdentity = r.value;
          i = r.nextIndex;
          break;
        }
        case "-g":
        case "--group": {
          const r = takeValue(argv, i, flag, inline);
          opts.group = r.value;
          i = r.nextIndex;
          break;
        }
        case "--task": {
          const r = takeValue(argv, i, flag, inline);
          opts.task = r.value;
          i = r.nextIndex;
          break;
        }
        case "--dry-run":
          opts.dryRun = true;
          break;
        case "--skip-secrets":
          opts.skipSecrets = true;
          break;
        case "--skip-build":
          opts.skipBuild = true;
          break;
        case "--no-wait":
          opts.noWait = true;
          break;
        case "--json":
          opts.json = true;
          break;
        case "-a":
        case "--all":
          opts.all = true;
          break;
        case "--stderr":
          opts.stderr = true;
          break;
        case "--follow":
          opts.follow = true;
          break;
        default:
          throw new Error(`Unknown option: ${flag}`);
      }
      continue;
    }

    opts.positional.push(arg);
  }

  const first = opts.positional[0];
  if (first === "help") {
    opts.command = "help";
    opts.positional.shift();
  } else if (first === "ls" || first === "list") {
    opts.command = "ls";
    opts.positional.shift();
  } else if (first === "logs") {
    opts.command = "logs";
    opts.positional.shift();
  } else if (first === "open") {
    opts.command = "open";
    opts.positional.shift();
  } else if (first === "rm" || first === "delete" || first === "destroy") {
    opts.command = "rm";
    opts.positional.shift();
  } else if (first === "status") {
    opts.command = "status";
    opts.positional.shift();
  } else if (first === "endpoints") {
    opts.command = "endpoints";
    opts.positional.shift();
  } else if (first === "exec") {
    opts.command = "exec";
    opts.positional.shift();
  } else if (first === "secrets") {
    const sub = opts.positional[1];
    if (sub !== "sync") {
      throw new Error(
        `Unknown secrets subcommand: ${sub ?? "(missing)"}. Expected: deploy secrets sync`,
      );
    }
    opts.command = "secrets-sync";
    opts.positional.splice(0, 2);
  } else if (first === "run") {
    opts.command = "run";
    opts.positional.shift();
  } else {
    opts.command = "run" satisfies Subcommand;
  }

  if (!opts.env && opts.positional.length > 0 && opts.command !== "ls") {
    opts.env = opts.positional[0];
  }
  if (opts.command === "logs" && !opts.task && opts.positional.length > 1) {
    opts.task = opts.positional[1];
  }

  return opts;
}
