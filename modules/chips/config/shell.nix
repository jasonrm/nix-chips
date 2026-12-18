{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (lib) all attrNames concatLists concatMap concatMapStringsSep concatStringsSep escapeShellArg escapeShellArgs filter filterAttrs genAttrs hasPrefix literalExpression literalMD mapAttrsToList mkEnableOption mkOption optional optionalString sort types unique;

  cfg = config.devShell;
  cu = "${pkgs.coreutils}/bin";
  phases = ["dirs" "secrets" "files" "setup" "activate"];
  phaseIdx = builtins.listToAttrs (lib.imap0 (value: name: {inherit name value;}) phases);
  hookNames = attrNames cfg.hooks;
  mkOpt = type: default: mkOption {inherit type default;};

  hookErrors = concatLists (mapAttrsToList (n: h: let
    chk = dir: bad:
      concatMap (r:
        if !builtins.elem r hookNames
        then ["'${n}' unknown ${dir} '${r}'"]
        else optional (bad phaseIdx.${cfg.hooks.${r}.phase} phaseIdx.${h.phase}) "'${n}' ${dir} '${r}' crosses phase")
      h.${dir};
  in
    chk "after" (a: b: a > b) ++ chk "before" (a: b: a < b) ++ optional (h.phase == "activate" && h.when != "always") "activate hook '${n}' must set when = \"always\"")
  cfg.hooks);

  topoByPhase = genAttrs phases (ph: let
    hs = filterAttrs (_: h: h.phase == ph) cfg.hooks;
    nodes = sort builtins.lessThan (attrNames hs);
    deps = genAttrs nodes (n: unique (filter (d: builtins.elem d nodes) (hs.${n}.after ++ filter (m: builtins.elem n hs.${m}.before) nodes)));
    go = done: rem:
      if rem == []
      then done
      else let
        ready = filter (n: all (d: builtins.elem d done) deps.${n}) rem;
      in
        if ready == []
        then {cycle = rem;}
        else go (done ++ [(builtins.head ready)]) (filter (n: n != builtins.head ready) rem);
  in
    go [] nodes);

  hooksIn = concatMap (ph:
    map (name: {
      inherit name;
      hook = cfg.hooks.${name};
    }) (lib.optionals (builtins.isList topoByPhase.${ph}) topoByPhase.${ph}));
  setupHooks = hooksIn ["dirs" "secrets" "files" "setup"];
  activateHooks = hooksIn ["activate"];

  renderPath = p:
    if hasPrefix "/" p
    then escapeShellArg p
    else ''"$PWD"${optionalString (p != ".") "/${escapeShellArg p}"}'';
  envLines = mapAttrsToList (k: v: "export ${k}=${escapeShellArg v}") cfg.env ++ optional (cfg.pathAdditions != []) ''export PATH="$PATH":${concatStringsSep ":" (map renderPath cfg.pathAdditions)}'';
  allowedDirs = (optional (config.dir.project != null) config.dir.project) ++ cfg.allowedProjectDirectories;
  checkDir = optionalString cfg.requireProjectDirectory ''
    __check_project_dir() {
      local actual d root
      actual=$(pwd -P) || return 1
      for d in ${escapeShellArgs allowedDirs}; do
        root=$(${cu}/realpath -m -- "$d") || continue
        case "$actual/" in "$root"/*) return 0 ;; esac
      done
      echo "Wrong project directory: $actual" ${escapeShellArg "(expected: ${concatStringsSep ", " allowedDirs})"} >&2
      return 1
    }
    __check_project_dir || exit 1
  '';

  safeName = builtins.replaceStrings ["/" " " ":" "*" "?" "[" "]" "\\" "\"" "'" "$"] (builtins.genList (_: "_") 11);
  hooksHash = builtins.hashString "sha256" (builtins.toJSON (map (i: i.hook // {inherit (i) name;}) setupHooks));
  hookCall = i: let
    sn = safeName i.name;
    s = pkgs.writeText "chips-hook-${sn}" "set -euo pipefail\n${i.hook.script}";
    w = i.hook.when;
  in "__chips_run ${
    if builtins.isAttrs w
    then "watch"
    else w
  } ${escapeShellArgs [i.name sn i.hook.onError "${s}"]} ${optionalString (builtins.isAttrs w) (escapeShellArgs (sort builtins.lessThan w.watchFiles))}";

  devShellSetup = pkgs.writeTextFile {
    name = "dev-shell-setup";
    destination = "/bin/dev-shell-setup";
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      set -euo pipefail
      ${checkDir}
      ${optionalString (config.dir.project != null) ''
        __p=${escapeShellArg config.dir.project}
        [ -n "$__p" ] && { [ ! -L "$__p" ] || [ -e "$__p" ]; } && { [ ! -e "$__p" ] || [ -d "$__p" ]; } || { echo "nix-chips: error: invalid dir.project ($__p)" >&2; exit 1; }
      ''}
      __data=${
        if config.dir.project == null
        then ''"$PWD/.chips"''
        else escapeShellArg config.dir.data
      }; __hash=${escapeShellArg hooksHash}
      [ -d "$__data" ] || ${cu}/mkdir -p "$__data"
      ${optionalString (config.dir.project == null) ''[ -e "$__data/.gitignore" ] || printf '*\n' > "$__data/.gitignore"''}
      exec {__lfd}>"$__data/.dev-shell.lock"; ${pkgs.flock}/bin/flock -x "$__lfd"
      trap '${pkgs.flock}/bin/flock -u "$__lfd" || true; exec {__lfd}>&-' EXIT

      __rc=""
      if [ -n "''${CHIPS_PROFILE_RC:-}" ] && [ -f "$CHIPS_PROFILE_RC" ]; then __rc="$CHIPS_PROFILE_RC"
      elif [ -n "''${CHIPS_DIRENV_LAYOUT_DIR:-}" ] && [ -d "$CHIPS_DIRENV_LAYOUT_DIR" ]; then
        for __f in "$CHIPS_DIRENV_LAYOUT_DIR"/*.rc; do if [ -f "$__f" ] && { [ -z "$__rc" ] || [ "$__f" -nt "$__rc" ]; }; then __rc="$__f"; fi; done
      fi
      __read_stamp() { __sg=0; __sh=""; [ -f "$1" ] && read -r __sg __sh _ < "$1" || true; case "$__sg" in ""|*[!0-9]*) __sg=0 ;; esac; }
      __watch_fp() {
        { printf 'g=%s\0h=%s\0' "''${__rc:+''${__gen}}" "$__hash"
          for wf in "$@"; do
            if [ -L "$wf" ] && [ ! -e "$wf" ]; then printf 'f=%s\0dangling\0' "$wf"
            elif [ -d "$wf" ]; then printf 'f=%s\0d:%s\0' "$wf" "$(${cu}/stat -c '%.9Y' "$wf" 2>/dev/null || echo 0)"
            elif [ -e "$wf" ]; then printf 'f=%s\0%s:%s\0' "$wf" "$(${cu}/stat -c '%.9Y:%s' "$wf" 2>/dev/null || echo 0:0)" "$(${cu}/sha256sum "$wf" 2>/dev/null | ${cu}/cut -d' ' -f1 || echo err)"
            else printf 'f=%s\0missing\0' "$wf"; fi
          done; } | ${cu}/sha256sum | ${cu}/cut -d' ' -f1
      }
      __chips_run() {
        local mode=$1 name=$2 sn=$3 onerr=$4 script=$5 fp="" wf="" st="$__dir_stamp.$3" rc=0; shift 5
        if [ "$mode" = generation ]; then
          [ "$__gen_needed" = 1 ] || return 0
          if [ -f "$__data/.dev-shell.gen" ]; then __read_stamp "$st"; if [ "$__sg" = "$__gen" ] && [ "$__sh" = "$__hash" ]; then return 0; fi; fi
        elif [ "$mode" = watch ]; then
          fp=$(__watch_fp "$@"); wf="$__data/.dev-shell.watch.$sn"
          if [ -f "$wf" ] && [ "$(cat "$wf" 2>/dev/null || true)" = "$fp" ]; then return 0; fi
        fi
        set +e; (source "$script"); rc=$?; set -e
        if [ "$rc" = 0 ]; then
          if [ "$mode" = generation ]; then ${cu}/mkdir -p "$__data/.dev-shell.gen.d"; printf '%s %s\n' "$__gen" "$__hash" > "$st"
          elif [ "$mode" = watch ]; then printf '%s\n' "$fp" > "$wf"; fi
        else
          [ "$mode" != generation ] || __gen_failed=1
          echo "nix-chips: ''${onerr}: hook '$name' failed ($rc)" >&2; [ "$onerr" = warn ] || exit "$rc"
        fi
      }

      __gen=""
      if [ -n "$__rc" ]; then
        read -r __b __gen __m < <(${cu}/stat -c '%W %.9W %.9Y' "$__rc") || true
        case "''${__b:-}" in ""|0|-) __gen=''${__m:-} ;; esac; __gen=''${__gen/./}
      fi
      case "$__gen" in ""|*[!0-9]*) __gen=$(${cu}/date +%s%N) ;; esac
      __pwd_hash=$(printf %s "$PWD" | ${cu}/sha256sum)
      __dir_stamp="$__data/.dev-shell.gen.d/''${__pwd_hash:0:16}"
      __read_stamp "$__data/.dev-shell.gen"; if [ "$__sg" -gt "$(${cu}/date +%s%N)" ]; then __sg=0; fi
      __shared_gen=$__sg; __gen_needed=0; __gen_failed=0
      if [ "$__shared_gen" -gt "$__gen" ] && [ "$__sh" != "$__hash" ]; then echo "nix-chips: cached devShell is older; run 'direnv reload'" >&2
      elif [ ! -f "$__data/.dev-shell.gen" ]; then __gen_needed=1
      else __read_stamp "$__dir_stamp"; if [ "$__sg" != "$__gen" ] || [ "$__sh" != "$__hash" ]; then __gen_needed=1; fi; fi
      ${concatMapStringsSep "\n" hookCall setupHooks}
      if [ "$__gen_needed" = 1 ] && [ "$__gen_failed" = 0 ]; then
        ${cu}/mkdir -p "$__data/.dev-shell.gen.d"; printf '%s %s\n' "$__gen" "$__hash" > "$__dir_stamp"
        if [ "$__gen" -ge "$__shared_gen" ]; then printf '%s %s\n' "$__gen" "$__hash" > "$__data/.dev-shell.gen"; fi
      fi
    '';
  };
in {
  options.devShell = with types; {
    contents = mkOpt (listOf package) [];
    nativeBuildInputs = mkOpt (listOf package) [];
    pkgs = mkOpt attrs pkgs // {defaultText = literalExpression "pkgs";};
    stdenv = mkOpt package cfg.pkgs.stdenv // {defaultText = literalExpression "pkgs.stdenv";};
    env = mkOpt (attrsOf str) {};
    pathAdditions = mkOpt (listOf str) [];
    requireProjectDirectory = mkEnableOption "Require the project directory to be set";
    allowedProjectDirectories = mkOpt (listOf str) [];
    hooks = mkOpt (attrsOf (submodule ({config, ...}: {
      options = {
        phase = mkOpt (enum phases) "setup";
        after = mkOpt (listOf str) [];
        before = mkOpt (listOf str) [];
        when =
          mkOpt (either (enum ["generation" "always"]) (submodule {options.watchFiles = mkOpt (listOf str) [];})) (
            if config.phase == "activate"
            then "always"
            else "generation"
          )
          // {defaultText = literalMD ''`"generation"`, or `"always"` when `phase == "activate"`'';};
        onError = mkOpt (enum ["fail" "warn"]) "fail";
        script = mkOption {type = lines;};
      };
    }))) {};
    output = mkOption {
      readOnly = true;
      type = package;
    };
  };

  config = {
    assertions = let
      badEnv = filter (k: builtins.match "^[A-Za-z_][A-Za-z0-9_]*$" k == null) (attrNames cfg.env);
      chk = assertion: message: {inherit assertion message;};
    in
      [
        (chk (badEnv == []) "devShell.env invalid names: ${concatStringsSep ", " badEnv}")
        (chk (!builtins.elem "" cfg.pathAdditions) "devShell.pathAdditions must not contain empty strings.")
        (chk (hookErrors == []) "devShell.hooks errors: ${concatStringsSep "; " hookErrors}")
      ]
      ++ map (ph: chk (builtins.isList topoByPhase.${ph}) "devShell.hooks cycle in '${ph}': ${concatStringsSep ", " (topoByPhase.${ph}.cycle or [])}") phases;

    devShell.output = cfg.pkgs.mkShell.override {inherit (cfg) stdenv;} {
      inherit (cfg) nativeBuildInputs;
      buildInputs = cfg.contents;
      shellHook =
        optionalString (envLines != []) "source ${pkgs.writeText "chips.shell.env" (concatStringsSep "\n" envLines)}\n"
        + optionalString (cfg.requireProjectDirectory && setupHooks == []) "${pkgs.writeShellScript "chips-check-project-dir" checkDir} || return 1 2>/dev/null || exit 1\n"
        + optionalString (setupHooks != []) ''
          CHIPS_PROFILE_RC="''${profile_rc:-}" CHIPS_DIRENV_LAYOUT_DIR="$(declare -F direnv_layout_dir >/dev/null 2>&1 && direnv_layout_dir || true)" ${devShellSetup}/bin/dev-shell-setup || return 1 2>/dev/null || exit 1
        ''
        + optionalString (activateHooks != []) "source ${pkgs.writeText "chips.shell.activate.sh" (concatMapStringsSep "\n" (i: ''
            if ! {
            ${i.hook.script}
            }; then echo ${escapeShellArg "nix-chips: ${i.hook.onError}: activate hook '${i.name}' failed"} >&2${optionalString (i.hook.onError != "warn") "; return 1 2>/dev/null || exit 1"}; fi
          '')
          activateHooks)}\n";
    };
  };
}
