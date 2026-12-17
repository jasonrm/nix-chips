{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (lib) mkDefault mkEnableOption mkIf mkMerge mkOption types;
  jsTooling = import ./_js-tooling.nix {inherit pkgs lib;};
  cfg = config.programs.biome;

  tooling = jsTooling.mkTooling {
    callerName = "programs.biome";
    pmKind = "biome";
    inherit (cfg) pkg workingDirectory;
  };
in {
  options.programs.biome = with types; {
    enable = mkEnableOption "biome support";

    pkg = mkOption {
      type = package;
      default = pkgs.biome;
      description = "Biome package provisioned in the devShell and wired into Zed/Taskfile.";
    };

    workingDirectory = mkOption {
      type = nullOr str;
      default =
        if config.dir.project != null && config.dir.project != "/dev/null"
        then config.dir.project
        else null;
    };

    enableTasks = mkOption {
      type = bool;
      default = false;
      description = "Whether to register Biome format-biome and check-biome tasks in Taskfile.";
    };

    enableHooks = mkOption {
      type = bool;
      default = false;
      description = "Whether to register Biome git hooks in Lefthook.";
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      devShell.contents = [cfg.pkg];
      programs.zed.settings = mkIf config.programs.zed.enable (jsTooling.mkZedBiomeSettings cfg.pkg);
    }

    (mkIf cfg.enableTasks {
      programs.taskfile.enable = mkDefault true;
      programs.taskfile.config.tasks = tooling.tasks;
    })

    (mkIf cfg.enableHooks {
      programs.lefthook.config = tooling.lefthook;
    })
  ]);
}
