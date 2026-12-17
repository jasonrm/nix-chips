{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit
    (lib)
    getExe'
    mkDefault
    mkEnableOption
    mkIf
    mkOption
    mkPackageOption
    types
    ;

  cfg = config.services.dynamodb;
  endpoint = "http://${config.project.address}:${toString cfg.port}";
  domain = "dynamodb.${config.project.domainSuffix}";
in {
  options = with types; {
    services.dynamodb = {
      enable = mkEnableOption "enable dynamodb";
      package = mkPackageOption pkgs "dynamodb" {};
      port = mkOption {
        type = port;
        default = config.ports.dynamodb;
      };
      dataDir = mkOption {
        type = str;
        default = "${config.dir.data}/dynamodb";
      };
    };
  };

  config = mkIf cfg.enable {
    services.managed.dynamodb = {
      enable = true;
      command = getExe' cfg.package "dynamodb-local";
      workingDirectory = cfg.dataDir;
      dirs.${cfg.dataDir}.mode = "0755";
      ports.http = cfg.port;
      env = {
        DYNAMODB_PORT = toString cfg.port;
        DYNAMODB_DATA_PATH = cfg.dataDir;
      };
      readiness.tcp = "${config.project.address}:${toString cfg.port}";
      routes = [
        {
          host = domain;
          port = "http";
        }
      ];
      runtimeEnv = {
        AWS_ENDPOINT_URL_DYNAMODB = endpoint;
      };
    };

    devShell.env = {
      DYNAMODB_PORT = mkDefault (toString cfg.port);
      DYNAMODB_DOMAIN = mkDefault domain;
    };
  };
}
