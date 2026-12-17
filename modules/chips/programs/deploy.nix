{
  pkgs,
  lib,
  config,
  ...
}:
with lib; let
  cfg = config.programs.deploy;
  hasProjectDir = config ? dir && (config.dir.project or null) != null;
  defaultTokenCache =
    if cfg.tokenCache != null
    then cfg.tokenCache
    else if hasProjectDir
    then "${config.dir.data}/nomad-tokens"
    else ".chips/nomad-tokens";
in {
  options.programs.deploy = with types; {
    enable = mkEnableOption "nix-chips Nomad deploy CLI in this devShell";

    pkg = mkOption {
      type = package;
      default = pkgs.chips-deploy;
      description = "Package providing the `deploy` binary.";
    };

    flake = mkOption {
      type = nullOr str;
      default = null;
      description = "Default external flake path/ref providing nomadJobs (sets DEPLOY_FLAKE).";
    };

    job = mkOption {
      type = nullOr str;
      default = null;
      description = "Default nomadJobs attribute name to deploy (sets DEPLOY_JOB).";
    };

    namespace = mkOption {
      type = nullOr str;
      default = null;
      description = "Default Nomad namespace (sets NOMAD_NAMESPACE).";
    };

    nomadAddr = mkOption {
      type = nullOr str;
      default = null;
      description = "Default Nomad HTTP API URL (sets NOMAD_ADDR).";
    };

    targetHost = mkOption {
      type = nullOr str;
      default = null;
      description = "Default remote Nix SSH store URI such as ssh-ng://build-host (sets DEPLOY_TARGET_HOST).";
    };

    baseDomain = mkOption {
      type = nullOr str;
      default = null;
      description = "Default preview base domain such as preview.example.com (sets DEPLOY_BASE_DOMAIN).";
    };

    targetSystem = mkOption {
      type = nullOr str;
      default = null;
      description = "Default target Linux architecture such as x86_64-linux (sets DEPLOY_TARGET_SYSTEM).";
    };

    authMethod = mkOption {
      type = enum ["none" "tsidp"];
      default = "none";
      description = "Nomad authentication method when NOMAD_TOKEN is unset (`none` or `tsidp` OIDC).";
    };

    tokenCache = mkOption {
      type = nullOr str;
      default = null;
      description = "Directory or file path for cached `tsidp` Nomad ACL tokens (sets NOMAD_TOKEN_CACHE).";
    };
  };

  config = mkIf cfg.enable {
    devShell = {
      contents = [cfg.pkg];
      env =
        optionalAttrs (cfg.flake != null) {DEPLOY_FLAKE = cfg.flake;}
        // optionalAttrs (cfg.job != null) {DEPLOY_JOB = cfg.job;}
        // optionalAttrs (cfg.namespace != null) {NOMAD_NAMESPACE = cfg.namespace;}
        // optionalAttrs (cfg.nomadAddr != null) {NOMAD_ADDR = cfg.nomadAddr;}
        // optionalAttrs (cfg.targetHost != null) {DEPLOY_TARGET_HOST = cfg.targetHost;}
        // optionalAttrs (cfg.baseDomain != null) {DEPLOY_BASE_DOMAIN = cfg.baseDomain;}
        // optionalAttrs (cfg.targetSystem != null) {DEPLOY_TARGET_SYSTEM = cfg.targetSystem;}
        // {
          DEPLOY_AUTH_METHOD = cfg.authMethod;
          NOMAD_TOKEN_CACHE = defaultTokenCache;
        };
    };
  };
}
