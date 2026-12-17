{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption types;
  cfg = config.programs.zed;

  jsonFormat = pkgs.formats.json {};
  zedSettingsJson = jsonFormat.generate "zed-settings.json" cfg.settings;
  zedTasksJson = jsonFormat.generate "zed-tasks.json" cfg.tasks;
in {
  options.programs.zed = with types; {
    enable = mkEnableOption "Zed support";

    targets = mkOption {
      type = listOf str;
      default = ["."];
      description = "Relative target directories (from dir.project) receiving .zed configuration via project.files.";
    };

    settings = mkOption {
      type = jsonFormat.type;
      default = {};
      description = "Project level settings (.zed/settings.json).";
    };

    tasks = mkOption {
      type = listOf jsonFormat.type;
      default = [];
      description = "Optional Zed task definitions written to .zed/tasks.json.";
    };
  };

  config = mkIf (cfg.enable && cfg.targets != []) {
    project.files = {
      ".zed/settings.json" = {
        inherit (cfg) targets;
        strategy = "merge";
        format = "jsonc";
        source = zedSettingsJson;
      };
      ".zed/tasks.json" = mkIf (cfg.tasks != []) {
        inherit (cfg) targets;
        strategy = "merge";
        format = "jsonc";
        source = zedTasksJson;
      };
    };
  };
}
