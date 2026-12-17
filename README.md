nix-chips is a reproducible development environment, service supervision, and deployment toolkit built on Nix modules.

For example, Rust, PHP, Node.js, and Bun projects can provision canonical toolchains (`toolchains.*`), opt-in tasks and IDE integrations (`programs.*`), local services (`services.managed` / `services.*`), and Nomad deployments (`nomadJobs.*`).

[supervisord-go](https://github.com/ochinchina/supervisord) manages local development processes with structured readiness checks (`wait4x`), restart policies, and edge routing via HAProxy or Traefik (`project.proxy`). File, directory, shim, and `.env` synchronization is handled by the compiled `chips-sync` binary (`project.{files,directories,shims,retireFiles}` and `secrets.*`).

Rather than forcing Nix flakes to be impure, per-user and per-machine Nix modules can live alongside shared project modules under `nix/devShells/`.

## Nix Flake Template

```sh
nix flake new -t github:jasonrm/nix-chips project-dir
cd project-dir
git init
git add .
nix run .#init-dev-shell <github-username>
direnv allow
```

## Manual Setup

### `flake.nix`

`chips.lib.mkFlake` accepts either a single module/attrset or a list of composable kit modules:

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    nixpkgs-staging.url = "github:jasonrm/nixpkgs-staging";
    nixpkgs-staging.inputs.nixpkgs.follows = "nixpkgs";

    chips.url = "github:jasonrm/nix-chips";
    chips.inputs.nixpkgs.follows = "nixpkgs";
    chips.inputs.nixpkgs-staging.follows = "nixpkgs-staging";
  };

  outputs = inputs @ {chips, ...}:
    chips.lib.mkFlake [
      # Optional external kits (e.g. org defaults or secrets decryptor modules)
      {
        inherit inputs;
        sources = {
          devShells = ./nix/devShells;
          packages = ./nix/packages;
          nixosModules = ./nix/nixosModules;
          dockerImages = ./nix/dockerImages;
          nomadJobs = ./nix/nomadJobs;
        };
      }
    ];
}
```

### `chips.lib`

- `chips.lib.apiVersion`: `2`
- `chips.lib.capabilities`: `{ nomadJobs = true; secrets = true; files = true; managedServices = true; chipsSync = true; }`
- `chips.lib.testing.evalModule` / `chips.lib.testing.mkEvalCheck`: module evaluation helpers with enforced `assertions` and `warnings`
- `chips.lib.traefik`: Traefik `hostRegexp` / `withDomains` helpers

### `.envrc`

```sh
if ! has nix_direnv_version || ! nix_direnv_version 3.1.2; then
  source_url "https://raw.githubusercontent.com/nix-community/nix-direnv/3.1.2/direnvrc" "sha256-Di03ad3a0ueGi6CGrfhrQzyGdQIg9APXIPCAMNQgWYM="
fi
source_env_if_exists .envrc.private
dev_shell="${USER}${PROFILE:+.${PROFILE}}"
if [[ -z "${PROFILE:-}" && ! -f "nix/devShells/${USER}.nix" && ! -f "nix/devShells/${USER}/default.nix" ]]; then
  dev_shell=default
fi
use flake ".#${dev_shell}"
```

`.envrc` is committed to the repository. Use `.envrc.private` for local overrides.

### Directory & Workspace Layout

- `dir.project`: `null` by default (bare shells without `dir.project` or setup hooks do not create `.chips/`). Set to your checkout root (e.g. `"/path/to/repo"`) to anchor runtime state.
- `dir.data`: defaults to `"${dir.project}/.chips"` when `dir.project != null` (or `".chips"`).
- `dir.log`: defaults to `"${dir.data}/logs"`.
- `workspace.{root,repositories,allowJjWorkspaces}`: declare multi-repository checkouts and automatically include sibling `.jj-workspaces` directories in `devShell.allowedProjectDirectories`.

### `devShell.env`, `devShell.pathAdditions`, and `devShell.hooks`

`devShell.env` exports shell-escaped environment variables (`attrsOf str`), and `devShell.pathAdditions` safely appends absolute or project-relative directories to `PATH`.

`devShell.hooks` replaces raw shell/activation hooks with named, phase-ordered hooks:

- `phase`: `"dirs" | "secrets" | "files" | "setup" | "activate"`
- `after` / `before`: explicit dependency edges within a phase (checked for cycles and unknown hooks at Nix evaluation time)
- `when`:
  - `"generation"` (default): runs once per `nix-direnv` cache generation per entry directory
  - `"always"`: runs on every shell entry, including cached `direnv` entries
  - `{ watchFiles = [ ... ]; }`: re-runs whenever the generation changes or any watched file's presence/mtime/size/sha256 changes (stamp stored at `<dir.data>/.dev-shell.watch.<hookName>`)
- `onError`: `"fail"` (abort setup, skip stamp) or `"warn"` (log warning, continue, skip stamp so it retries next entry)

Non-`activate` phases run inside an isolated modern Bash process (`dev-shell-setup`), preventing `set -euo pipefail` or internal variables from leaking into interactive shells or `direnv`. Only `phase = "activate"` hooks are sourced in the outer shell (for environment exports).

Routine no-op messages are quiet by default; set `export NIX_CHIPS_VERBOSE=1` in `.envrc.private` and run `direnv reload` to enable verbose output.

Markers live at `<dir.data>/.dev-shell.gen`, `<dir.data>/.dev-shell.gen.d/`, and `<dir.data>/.dev-shell.watch.<hookName>`; the setup lock is `<dir.data>/.dev-shell.lock`. Delete `.dev-shell.gen` to reset generation-gated hooks.

### Sibling checkouts sharing one flake

When several sibling directories use the same flake (`use flake path:../dev-env#...`), give them one `nix-direnv` cache so that a `direnv reload` in any of them renews the environment for all:

```sh
flake_dir=$(realpath ../dev-env)   # inside the flake repository itself: realpath .
direnv_layout_dir() {
  echo "${XDG_CACHE_HOME:-$HOME/.cache}/direnv/layouts/$(sha1sum <<<"$flake_dir" | head -c40)-$(basename "$flake_dir")"
}
use flake "path:$flake_dir#${USER}${PROFILE:+.${PROFILE}}"
```

`--override-input` arguments are not part of that key. Prefer `direnv reload` over `nix-direnv-reload`.

## Declarative Files, Directories & Shims (`project.*`)

Use `project.directories`, `project.shims`, `project.files`, and `project.retireFiles` (powered by `chips-sync`) instead of ad-hoc setup scripts:

```nix
{pkgs, ...}: let
  json = pkgs.formats.json {};
in {
  project = {
    directories."${config.dir.data}/cache".mode = "0755";
    shims.my-tool = pkgs.hello;

    files = {
      ".zed/settings.json" = {
        targets = ["."];
        strategy = "merge"; # "symlink" | "copy" | "merge" | "jsonPatch" | "dirSync"
        format = "jsonc";   # "raw" | "json" | "jsonc" | "toml" | "yaml"
        source = json.generate "zed-settings.json" {
          format_on_save = "on";
        };
        backup = "dataDir"; # stores backups in <dir.data>/backups/
        gitIgnore = true;
      };

      ".toolrc" = {
        strategy = "copy";
        text = ''
          managed=true
        '';
      };
    };
  };
}
```

## Encrypted Secrets (`secrets.*`)

Enable `secrets.enable = true` to compose multi-root ciphertext trees (`secrets.sources`), declare collections (`secrets.collections`), compose runtime `.env` files (`secrets.composedEnv`), and validate key schemas without writing plaintext secrets to `/nix/store`. Set `secrets.decryptCommand` or pair with an external decryptor flake module (such as `arcanum`).

## Toolchains, Programs & Services

- **Toolchains (`toolchains.{nodejs,bun,php,rust}`)**: pure runtime provisioning without opinionated tasks or git hooks.
- **Programs (`programs.*`)**: opt-in Taskfile, Lefthook, Zed, Jujutsu, Rust, PHP, Lego, Deploy, and Supervisord presets (`enableHooks = false` by default).
- **Services (`services.managed` & `services.*`)**: native service modules (`haproxy`, `mysql`, `phpfpm`, `redis`, `rabbitmq`, `mailpit`, `victorialogs`, `garage`, `elasticmq`, etc.) with central `ports.allocations` collision checking and unified `project.proxy` (`"haproxy" | "traefik" | "none"`).

## Use

```shell
task dev
# or, to see what will be started
supervisord-debug
# or, to renew certificates without starting services
task lego-renew
```

`programs.taskfile` uses upstream `pkgs.go-task` from nixpkgs directly.

## Docs

```shell
# generate docs/public/data and start Vite
task docs-dev

# generate docs/public/data and build docs/dist
task docs-build
```
