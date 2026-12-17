{
  pkgs,
  lib,
  config,
  ...
}: let
  js = import ./_js-tooling.nix {inherit pkgs lib;};
  cfg = config.programs.biome;
  tooling = js.mkTooling {
    callerName = "programs.biome";
    pmKind = "biome";
    inherit (cfg) pkg workingDirectory;
  };
in {
  options.programs.biome = js.commonOptions config {
    enableTasksDefault = false;
    extra = {
      enable = lib.mkEnableOption "biome support";
      pkg = js.mkOpt lib.types.package pkgs.biome;
    };
  };
  config = js.wireCommon cfg tooling {
    devShell.contents = [cfg.pkg];
    programs.zed.settings = lib.mkIf config.programs.zed.enable (js.mkZedBiomeSettings cfg.pkg);
  };
}
