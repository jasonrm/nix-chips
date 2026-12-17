{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (lib) escapeShellArg filterAttrs mapAttrs mkEnableOption mkIf mkOption mkOptionDefault optional optionalAttrs types;
  cfg = config.programs.taskfile;
  yamlFormat = pkgs.formats.yaml {};
  mkOpt = type: default: mkOption {inherit type default;};

  taskSubmodule = types.submodule {
    freeformType = yamlFormat.type;
    options = {
      deps = mkOpt (types.listOf (types.either types.str yamlFormat.type)) [];
      preCmds = mkOpt (types.listOf yamlFormat.type) [];
      postCmds = mkOpt (types.listOf yamlFormat.type) [];
      banner = mkOpt (types.nullOr types.str) null;
      terminalStatus = mkOpt types.bool cfg.terminalStatus.enable;
    };
  };

  tty = ''[ -t 2 ] && [ -z "''${CI:-}" ] && [ "''${TERM:-}" != "dumb" ]'';
  renderTask = name: task: let
    baseCmds =
      if (task.cmds or null) != null
      then task.cmds
      else optional ((task.cmd or null) != null) task.cmd;
    hasBody = baseCmds != [] || task.preCmds != [] || task.postCmds != [] || task.banner != null;
    useOsc = task.terminalStatus && hasBody;
    finalCmds =
      optional useOsc {
        silent = true;
        cmd = ''if ${tty}; then printf '\033]0;%s\007\033]7501;state=working:app=task\033\\' ${escapeShellArg "task ${name}"} >&2; fi'';
      }
      ++ optional (task.banner != null) {
        silent = true;
        cmd = "printf '%s\\n' ${escapeShellArg task.banner}";
      }
      ++ task.preCmds
      ++ baseCmds
      ++ task.postCmds
      ++ optional useOsc {defer = ''if ${tty}; then printf '\033]7501;state=clear:app=task\033\\' >&2; fi'';};
    stripped = removeAttrs task ["preCmds" "postCmds" "banner" "terminalStatus" "cmd" "cmds"];
  in
    filterAttrs (_: v: v != null && v != []) (
      if !(task.preCmds != [] || task.postCmds != [] || task.banner != null || useOsc)
      then stripped // optionalAttrs ((task.cmd or null) != null) {inherit (task) cmd;} // optionalAttrs ((task.cmds or null) != null) {inherit (task) cmds;}
      else stripped // optionalAttrs (finalCmds != []) {cmds = finalCmds;}
    );

  taskfileConfigFile = yamlFormat.generate "Taskfile.yml" (cfg.config // {tasks = mapAttrs renderTask cfg.config.tasks;});
  targetDir =
    if config.workspace.root != null && config.workspace.root != "/dev/null"
    then config.workspace.root
    else ".";

  formatNixScript = pkgs.writeShellScript "chips-format-nix" ''
    set -euo pipefail
    if [ "$#" -gt 0 ]; then exec ${pkgs.alejandra}/bin/alejandra "$@"
    elif ${pkgs.jujutsu}/bin/jj root >/dev/null 2>&1; then ${pkgs.jujutsu}/bin/jj file list 'glob:**/*.nix' -T 'path ++ "\x00"' | ${pkgs.findutils}/bin/xargs -0 -r ${pkgs.alejandra}/bin/alejandra
    elif ${pkgs.git}/bin/git rev-parse --is-inside-work-tree >/dev/null 2>&1; then ${pkgs.git}/bin/git ls-files -z -- '*.nix' | ${pkgs.findutils}/bin/xargs -0 -r ${pkgs.alejandra}/bin/alejandra
    else exec ${pkgs.alejandra}/bin/alejandra .; fi
  '';
  formatJsonScript = pkgs.writeShellScript "chips-format-json" ''
    set -euo pipefail; shopt -s nullglob; files=("$@"); [ "$#" -gt 0 ] || files=(*.json)
    for F in "''${files[@]}"; do
      tmp="$(${pkgs.coreutils}/bin/mktemp "$F.XXXXXX")"
      if ${pkgs.jq}/bin/jq --sort-keys --indent 2 . "$F" > "$tmp"; then ${pkgs.coreutils}/bin/mv "$tmp" "$F"; else ${pkgs.coreutils}/bin/rm -f "$tmp"; exit 1; fi
    done
  '';
in {
  options.programs.taskfile = with types; {
    enable = mkEnableOption "taskfile support";
    pkg = mkOpt package pkgs.go-task;
    terminalStatus.enable = mkEnableOption "OSC 0/7501 terminal status wrapper for tasks";
    config = mkOpt (submodule {
      freeformType = yamlFormat.type;
      options.tasks = mkOpt (attrsOf taskSubmodule) {};
    }) {};
  };

  config = mkIf cfg.enable {
    programs.taskfile.config = {
      version = "3";
      tasks = {
        update-nix = {
          desc = "Update Nix Flakes";
          cmds = ["${pkgs.nix}/bin/nix flake update"];
        };
        format-nix = {
          desc = "Format Nix Files";
          cmds = ["${formatNixScript} {{.CLI_ARGS}}"];
        };
        format-json = {
          desc = "Format JSON Files";
          cmds = ["${formatJsonScript} {{.CLI_ARGS}}"];
        };
        check.desc = "Run All Check Tasks";
        format = {
          desc = "Run All Format Tasks";
          deps = ["format-nix"];
        };
        install.desc = "Run All Install Tasks";
        update = {
          desc = "Run All Update Tasks";
          deps = ["update-nix"];
        };
        build.desc = "Run All Build Tasks";
        dev.desc = mkOptionDefault "Start the development environment (override or extend per project)";
      };
    };
    devShell = {
      contents = [cfg.pkg];
      hooks.taskfile = {
        phase = "files";
        script = "ln -sf ${escapeShellArg "${taskfileConfigFile}"} ${escapeShellArg "${targetDir}/Taskfile.yml"}";
      };
    };
  };
}
