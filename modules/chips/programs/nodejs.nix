{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkMerge mkOption optional types;
  jsTooling = import ./_js-tooling.nix {inherit pkgs lib;};
  cfg = config.programs.nodejs;
  pnpmPkg = pkgs.pnpm.override {"nodejs-slim" = cfg.pkg;};

  tooling = jsTooling.mkTooling {
    callerName = "programs.nodejs";
    pmKind = "npm";
    inherit (cfg) pkg packageManager formatter linter workingDirectory workspaces;
    inherit pnpmPkg;
  };
in {
  options.programs.nodejs = with types; {
    enable = mkEnableOption "nodejs support";

    pkg = mkOption {
      type = package;
      default = config.toolchains.nodejs.package;
      description = "Node.js package used by tasks and provisioned in the devShell.";
    };

    packageManager = mkOption {
      type = enum [
        "npm"
        "pnpm"
      ];
      default = "pnpm";
    };

    formatter = mkOption {
      type = enum [
        "eslint"
        "oxfmt"
        "none"
      ];
      default = "oxfmt";
      description = "Which formatter to wire into format tasks and pre-commit hooks.";
    };

    linter = mkOption {
      type = enum [
        "eslint"
        "oxlint"
        "none"
      ];
      default = "oxlint";
      description = "Which linter to wire into check tasks and pre-push hooks.";
    };

    workingDirectory = mkOption {
      type = nullOr str;
      default =
        if config.dir.project != null && config.dir.project != "/dev/null"
        then config.dir.project
        else null;
    };

    workspaces = mkOption {
      type = listOf str;
      default = [];
      description = "Relative workspace directories for per-workspace install-npm-*, check-npm-*, and build-npm-* tasks.";
    };

    enableTasks = mkOption {
      type = bool;
      default = true;
      description = "Whether to register Node.js tasks in Taskfile.";
    };

    enableHooks = mkOption {
      type = bool;
      default = false;
      description = "Whether to register Node.js git hooks in Lefthook.";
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
          ++ optional (cfg.packageManager == "pnpm") pnpmPkg
          ++ optional (cfg.formatter == "oxfmt") tooling.oxfmtPkg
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

    (mkIf (config.programs.zed.enable && (cfg.formatter == "oxfmt" || cfg.linter == "oxlint")) {
      programs.zed.settings = jsTooling.mkZedOxSettings {
        inherit (cfg) formatter linter;
      };
    })
  ]);
}
