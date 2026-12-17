{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption types;
  cfg = config.programs.zed;
  jsonFormat = pkgs.formats.json {};
  mkOpt = type: default: mkOption {inherit type default;};
  mkFile = name: data: {
    inherit (cfg) targets;
    strategy = "merge";
    format = "jsonc";
    source = jsonFormat.generate name data;
  };
in {
  options.programs.zed = with types; {
    enable = mkEnableOption "Zed support";
    targets = mkOpt (listOf str) ["."];
    settings = mkOpt jsonFormat.type {};
    tasks = mkOpt (listOf jsonFormat.type) [];
  };

  config = mkIf (cfg.enable && cfg.targets != []) {
    project.files = {
      ".zed/settings.json" = mkFile "zed-settings.json" cfg.settings;
      ".zed/tasks.json" = mkIf (cfg.tasks != []) (mkFile "zed-tasks.json" cfg.tasks);
    };
  };
}
