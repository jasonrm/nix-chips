{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (lib) mkDefault mkEnableOption mkIf mkMerge mkOption optional types;
  cfg = config.toolchains;
  phpEnv = cfg.php.package.buildEnv {inherit (cfg.php) extraConfig extensions;};
  mkOpt = type: default: mkOption {inherit type default;};
in {
  options.toolchains = with types; {
    bun = {
      enable = mkEnableOption "Bun toolchain";
      package = mkOpt package pkgs.bun;
    };
    nodejs = {
      enable = mkEnableOption "Node.js toolchain";
      package = mkOpt package pkgs.nodejs_24;
    };
    php = {
      enable = mkEnableOption "PHP toolchain";
      package = mkOpt package pkgs.php;
      extensions = mkOpt (functionTo (listOf package)) ({enabled, ...}: enabled);
      extraConfig = mkOpt lines "";
      env = mkOption {
        type = package;
        readOnly = true;
      };
    };
    rust = {
      enable = mkEnableOption "Rust toolchain";
      toolchain = mkOpt package (pkgs.symlinkJoin {
        name = "rust-toolchain";
        paths = [pkgs.rustc pkgs.cargo pkgs.clippy pkgs.rustfmt pkgs.rust-analyzer];
      });
      stdLib = mkOpt (either package path) pkgs.rustPlatform.rustLibSrc;
    };
  };

  config = mkMerge [
    {toolchains.php.env = phpEnv;}
    (mkIf cfg.bun.enable {devShell.contents = [cfg.bun.package];})
    (mkIf cfg.nodejs.enable {devShell.contents = [cfg.nodejs.package];})
    (mkIf cfg.php.enable {
      devShell.contents = [phpEnv] ++ optional (phpEnv ? packages && phpEnv.packages ? composer) phpEnv.packages.composer;
    })
    (mkIf cfg.rust.enable {
      devShell = {
        contents = [cfg.rust.toolchain] ++ optional pkgs.stdenv.hostPlatform.isDarwin pkgs.libiconv;
        env = {
          RUST_TOOLCHAIN_BIN = mkDefault "${cfg.rust.toolchain}/bin";
          RUST_STD_LIB = mkDefault "${cfg.rust.stdLib}";
        };
      };
    })
  ];
}
