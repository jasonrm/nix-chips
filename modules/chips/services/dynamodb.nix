{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (import ./_helpers.nix lib) opt;
  cfg = config.services.dynamodb;
  domain = "dynamodb.${config.project.domainSuffix}";
in {
  options.services.dynamodb = with lib.types; {
    enable = lib.mkEnableOption "dynamodb";
    package = lib.mkPackageOption pkgs "dynamodb" {};
    port = opt port config.ports.dynamodb;
    dataDir = opt str "${config.dir.data}/dynamodb";
  };
  config = lib.mkIf cfg.enable {
    services.managed.dynamodb = {
      enable = true;
      command = lib.getExe' cfg.package "dynamodb-local";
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
      runtimeEnv.AWS_ENDPOINT_URL_DYNAMODB = "http://${config.project.address}:${toString cfg.port}";
    };
    devShell.env = {
      DYNAMODB_PORT = lib.mkDefault (toString cfg.port);
      DYNAMODB_DOMAIN = lib.mkDefault domain;
    };
  };
}
