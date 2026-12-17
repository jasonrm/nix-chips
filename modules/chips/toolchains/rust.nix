{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (lib) mkDefault mkEnableOption mkIf mkOption optional types;
  cfg = config.toolchains.rust;
in {
  options.toolchains.rust = {
    enable = mkEnableOption "Rust toolchain";
    toolchain = mkOption {
      type = types.package;
      default = pkgs.symlinkJoin {
        name = "rust-toolchain";
        paths = [
          pkgs.rustc
          pkgs.cargo
          pkgs.clippy
          pkgs.rustfmt
          pkgs.rust-analyzer
        ];
      };
      description = "Rust toolchain package provisioned in the devShell.";
    };
    stdLib = mkOption {
      type = types.either types.package types.path;
      default = pkgs.rustPlatform.rustLibSrc;
      description = "Path to the Rust standard library source.";
    };
  };

  config = mkIf cfg.enable {
    devShell = {
      contents = [cfg.toolchain] ++ optional pkgs.stdenv.hostPlatform.isDarwin pkgs.libiconv;
      env = {
        RUST_TOOLCHAIN_BIN = mkDefault "${cfg.toolchain}/bin";
        RUST_STD_LIB = mkDefault "${cfg.stdLib}";
      };
    };
  };
}
