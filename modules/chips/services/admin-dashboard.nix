{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (import ./_helpers.nix lib) ifThen opt urlScheme;
  cfg = config.project.admin;
  vCfg = config.services.victorialogs;
  chipsSync = "${pkgs.chips-sync or (pkgs.callPackage ../../../sync {})}/bin/chips-sync";
  addr = "${config.project.address}:${toString cfg.port}";
  victorialogsUrl = ifThen (!vCfg.enable) null (ifThen (config.project.proxy == "none") "http://${vCfg.host}:${toString vCfg.portHttp}" "${urlScheme config}://logs.${config.project.domainSuffix}");
  adminConfig = pkgs.writeText "admin-config.json" (builtins.toJSON {
    inherit (cfg) title links;
    domain = cfg.host;
    inherit (config.project) profiles metaProfiles;
    inherit victorialogsUrl;
  });
  adminSite = pkgs.runCommand "admin-dashboard-site" {} "mkdir -p $out; cp ${./admin-dashboard/index.html} $out/index.html; cp ${adminConfig} $out/config.json";
in {
  options.project.admin = with lib.types; {
    enable = opt bool true;
    host = opt str config.project.domainSuffix;
    title = opt str (ifThen (config.project.name != "") config.project.name config.project.domainSuffix);
    port = opt port 8182;
    links = opt (listOf (submodule {
      options = {
        name = lib.mkOption {type = str;};
        url = lib.mkOption {type = str;};
      };
    })) [];
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      services.managed.admin = {
        enable = true;
        command = "${chipsSync} serve-static --root ${adminSite} --bind ${addr}";
        ports.http = cfg.port;
        readiness.http = "http://${addr}/config.json";
      };
    }
    (lib.mkIf (config.project.proxy == "haproxy") {
      services.haproxy = {
        routes = {
          admin-api = {
            host = cfg.host;
            backend = "supervisord";
            priority = 50;
            pathExact = ["/RPC2"];
            pathBeg = ["/program/" "/supervisor/"];
            allowedOrigins = ["https://${cfg.host}" "http://${cfg.host}"];
          };
          admin = {
            host = cfg.host;
            backend = "admin";
            priority = 600;
          };
        };
        backends.admin.servers = [
          {
            name = "admin";
            address = addr;
          }
        ];
      };
    })
    (lib.mkIf (config.project.proxy == "traefik") {
      services.traefik = {
        routers = {
          admin-api = {
            service = "supervisord";
            priority = 100;
            rule = "Host(`${cfg.host}`) && (Path(`/RPC2`) || PathPrefix(`/program/`) || PathPrefix(`/supervisor/`))";
          };
          admin = {
            service = "admin";
            priority = 10;
            rule = "Host(`${cfg.host}`)";
          };
        };
        services.admin.loadBalancer.servers = [{url = "http://${addr}";}];
      };
    })
  ]);
}
