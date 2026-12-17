{
  pkgs,
  lib,
  config,
  ...
}: let
  js = import ./_js-tooling.nix {inherit pkgs lib;};
  cfg = config.programs.bun;
  tooling = js.mkTooling {
    callerName = "programs.bun";
    pmKind = "bun";
    inherit (cfg) pkg linter workingDirectory workspaces;
  };
in {
  options.programs.bun = with lib.types;
    js.commonOptions config {
      extra = {
        enable = lib.mkEnableOption "bun support";
        pkg = js.mkOpt package config.toolchains.bun.package;
        linter = js.mkOpt (enum ["eslint" "oxlint" "none"]) "eslint";
        workspaces = js.mkOpt (listOf str) [];
      };
    };
  config = js.wireCommon cfg tooling {
    devShell = {
      pathAdditions = js.mkPathAdditions {inherit (cfg) workingDirectory workspaces;};
      contents = [cfg.pkg] ++ lib.optional (cfg.linter == "oxlint") tooling.oxlintPkg;
    };
  };
}
