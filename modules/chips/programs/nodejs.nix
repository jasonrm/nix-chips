{
  pkgs,
  lib,
  config,
  ...
}: let
  js = import ./_js-tooling.nix {inherit pkgs lib;};
  cfg = config.programs.nodejs;
  pnpmPkg = pkgs.pnpm.override {"nodejs-slim" = cfg.pkg;};
  tooling = js.mkTooling {
    callerName = "programs.nodejs";
    pmKind = "npm";
    inherit (cfg) pkg packageManager formatter linter workingDirectory workspaces;
    inherit pnpmPkg;
  };
in {
  options.programs.nodejs = with lib.types;
    js.commonOptions config {
      extra = {
        enable = lib.mkEnableOption "nodejs support";
        pkg = js.mkOpt package config.toolchains.nodejs.package;
        packageManager = js.mkOpt (enum ["npm" "pnpm"]) "pnpm";
        formatter = js.mkOpt (enum ["eslint" "oxfmt" "none"]) "oxfmt";
        linter = js.mkOpt (enum ["eslint" "oxlint" "none"]) "oxlint";
        workspaces = js.mkOpt (listOf str) [];
      };
    };
  config = js.wireCommon cfg tooling {
    devShell = {
      pathAdditions = js.mkPathAdditions {inherit (cfg) workingDirectory workspaces;};
      contents = [cfg.pkg] ++ lib.optional (cfg.packageManager == "pnpm") pnpmPkg ++ lib.optional (cfg.formatter == "oxfmt") tooling.oxfmtPkg ++ lib.optional (cfg.linter == "oxlint") tooling.oxlintPkg;
    };
    programs.zed.settings = lib.mkIf (config.programs.zed.enable && (cfg.formatter == "oxfmt" || cfg.linter == "oxlint")) (js.mkZedOxSettings {inherit (cfg) formatter linter;});
  };
}
