{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption optional types;
  cfg = config.toolchains.php;
  phpEnv = cfg.package.buildEnv {
    inherit (cfg) extraConfig extensions;
  };
in {
  options.toolchains.php = {
    enable = mkEnableOption "PHP toolchain";
    package = mkOption {
      type = types.package;
      default = pkgs.php;
      description = "Base PHP package used to build the toolchain environment.";
    };
    extensions = mkOption {
      type = types.functionTo (types.listOf types.package);
      default = {enabled, ...}: enabled;
      description = "Selector function returning enabled PHP extensions.";
    };
    extraConfig = mkOption {
      type = types.lines;
      default = "";
      description = "Additional php.ini directives compiled into toolchains.php.env.";
    };
    env = mkOption {
      type = types.package;
      readOnly = true;
      description = "Built PHP environment package including configured extensions and php.ini.";
    };
  };

  config = {
    toolchains.php.env = phpEnv;
    devShell.contents = mkIf cfg.enable (
      [phpEnv]
      ++ optional (phpEnv ? packages && phpEnv.packages ? composer) phpEnv.packages.composer
    );
  };
}
