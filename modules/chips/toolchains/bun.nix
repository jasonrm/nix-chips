{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption types;
  cfg = config.toolchains.bun;
in {
  options.toolchains.bun = {
    enable = mkEnableOption "Bun toolchain";
    package = mkOption {
      type = types.package;
      default = pkgs.bun;
      description = "Bun package provisioned in the devShell.";
    };
  };

  config = mkIf cfg.enable {
    devShell.contents = [cfg.package];
  };
}
