{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (lib) escapeShellArg filterAttrs mapAttrs mkEnableOption mkIf mkOption mkOptionDefault optional optionalAttrs types;
  cfg = config.programs.taskfile;

  yamlFormat = pkgs.formats.yaml {};

  taskSubmodule = types.submodule {
    freeformType = yamlFormat.type;
    options = {
      deps = mkOption {
        type = types.listOf (types.either types.str yamlFormat.type);
        default = [];
      };
      preCmds = mkOption {
        type = types.listOf yamlFormat.type;
        default = [];
        description = "Commands prepended before this task's main commands.";
      };
      postCmds = mkOption {
        type = types.listOf yamlFormat.type;
        default = [];
        description = "Commands appended after this task's main commands.";
      };
      banner = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Optional banner printed before executing this task.";
      };
      terminalStatus = mkOption {
        type = types.bool;
        default = cfg.terminalStatus.enable;
        description = "Emit OSC 0 terminal title and OSC 7501 status sequences on TTY stderr.";
      };
    };
  };

  renderTask = name: task: let
    baseCmds =
      if task ? cmds && task.cmds != null
      then task.cmds
      else if task ? cmd && task.cmd != null
      then [task.cmd]
      else [];
    hasBody = baseCmds != [] || task.preCmds != [] || task.postCmds != [] || task.banner != null;
    bannerCmds = optional (task.banner != null) {
      silent = true;
      cmd = "printf '%s\\n' ${escapeShellArg task.banner}";
    };
    oscStartCmds = optional (task.terminalStatus && hasBody) {
      silent = true;
      cmd = ''if [ -t 2 ] && [ -z "''${CI:-}" ] && [ "''${TERM:-}" != "dumb" ]; then printf '\033]0;%s\007\033]7501;state=working:app=task\033\\' ${escapeShellArg "task ${name}"} >&2; fi'';
    };
    oscDeferCmds = optional (task.terminalStatus && hasBody) {
      defer = ''if [ -t 2 ] && [ -z "''${CI:-}" ] && [ "''${TERM:-}" != "dumb" ]; then printf '\033]7501;state=clear:app=task\033\\' >&2; fi'';
    };
    finalCmds = oscStartCmds ++ bannerCmds ++ task.preCmds ++ baseCmds ++ task.postCmds ++ oscDeferCmds;
    stripped = removeAttrs task ["preCmds" "postCmds" "banner" "terminalStatus" "cmd" "cmds"];
    needsWrapper = task.preCmds != [] || task.postCmds != [] || task.banner != null || (task.terminalStatus && hasBody);
    withCmds =
      if !needsWrapper
      then
        stripped
        // optionalAttrs (task ? cmd && task.cmd != null) {inherit (task) cmd;}
        // optionalAttrs (task ? cmds && task.cmds != null) {inherit (task) cmds;}
      else if finalCmds != []
      then stripped // {cmds = finalCmds;}
      else stripped;
  in
    filterAttrs (_: v: v != null && v != []) withCmds;

  renderedConfig =
    cfg.config
    // {
      tasks = mapAttrs renderTask cfg.config.tasks;
    };

  taskfileConfigFile = yamlFormat.generate "Taskfile.yml" renderedConfig;

  targetDir =
    if config.workspace.root != null && config.workspace.root != "/dev/null"
    then config.workspace.root
    else ".";

  formatNixScript = pkgs.writeShellScript "chips-format-nix" ''
    set -euo pipefail
    if [ "$#" -gt 0 ]; then
      exec ${pkgs.alejandra}/bin/alejandra "$@"
    elif ${pkgs.jujutsu}/bin/jj root >/dev/null 2>&1; then
      ${pkgs.jujutsu}/bin/jj file list 'glob:**/*.nix' -T 'path ++ "\x00"' | ${pkgs.findutils}/bin/xargs -0 -r ${pkgs.alejandra}/bin/alejandra
    elif ${pkgs.git}/bin/git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      ${pkgs.git}/bin/git ls-files -z -- '*.nix' | ${pkgs.findutils}/bin/xargs -0 -r ${pkgs.alejandra}/bin/alejandra
    else
      exec ${pkgs.alejandra}/bin/alejandra .
    fi
  '';

  formatJsonScript = pkgs.writeShellScript "chips-format-json" ''
    set -euo pipefail
    if [ "$#" -gt 0 ]; then
      files=("$@")
    else
      shopt -s nullglob
      files=(*.json)
    fi
    for FILE in "''${files[@]}"; do
      tmp="$(${pkgs.coreutils}/bin/mktemp "$FILE.XXXXXX")"
      if ${pkgs.jq}/bin/jq --sort-keys --indent 2 . "$FILE" > "$tmp"; then
        ${pkgs.coreutils}/bin/mv "$tmp" "$FILE"
      else
        ${pkgs.coreutils}/bin/rm -f "$tmp"
        exit 1
      fi
    done
  '';
in {
  options.programs.taskfile = with types; {
    enable = mkEnableOption "taskfile support";
    pkg = mkOption {
      type = package;
      default = pkgs.go-task;
      description = "Task runner package.";
    };
    terminalStatus.enable = mkEnableOption "OSC 0 terminal title and OSC 7501 status wrapper for tasks with commands";
    config = mkOption {
      type = submodule {
        freeformType = yamlFormat.type;
        options.tasks = mkOption {
          type = attrsOf taskSubmodule;
          default = {};
        };
      };
      default = {};
      description = "Freeform Taskfile configuration. Supports any valid Taskfile YAML structure as a Nix attrset.";
    };
  };

  config = mkIf cfg.enable {
    programs.taskfile.config.version = "3";
    programs.taskfile.config.tasks = {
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

      check = {
        desc = "Run All Check Tasks";
      };
      format = {
        desc = "Run All Format Tasks";
        deps = ["format-nix"];
      };
      install = {
        desc = "Run All Install Tasks";
      };
      update = {
        desc = "Run All Update Tasks";
        deps = ["update-nix"];
      };
      build = {
        desc = "Run All Build Tasks";
      };
      dev = {
        # Generic fallback for projects without a dev server. Use mkOptionDefault
        # (weaker than mkDefault) so modules like supervisord can claim `dev` with
        # their own mkDefault, and projects can still override either.
        desc = mkOptionDefault "Start the development environment (override or extend per project)";
      };
    };
    devShell = {
      contents = [cfg.pkg];
      hooks.taskfile = {
        phase = "files";
        script = ''
          ln -sf ${escapeShellArg "${taskfileConfigFile}"} ${escapeShellArg "${targetDir}/Taskfile.yml"}
        '';
      };
    };
  };
}
