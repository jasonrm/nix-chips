{
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkEnableOption mkOption types;
in {
  options.toolchains = with types; {
    nodejs = {
      enable = mkEnableOption "Node.js toolchain";
      package = mkOption {
        type = package;
        default = pkgs.nodejs_24;
      };
    };

    bun = {
      enable = mkEnableOption "Bun toolchain";
      package = mkOption {
        type = package;
        default = pkgs.bun;
      };
    };

    php = {
      enable = mkEnableOption "PHP toolchain";
      package = mkOption {
        type = package;
        default = pkgs.php;
      };
      extensions = mkOption {
        type = functionTo (listOf package);
        default = {enabled, ...}: enabled;
      };
      extraConfig = mkOption {
        type = lines;
        default = "";
      };
      env = mkOption {
        type = package;
        readOnly = true;
      };
    };

    rust = {
      enable = mkEnableOption "Rust toolchain";
      toolchain = mkOption {
        type = package;
        default = pkgs.symlinkJoin {
          name = "rust-toolchain-stub";
          paths = [pkgs.rustc pkgs.cargo];
        };
      };
      stdLib = mkOption {
        type = either package path;
        default = pkgs.rustPlatform.rustLibSrc;
      };
    };
  };

  config.toolchains.php.env = pkgs.php;
}
