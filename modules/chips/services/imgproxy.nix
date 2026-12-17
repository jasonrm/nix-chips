{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (import ./_helpers.nix lib) ifThen opt urlScheme;
  cfg = config.services.imgproxy;
  domain = "imgproxy.${config.project.domainSuffix}";
  addr = "${config.project.address}:${toString cfg.port}";
in {
  options.services.imgproxy = with lib.types; {
    enable = lib.mkEnableOption "Imgproxy server";
    package = lib.mkPackageOption pkgs "imgproxy" {};
    port = opt port 18080;
  };
  config = lib.mkIf cfg.enable {
    services.managed.imgproxy = {
      enable = true;
      command = lib.getExe cfg.package;
      workingDirectory = config.dir.project;
      ports.http = cfg.port;
      env.IMGPROXY_BIND = addr;
      readiness.tcp = addr;
      routes = [
        {
          host = domain;
          port = "http";
        }
      ];
      runtimeEnv.IMGPROXY_BASE_URI = "${urlScheme config}://${ifThen (config.project.proxy == "none") addr domain}";
    };
    devShell.env = {
      IMGPROXY_PORT = lib.mkDefault (toString cfg.port);
      IMGPROXY_DOMAIN = lib.mkDefault domain;
    };
  };
}
