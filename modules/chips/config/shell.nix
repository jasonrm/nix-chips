{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit
    (lib)
    all
    attrNames
    concatLists
    concatMap
    concatMapStringsSep
    concatStringsSep
    escapeShellArg
    escapeShellArgs
    filter
    filterAttrs
    hasPrefix
    listToAttrs
    literalExpression
    literalMD
    mapAttrsToList
    mkEnableOption
    mkOption
    optional
    optionalString
    sort
    types
    unique
    ;

  cfg = config.devShell;
  coreutils = "${pkgs.coreutils}/bin";

  envKeyRegex = "^[A-Za-z_][A-Za-z0-9_]*$";
  invalidEnvKeys = filter (k: builtins.match envKeyRegex k == null) (attrNames cfg.env);
  emptyPathAdditions = filter (p: p == "") cfg.pathAdditions;

  allHookNames = attrNames cfg.hooks;
  unknownHookRefs = concatLists (
    mapAttrsToList (
      name: h:
        map (ref: "hook '${name}' references unknown hook '${ref}' in after") (
          filter (ref: !(builtins.elem ref allHookNames)) h.after
        )
        ++ map (ref: "hook '${name}' references unknown hook '${ref}' in before") (
          filter (ref: !(builtins.elem ref allHookNames)) h.before
        )
    )
    cfg.hooks
  );

  phaseOrder = ["dirs" "secrets" "files" "setup" "activate"];
  nonActivatePhases = ["dirs" "secrets" "files" "setup"];
  phaseIndex = {
    dirs = 0;
    secrets = 1;
    files = 2;
    setup = 3;
    activate = 4;
  };

  phaseOrderViolations = concatLists (
    mapAttrsToList (
      name: h: let
        myIdx = phaseIndex.${h.phase};
      in
        concatMap (
          ref:
            if builtins.elem ref allHookNames && phaseIndex.${cfg.hooks.${ref}.phase} > myIdx
            then ["hook '${name}' (phase '${h.phase}') has after='${ref}' in later phase '${cfg.hooks.${ref}.phase}'"]
            else []
        )
        h.after
        ++ concatMap (
          ref:
            if builtins.elem ref allHookNames && phaseIndex.${cfg.hooks.${ref}.phase} < myIdx
            then ["hook '${name}' (phase '${h.phase}') has before='${ref}' in earlier phase '${cfg.hooks.${ref}.phase}'"]
            else []
        )
        h.before
    )
    cfg.hooks
  );

  activateWhenViolations = mapAttrsToList (
    name: _: "hook '${name}' uses phase = \"activate\" and must set when = \"always\" (activate hooks run on every shell activation for outer-shell exports)"
  ) (filterAttrs (_: h: h.phase == "activate" && h.when != "always") cfg.hooks);

  topoSortPhase = ph: let
    phaseHooks = filterAttrs (_: h: h.phase == ph) cfg.hooks;
    nodes = sort builtins.lessThan (attrNames phaseHooks);
    depsOf = listToAttrs (
      map (n: {
        name = n;
        value = unique (
          filter (d: builtins.elem d nodes) (
            phaseHooks.${n}.after
            ++ filter (m: builtins.elem n phaseHooks.${m}.before) nodes
          )
        );
      })
      nodes
    );
    step = sorted: remaining:
      if remaining == []
      then {
        ok = true;
        order = sorted;
        cycle = [];
      }
      else let
        ready = filter (n: all (d: builtins.elem d sorted) depsOf.${n}) remaining;
      in
        if ready == []
        then {
          ok = false;
          order = sorted;
          cycle = remaining;
        }
        else let
          pick = builtins.head ready;
        in
          step (sorted ++ [pick]) (filter (n: n != pick) remaining);
  in
    step [] nodes;

  topoByPhase = listToAttrs (
    map (ph: {
      name = ph;
      value = topoSortPhase ph;
    })
    phaseOrder
  );

  orderedNonActivateHooks =
    concatMap (
      ph:
        map (name: {
          inherit name;
          hook = cfg.hooks.${name};
        }) (
          if topoByPhase.${ph}.ok
          then topoByPhase.${ph}.order
          else []
        )
    )
    nonActivatePhases;

  orderedActivateHooks =
    map (name: {
      inherit name;
      hook = cfg.hooks.${name};
    }) (
      if topoByPhase.activate.ok
      then topoByPhase.activate.order
      else []
    );

  renderPathAddition = p:
    if hasPrefix "/" p
    then escapeShellArg p
    else if p == "."
    then ''"$PWD"''
    else ''"$PWD"/${escapeShellArg p}'';

  envLines =
    mapAttrsToList (k: v: "export ${k}=${escapeShellArg v}") cfg.env
    ++ optional (cfg.pathAdditions != []) ''export PATH="$PATH":${concatStringsSep ":" (map renderPathAddition cfg.pathAdditions)}'';

  envFile = pkgs.writeText "chips.shell.env" (concatStringsSep "\n" envLines);

  allowedDirs = (optional (config.dir.project != null) config.dir.project) ++ cfg.allowedProjectDirectories;

  checkProjectDirScript = pkgs.writeTextFile {
    name = "chips-check-project-dir";
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      set -euo pipefail
      actual_dir=$(${coreutils}/realpath "$PWD")
      in_project_dir=false
      for expected_dir in ${escapeShellArgs allowedDirs}; do
        expected_dir=$(${coreutils}/realpath -m "$expected_dir")
        case "$actual_dir/" in
          "$expected_dir"/*) in_project_dir=true ;;
        esac
      done
      if [ "$in_project_dir" != true ]; then
        echo "Your devShell configuration has the wrong project directory." >&2
        echo "Expected: ${concatStringsSep ", " allowedDirs} (or a subdirectory)" >&2
        echo "Actual:   $actual_dir" >&2
        exit 1
      fi
    '';
  };

  isPwdData = config.dir.project == null;
  dataDirInit =
    if isPwdData
    then ''__chips_data_dir="$PWD/.chips"''
    else ''__chips_data_dir=${escapeShellArg config.dir.data}'';

  sanitizeHookName = builtins.replaceStrings ["/" " " ":" "*" "?" "[" "]" "\\" "\"" "'" "$"] ["_" "_" "_" "_" "_" "_" "_" "_" "_" "_" "_"];

  hooksHash = builtins.hashString "sha256" (
    builtins.toJSON (
      map (item: {
        inherit (item) name;
        inherit (item.hook) phase after before onError script;
        when =
          if builtins.isAttrs item.hook.when
          then {watchFiles = sort builtins.lessThan item.hook.when.watchFiles;}
          else item.hook.when;
      })
      orderedNonActivateHooks
    )
  );

  renderHookExecution = {
    name,
    hook,
  }: let
    safeName = sanitizeHookName name;
    hookScript = pkgs.writeText "chips-hook-${safeName}" ''
      set -euo pipefail
      ${hook.script}
    '';
    runSubshell = ''
      __chips_hook_rc=0
      set +e
      (
        source ${hookScript}
      )
      __chips_hook_rc=$?
      set -e
    '';
    onFailure = isGeneration: ''
      if [ "$__chips_hook_rc" -ne 0 ]; then
        ${optionalString isGeneration "__chips_gen_failed=1"}
        ${
        if hook.onError == "warn"
        then ''
          echo ${escapeShellArg "nix-chips: warning: hook '${name}' failed with exit code "}"$__chips_hook_rc" >&2
        ''
        else ''
          echo ${escapeShellArg "nix-chips: error: hook '${name}' failed with exit code "}"$__chips_hook_rc" >&2
          exit "$__chips_hook_rc"
        ''
      }
      fi
    '';
  in
    if hook.when == "always"
    then ''
      # Hook: ${name} (phase=${hook.phase}, when=always, onError=${hook.onError})
      ${runSubshell}
      ${onFailure false}
    ''
    else if hook.when == "generation"
    then ''
      # Hook: ${name} (phase=${hook.phase}, when=generation, onError=${hook.onError})
      if [ "$__chips_gen_needed" -eq 1 ]; then
        __chips_hook_stamp="$__chips_dir_stamp."${escapeShellArg safeName}
        __chips_hook_run=1
        if [ -f "$__chips_data_dir/.dev-shell.gen" ]; then
          __chips_read_stamp "$__chips_hook_stamp"
          if [ "$__chips_stamp_gen" = "$__chips_gen" ] && [ "$__chips_stamp_hash" = "$__chips_hash" ]; then
            __chips_hook_run=0
          fi
        fi
        if [ "$__chips_hook_run" -eq 1 ]; then
          ${runSubshell}
          if [ "$__chips_hook_rc" -eq 0 ]; then
            ${coreutils}/mkdir -p "$__chips_data_dir/.dev-shell.gen.d"
            printf '%s %s\n' "$__chips_gen" "$__chips_hash" > "$__chips_hook_stamp"
          fi
          ${onFailure true}
        fi
      fi
    ''
    else let
      sortedWatchFiles = sort builtins.lessThan hook.when.watchFiles;
    in ''
      # Hook: ${name} (phase=${hook.phase}, when=watchFiles, onError=${hook.onError})
      __chips_fp=$(__chips_watch_fp ${escapeShellArgs sortedWatchFiles})
      __chips_watch_file="$__chips_data_dir/.dev-shell.watch."${escapeShellArg safeName}
      __chips_prev_fp=""
      if [ -f "$__chips_watch_file" ]; then
        IFS= read -r __chips_prev_fp < "$__chips_watch_file" || true
      fi
      if [ "$__chips_prev_fp" != "$__chips_fp" ]; then
        ${runSubshell}
        if [ "$__chips_hook_rc" -eq 0 ]; then
          printf '%s\n' "$__chips_fp" > "$__chips_watch_file"
        fi
        ${onFailure false}
      fi
    '';

  devShellSetup = pkgs.writeTextFile {
    name = "dev-shell-setup";
    destination = "/bin/dev-shell-setup";
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      set -euo pipefail

      ${optionalString (config.dir.project != null) ''
        __chips_project_dir=${escapeShellArg config.dir.project}
        if [ -z "$__chips_project_dir" ]; then
          echo "nix-chips: error: dir.project must not be empty" >&2
          exit 1
        fi
        case "$__chips_project_dir" in
          *$'\n'*)
            echo "nix-chips: error: dir.project must not contain newlines" >&2
            exit 1
            ;;
        esac
        if [ -L "$__chips_project_dir" ] && [ ! -e "$__chips_project_dir" ]; then
          echo "nix-chips: error: dir.project ($__chips_project_dir) is a dangling symlink" >&2
          exit 1
        fi
        if [ -e "$__chips_project_dir" ] && [ ! -d "$__chips_project_dir" ]; then
          echo "nix-chips: error: dir.project ($__chips_project_dir) exists and is not a directory" >&2
          exit 1
        fi
      ''}

      ${dataDirInit}
      __chips_hash=${escapeShellArg hooksHash}
      __chips_rc=""

      ${coreutils}/mkdir -p "$__chips_data_dir"
      ${optionalString isPwdData ''
        if [ ! -e "$__chips_data_dir/.gitignore" ]; then
          printf '*\n' > "$__chips_data_dir/.gitignore"
        fi
      ''}

      exec {__chips_lock_fd}>"$__chips_data_dir/.dev-shell.lock"
      ${pkgs.flock}/bin/flock -x "$__chips_lock_fd"
      trap '${pkgs.flock}/bin/flock -u "$__chips_lock_fd" || true; exec {__chips_lock_fd}>&-' EXIT

      if [ -n "''${CHIPS_PROFILE_RC:-}" ] && [ -f "$CHIPS_PROFILE_RC" ]; then
        __chips_rc="$CHIPS_PROFILE_RC"
      elif [ -n "''${CHIPS_DIRENV_LAYOUT_DIR:-}" ] && [ -d "$CHIPS_DIRENV_LAYOUT_DIR" ]; then
        for __chips_f in "$CHIPS_DIRENV_LAYOUT_DIR"/*.rc; do
          if [ -f "$__chips_f" ]; then
            if [ -z "$__chips_rc" ] || [ "$__chips_f" -nt "$__chips_rc" ]; then
              __chips_rc="$__chips_f"
            fi
          fi
        done
        unset __chips_f
      fi

      __chips_read_stamp() {
        __chips_stamp_gen=0
        __chips_stamp_hash=""
        if [ -f "$1" ]; then
          read -r __chips_stamp_gen __chips_stamp_hash _ < "$1" || true
        fi
        case "$__chips_stamp_gen" in
          "" | *[!0-9]*) __chips_stamp_gen=0 ;;
        esac
      }

      __chips_when() {
        ${coreutils}/date -d "@$(($1 / 1000000000))" '+%F %T'
      }

      __chips_watch_fp() {
        {
          printf 'gen=%s\0hooks=%s\0' "''${__chips_rc:+''${__chips_gen}}" "$__chips_hash"
          local wf mtime size sha
          for wf in "$@"; do
            if [ -L "$wf" ] && [ ! -e "$wf" ]; then
              printf 'file=%s\0dangling\0' "$wf"
            elif [ -e "$wf" ]; then
              if [ -d "$wf" ]; then
                mtime=$(${coreutils}/stat -c '%.9Y' "$wf" 2>/dev/null || echo "0")
                printf 'file=%s\0dir:%s\0' "$wf" "$mtime"
              else
                mtime=$(${coreutils}/stat -c '%.9Y' "$wf" 2>/dev/null || echo "0")
                size=$(${coreutils}/stat -c '%s' "$wf" 2>/dev/null || echo "0")
                sha=$(${coreutils}/sha256sum "$wf" 2>/dev/null | ${coreutils}/cut -d' ' -f1 || echo "err")
                printf 'file=%s\0%s:%s:%s\0' "$wf" "$mtime" "$size" "$sha"
              fi
            else
              printf 'file=%s\0missing\0' "$wf"
            fi
          done
        } | ${coreutils}/sha256sum | ${coreutils}/cut -d' ' -f1
      }

      __chips_gen=""
      if [ -n "$__chips_rc" ]; then
        read -r __chips_birth __chips_gen __chips_mtime \
          < <(${coreutils}/stat -c '%W %.9W %.9Y' "$__chips_rc") || true
        case "''${__chips_birth:-}" in
          "" | 0 | -) __chips_gen=''${__chips_mtime:-} ;;
        esac
        __chips_gen=''${__chips_gen/./}
      fi
      case "$__chips_gen" in
        "" | *[!0-9]*) __chips_gen=$(${coreutils}/date +%s%N) ;;
      esac

      __chips_dir_stamp="$__chips_data_dir/.dev-shell.gen.d/$(printf %s "$PWD" | ${coreutils}/sha256sum | ${coreutils}/cut -c1-16)"
      __chips_read_stamp "$__chips_data_dir/.dev-shell.gen"
      if [ "$__chips_stamp_gen" -gt "$(${coreutils}/date +%s%N)" ]; then
        __chips_stamp_gen=0
      fi
      __chips_shared_gen=$__chips_stamp_gen

      __chips_gen_needed=0
      __chips_gen_failed=0
      if [ "$__chips_shared_gen" -gt "$__chips_gen" ] && [ "$__chips_stamp_hash" != "$__chips_hash" ]; then
        echo "nix-chips: setup hooks skipped: this cached devShell ($(__chips_when "$__chips_gen")) is older than the one applied at $(__chips_when "$__chips_shared_gen"); run 'direnv reload' here" >&2
      else
        if [ ! -f "$__chips_data_dir/.dev-shell.gen" ]; then
          __chips_gen_needed=1
        else
          __chips_read_stamp "$__chips_dir_stamp"
          if [ "$__chips_stamp_gen" != "$__chips_gen" ] || [ "$__chips_stamp_hash" != "$__chips_hash" ]; then
            __chips_gen_needed=1
          fi
        fi
      fi

      ${concatMapStringsSep "\n" renderHookExecution orderedNonActivateHooks}

      if [ "$__chips_gen_needed" -eq 1 ] && [ "$__chips_gen_failed" -eq 0 ]; then
        ${coreutils}/mkdir -p "$__chips_data_dir/.dev-shell.gen.d"
        printf '%s %s\n' "$__chips_gen" "$__chips_hash" > "$__chips_dir_stamp"
        if [ "$__chips_gen" -ge "$__chips_shared_gen" ]; then
          printf '%s %s\n' "$__chips_gen" "$__chips_hash" > "$__chips_data_dir/.dev-shell.gen"
        fi
      fi
    '';
  };

  renderActivateHook = {
    name,
    hook,
  }:
    if hook.onError == "warn"
    then ''
      if ! {
      ${hook.script}
      }; then
        echo ${escapeShellArg "nix-chips: warning: activate hook '${name}' failed"} >&2
      fi
    ''
    else ''
      if ! {
      ${hook.script}
      }; then
        echo ${escapeShellArg "nix-chips: error: activate hook '${name}' failed"} >&2
        return 1 2>/dev/null || exit 1
      fi
    '';

  activateFile = pkgs.writeText "chips.shell.activate.sh" (
    concatMapStringsSep "\n" renderActivateHook orderedActivateHooks
  );
in {
  options = with types; {
    devShell = {
      contents = mkOption {
        type = listOf package;
        default = [];
        description = "Runtime packages added to the development shell (buildInputs).";
      };

      nativeBuildInputs = mkOption {
        type = listOf package;
        default = [];
        description = "Native build tools added to the development shell.";
      };

      pkgs = mkOption {
        type = attrs;
        default = pkgs;
        defaultText = literalExpression "pkgs";
        description = "Package set used to construct the development shell.";
      };

      stdenv = mkOption {
        type = package;
        default = cfg.pkgs.stdenv;
        defaultText = literalExpression "pkgs.stdenv";
        description = "Stdenv used for pkgs.mkShell.";
      };

      env = mkOption {
        type = attrsOf str;
        default = {};
        description = "Environment variables exported in the development shell (shell-escaped).";
      };

      pathAdditions = mkOption {
        type = listOf str;
        default = [];
        description = "Absolute or project-relative directories appended to PATH after env exports.";
      };

      requireProjectDirectory = mkEnableOption "Require the project directory to be set";

      allowedProjectDirectories = mkOption {
        type = listOf str;
        default = [];
        description = ''
          Further directories, besides dir.project, where requireProjectDirectory
          lets the shell start, along with their subdirectories.
        '';
      };

      hooks = mkOption {
        type = attrsOf (submodule ({config, ...}: {
          options = {
            phase = mkOption {
              type = enum ["dirs" "secrets" "files" "setup" "activate"];
              default = "setup";
            };
            after = mkOption {
              type = listOf str;
              default = [];
            };
            before = mkOption {
              type = listOf str;
              default = [];
            };
            when = mkOption {
              type = either (enum ["generation" "always"]) (submodule {
                options.watchFiles = mkOption {
                  type = listOf str;
                  default = [];
                };
              });
              default =
                if config.phase == "activate"
                then "always"
                else "generation";
              defaultText = literalMD ''`"generation"`, or `"always"` when `phase == "activate"`'';
            };
            onError = mkOption {
              type = enum ["fail" "warn"];
              default = "fail";
            };
            script = mkOption {
              type = lines;
            };
          };
        }));
        default = {};
        description = "Structured lifecycle hooks executed in deterministic phase and dependency order.";
      };

      output = mkOption {
        readOnly = true;
        type = package;
        description = "The resulting mkShell derivation.";
      };
    };
  };

  config = {
    assertions =
      [
        {
          assertion = invalidEnvKeys == [];
          message = "devShell.env contains invalid shell variable name(s): ${concatStringsSep ", " invalidEnvKeys}";
        }
        {
          assertion = emptyPathAdditions == [];
          message = "devShell.pathAdditions must not contain empty strings.";
        }
        {
          assertion = unknownHookRefs == [];
          message = "devShell.hooks dependency errors:\n${concatMapStringsSep "\n" (m: "  - ${m}") unknownHookRefs}";
        }
        {
          assertion = phaseOrderViolations == [];
          message = "devShell.hooks cross-phase dependency errors:\n${concatMapStringsSep "\n" (m: "  - ${m}") phaseOrderViolations}";
        }
        {
          assertion = activateWhenViolations == [];
          message = "devShell.hooks activate phase errors:\n${concatMapStringsSep "\n" (m: "  - ${m}") activateWhenViolations}";
        }
      ]
      ++ map (ph: {
        assertion = topoByPhase.${ph}.ok;
        message = "devShell.hooks dependency cycle detected in phase '${ph}' involving: ${concatStringsSep ", " topoByPhase.${ph}.cycle}";
      })
      phaseOrder;

    devShell.output = cfg.pkgs.mkShell.override {inherit (cfg) stdenv;} {
      nativeBuildInputs = cfg.nativeBuildInputs;
      buildInputs = cfg.contents;

      shellHook =
        optionalString (envLines != []) ''
          source ${envFile}
        ''
        + optionalString cfg.requireProjectDirectory ''
          if ! ${checkProjectDirScript}; then
            return 1 2>/dev/null || exit 1
          fi
        ''
        + optionalString (orderedNonActivateHooks != []) ''
          if ! CHIPS_PROFILE_RC="''${profile_rc:-}" CHIPS_DIRENV_LAYOUT_DIR="$(declare -F direnv_layout_dir >/dev/null 2>&1 && direnv_layout_dir || true)" ${devShellSetup}/bin/dev-shell-setup; then
            return 1 2>/dev/null || exit 1
          fi
        ''
        + optionalString (orderedActivateHooks != []) ''
          source ${activateFile}
        '';
    };
  };
}
