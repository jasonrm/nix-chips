{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (lib) concatMapAttrs genAttrs mkEnableOption mkIf mkOption optionalAttrs types;
  cfg = config.programs.deploy;
  envMap = {
    flake = "DEPLOY_FLAKE";
    job = "DEPLOY_JOB";
    namespace = "NOMAD_NAMESPACE";
    nomadAddr = "NOMAD_ADDR";
    targetHost = "DEPLOY_TARGET_HOST";
    baseDomain = "DEPLOY_BASE_DOMAIN";
    targetSystem = "DEPLOY_TARGET_SYSTEM";
  };
  mkOpt = type: default: mkOption {inherit type default;};
in {
  options.programs.deploy = with types;
    {
      enable = mkEnableOption "nix-chips Nomad deploy CLI";
      pkg = mkOpt package pkgs.chips-deploy;
      authMethod = mkOpt (enum ["none" "tsidp"]) "none";
      tokenCache = mkOpt (nullOr str) null;
    }
    // genAttrs (builtins.attrNames envMap) (_: mkOpt (nullOr str) null);

  config = mkIf cfg.enable {
    devShell = {
      contents = [cfg.pkg];
      env =
        concatMapAttrs (k: envName: optionalAttrs (cfg.${k} != null) {${envName} = cfg.${k};}) envMap
        // {
          DEPLOY_AUTH_METHOD = cfg.authMethod;
          NOMAD_TOKEN_CACHE =
            if cfg.tokenCache != null
            then cfg.tokenCache
            else if (config.dir.project or null) != null
            then "${config.dir.data}/nomad-tokens"
            else ".chips/nomad-tokens";
        };
    };
  };
}
