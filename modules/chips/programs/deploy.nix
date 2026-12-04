{
  pkgs,
  lib,
  config,
  ...
}:
with lib; let
  cfg = config.programs.deploy;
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
  };

  config = mkIf cfg.enable {
    devShell = {
      contents = [cfg.pkg];
      environment =
        optional (cfg.flake != null) "DEPLOY_FLAKE=${cfg.flake}"
        ++ optional (cfg.job != null) "DEPLOY_JOB=${cfg.job}"
        ++ optional (cfg.namespace != null) "NOMAD_NAMESPACE=${cfg.namespace}"
        ++ optional (cfg.nomadAddr != null) "NOMAD_ADDR=${cfg.nomadAddr}"
        ++ optional (cfg.targetHost != null) "DEPLOY_TARGET_HOST=${cfg.targetHost}"
        ++ optional (cfg.baseDomain != null) "DEPLOY_BASE_DOMAIN=${cfg.baseDomain}"
        ++ optional (cfg.targetSystem != null) "DEPLOY_TARGET_SYSTEM=${cfg.targetSystem}";
    };
  };
}
