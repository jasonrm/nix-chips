{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit
    (lib)
    getExe
    mkDefault
    mkEnableOption
    mkIf
    mkOption
    mkPackageOption
    types
    ;

  cfg = config.services.imgproxy;
  domain = "imgproxy.${config.project.domainSuffix}";

  schema =
    if config.project.proxy == "haproxy" && config.services.haproxy.frontends.https.enable
    then "https"
    else if config.project.proxy == "traefik" && config.services.traefik.enableHttps
    then "https"
    else if config.project.proxy == "none" && config.programs.lego.enable
    then "https"
    else "http";

  baseUri =
    if config.project.proxy == "none"
    then "${schema}://${config.project.address}:${toString cfg.port}"
    else "${schema}://${domain}";
in {
  options = with types; {
    services.imgproxy = {
      enable = mkEnableOption "Enable Imgproxy server.";
      package = mkPackageOption pkgs "imgproxy" {};
      port = mkOption {
        type = port;
        default = 18080;
        description = "Port to run Imgproxy server on.";
      };
    };
  };

  config = mkIf cfg.enable {
    services.managed.imgproxy = {
      enable = true;
      command = getExe cfg.package;
      workingDirectory = config.dir.project;
      ports.http = cfg.port;
      env = {
        IMGPROXY_BIND = "${config.project.address}:${toString cfg.port}";
      };
      readiness.tcp = "${config.project.address}:${toString cfg.port}";
      routes = [
        {
          host = domain;
          port = "http";
        }
      ];
      runtimeEnv = {
        IMGPROXY_BASE_URI = baseUri;
      };
    };

    devShell.env = {
      IMGPROXY_PORT = mkDefault (toString cfg.port);
      IMGPROXY_DOMAIN = mkDefault domain;
    };
  };
}
