{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkMerge mkOption optional types;
  jsTooling = import ./_js-tooling.nix {inherit pkgs lib;};
  cfg = config.programs.bun;

  tooling = jsTooling.mkTooling {
    callerName = "programs.bun";
    pmKind = "bun";
    inherit (cfg) pkg linter workingDirectory workspaces;
  };
in {
  options.programs.bun = with types; {
    enable = mkEnableOption "bun support";

    pkg = mkOption {
      type = package;
      default = config.toolchains.bun.package;
      description = "Bun package used by tasks and provisioned in the devShell.";
    };

    workingDirectory = mkOption {
      type = nullOr str;
      default =
        if config.dir.project != null && config.dir.project != "/dev/null"
        then config.dir.project
        else null;
    };

    linter = mkOption {
      type = enum [
        "eslint"
        "oxlint"
        "none"
      ];
      default = "eslint";
      description = "Which linter to wire into format/check tasks and lefthook hooks.";
    };

    workspaces = mkOption {
      type = listOf str;
      default = [];
      description = "Relative workspace directories for per-workspace install-bun-*, check-bun-*, and build-bun-* tasks.";
    };

    enableTasks = mkOption {
      type = bool;
      default = true;
      description = "Whether to register Bun tasks in Taskfile.";
    };

    enableHooks = mkOption {
      type = bool;
      default = false;
      description = "Whether to register Bun git hooks in Lefthook.";
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      devShell = {
        pathAdditions = jsTooling.mkPathAdditions {
          inherit (cfg) workingDirectory workspaces;
        };
        contents =
          [cfg.pkg]
          ++ optional (cfg.linter == "oxlint") tooling.oxlintPkg;
      };
    }

    (mkIf cfg.enableTasks {
      programs.taskfile.enable = lib.mkDefault true;
      programs.taskfile.config.tasks = tooling.tasks;
    })

    (mkIf cfg.enableHooks {
      programs.lefthook.config = tooling.lefthook;
    })
  ]);
}
