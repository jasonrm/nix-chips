nix-chips is a reproducible development environment for projects using thin wrappers around NixOS modules and custom NixOS-like modules providing configurable services and programs.

For example, Rust projects where Rust Rover or Zed are used, each should be auto-configured to use a specific rust/cargo toolchain. Similar for PHP, Java, etc.

[supervisord-go](https://github.com/ochinchina/supervisord) is used to run the services as it (usually) cleans up after running processes and many existing NixOS services that use systemd can be mapped to supervisord concepts. A custom [systemd-tmpfiles](https://github.com/jasonrm/systemd-tmpfiles) implementation is used to create temporary directories that would otherwise be created by systemd.

Rather than try to force nix flakes to be impure, per-user and per-machine nix modules are used. While this does "leak" information about the user's paths to git repositories, it also means that the configuration of other users of the project are inspectable. Good for reducing "works on my machine" issues, as well as making it easier to share configurations between users.

[arcanum](https://github.com/bitnixdev/arcanum) provides optional encrypted-secret support for nix-chips development shells using the [age](https://github.com/FiloSottile/age) library and per-machine SSH host keys.

## Nix Flake Template

```
nix flake new -t github:jasonrm/nix-chips project-dir
cd project-dir
git init
git add .
nix run .#init-dev-shell <github-username>
direnv allow
```

```shell
# setup secrets
arcanum edit secrets/project.env.age
```

## Manual Setup

### `flake.nix`

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    nixpkgs-staging.url = "github:jasonrm/nixpkgs-staging";
    nixpkgs-staging.inputs.nixpkgs.follows = "nixpkgs";

    chips.url = "github:jasonrm/nix-chips";
    chips.inputs.nixpkgs.follows = "nixpkgs";
    chips.inputs.nixpkgs-staging.follows = "nixpkgs-staging";

    arcanum.url = "github:bitnixdev/arcanum";
    arcanum.inputs.nixpkgs.follows = "nixpkgs";
    arcanum.inputs.nixpkgs-staging.follows = "nixpkgs-staging";
    arcanum.inputs.chips.follows = "chips";
  };

  outputs = inputs @ {chips, arcanum, ...}:
    chips.lib.mkFlake {
      inherit inputs;
      sources = {
        devShells = ./nix/devShells;
        packages = ./nix/packages;
        nixosModules = ./nix/nixosModules;
        dockerImages = ./nix/dockerImages;
      };
      modules.chips = [arcanum.chipsModules.default];
      nixpkgs.overlays = [arcanum.overlays.default];
    };
}
```

### `.envrc`

```
if ! has nix_direnv_version || ! nix_direnv_version 3.1.2; then
  source_url "https://raw.githubusercontent.com/nix-community/nix-direnv/3.1.2/direnvrc" "sha256-Di03ad3a0ueGi6CGrfhrQzyGdQIg9APXIPCAMNQgWYM="
fi
source_env_if_exists .envrc.private
dev_shell="${USER}${PROFILE:+.${PROFILE}}"
if [[ -z "${PROFILE:-}" && ! -f "nix/devShells/${USER}.nix" && ! -f "nix/devShells/${USER}/default.nix" ]]; then
  dev_shell=default
fi
use flake ".#${dev_shell}"
# layout php
# layout node
```

`.envrc` is committed to the repository. Use `.envrc.private` for local overrides.

### devShell hooks

Routine no-op messages (unchanged mutable files, already-configured loopback
aliases and DNS resolvers) are quiet by default. To show them, put
`export NIX_CHIPS_VERBOSE=1` in `.envrc.private` (loaded before `use flake`),
then run `direnv reload`. Unset it or set it to `0` to restore quiet output.
The same flag works with `nix develop` and standalone setup commands.
File creation/change notices, diffs, setup actions, warnings, and errors remain
visible. This flag does not control direnv's own logging or custom hooks.
Custom hooks can use `if [ "${NIX_CHIPS_VERBOSE:-0}" = 1 ]; then ...; fi`
for their routine status messages.

Modules contribute two kinds of hooks. `devShell.activationHooks` run on every activation and only export environment (for example loading decrypted env files). `devShell.shellHooks` are the setup hooks that write project state: symlinked generated configs (`Taskfile.yml`, `lefthook.yml`, ...), decrypted secrets, mutable files.

Setup hooks run once per *generation* per entry directory. A generation is one fresh evaluation of the flake by nix-direnv, which happens on `direnv reload` or when `flake.nix` / `flake.lock` is newer than the cache. Entering the directory again or opening a new terminal only reloads the cached environment. Concurrent setup runs that share `dir.data` are serialized across the generation check, hooks, and marker update. Consequences:

- `direnv reload` re-applies the configuration and recreates deleted generated files. There is no force flag.
- Edits to files nix-direnv does not watch (for example `nix/devShells/*.nix`) take effect on the next `direnv reload`.
- A cached shell that is older than a generation already applied from another directory prints `nix-chips: setup hooks skipped ...` and writes nothing until it is reloaded.
- `nix develop` runs the setup hooks on every entry.

Markers live at `<dir.data>/.dev-shell.gen` and `<dir.data>/.dev-shell.gen.d/`; the setup lock is `<dir.data>/.dev-shell.lock`. Delete `.dev-shell.gen` to reset.

### Sibling checkouts sharing one flake

When several sibling directories use the same flake (`use flake path:../dev-env#...`), give them one nix-direnv cache so that a `direnv reload` in any of them renews the environment for all; the others pick it up on their next entry and refresh their per-directory outputs once. nix-direnv keys its cache file on the exact `use flake` string and stores it in `direnv_layout_dir`, so every sibling must use the identical string and the same layout dir:

```
flake_dir=$(realpath ../dev-env)   # inside the flake repository itself: realpath .
direnv_layout_dir() {
  echo "${XDG_CACHE_HOME:-$HOME/.cache}/direnv/layouts/$(sha1sum <<<"$flake_dir" | head -c40)-$(basename "$flake_dir")"
}
use flake "path:$flake_dir#${USER}${PROFILE:+.${PROFILE}}"
```

`--override-input` arguments are not part of that key. Prefer `direnv reload` over `nix-direnv-reload`, which is written for whichever sibling evaluated last. Do not mix different `use flake` strings in one layout dir; nix-direnv clears the whole cache on renewal, so they would evict each other.

## Mutable project files

Use `project.mutableFiles` for repository-local configuration that an application must be able to modify. Unlike a Nix store symlink, each file is copied into the project. Existing files are diffed and backed up as `<name>.<hash>.bak` before replacement.

```nix
{pkgs, ...}: let
  json = pkgs.formats.json {};
in {
  project.mutableFiles = {
    ".zed/settings.json" = {
      source = json.generate "zed-settings.json" {
        format_on_save = "on";
      };
      merge = "json";
    };

    ".toolrc".text = ''
      managed=true
    '';
  };
}
```

The `json`, `toml`, and `yaml` merge modes recursively overlay the Nix-managed source onto the existing file, preserving keys that exist only in the local file. The default merge mode is `none`. Paths are relative to `dir.project`, or to the directory where the shell is entered when `dir.project` is unset.

## Use

```shell
task dev
# or, to see what will be started
supervisord-debug
# or, to renew certificates without starting services
task lego-renew
```

### Task terminal status

The nix-chips overlay supplies `pkgs.go-task` from
[jasonrm/task's osc-7501 branch](https://github.com/jasonrm/task/tree/osc-7501),
pinned in `flake.lock`. Task reports its own lifecycle through OSC 7501 for
Rex and other supporting terminals.

Reporting defaults to `auto` (terminal stderr, outside CI and `TERM=dumb`).
Use `--terminal-status=auto|always|never` or `TASK_TERMINAL_STATUS` to control
it; even `always` keeps redirected stderr clean.

Reload the development shell to pick up the package and regenerate `Taskfile.yml`.
Run `nix build .#checks.aarch64-darwin.taskfile` to check generation and real Task
execution (substitute your system as needed).

## Docs

```shell
# generate docs/public/data and start Vite
task docs-dev

# generate docs/public/data and build docs/dist
task docs-build
```
