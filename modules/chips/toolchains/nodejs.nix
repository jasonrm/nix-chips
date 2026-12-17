{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption types;
  cfg = config.toolchains.nodejs;
in {
  options.toolchains.nodejs = {
    enable = mkEnableOption "Node.js toolchain";
    package = mkOption {
      type = types.package;
      default = pkgs.nodejs_24;
      description = "Node.js package provisioned in the devShell.";
    };
  };

  config = mkIf cfg.enable {
    devShell.contents = [cfg.package];
  };
}
