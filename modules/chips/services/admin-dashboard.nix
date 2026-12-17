{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit
    (lib)
    mkIf
    mkMerge
    mkOption
    optionalString
    types
    ;

  cfg = config.project.admin;
  victoriaCfg = config.services.victorialogs;

  chipsSync =
    if pkgs ? chips-sync
    then "${pkgs.chips-sync}/bin/chips-sync"
    else "chips-sync";

  victorialogsUrl =
    if !victoriaCfg.enable
    then null
    else if config.project.proxy == "haproxy"
    then "${
      if config.services.haproxy.frontends.https.enable
      then "https"
      else "http"
    }://logs.${config.project.domainSuffix}"
    else if config.project.proxy == "traefik"
    then "${
      if config.services.traefik.enableHttps
      then "https"
      else "http"
    }://logs.${config.project.domainSuffix}"
    else "http://${victoriaCfg.host}:${toString victoriaCfg.portHttp}";

  adminConfig = pkgs.writeText "admin-config.json" (builtins.toJSON {
    inherit (cfg) title;
    domain = cfg.host;
    profiles = config.project.profiles;
    metaProfiles = config.project.metaProfiles;
    links = cfg.links;
    inherit victorialogsUrl;
  });

  adminSite = pkgs.runCommand "admin-dashboard-site" {} ''
    mkdir -p $out
    cp ${./admin-dashboard/index.html} $out/index.html
    cp ${adminConfig} $out/config.json
  '';
in {
  options = with types; {
    project.admin = {
      enable = mkOption {
        type = bool;
        default = true;
        description = "Admin dashboard for supervised services at the bare project domain.";
      };
      host = mkOption {
        type = str;
        default = config.project.domainSuffix;
        description = "Hostname the dashboard is served on.";
      };
      title = mkOption {
        type = str;
        default =
          if config.project.name != ""
          then config.project.name
          else config.project.domainSuffix;
        defaultText = "project.name, or project.domainSuffix when unset";
        description = "Page title shown in the dashboard header.";
      };
      port = mkOption {
        type = port;
        default = 8182;
        description = "Local static server port backing the dashboard.";
      };
      links = mkOption {
        type = listOf (submodule {
          options = {
            name = mkOption {type = str;};
            url = mkOption {type = str;};
          };
        });
        default = [];
        description = "Custom header links shown in the dashboard.";
      };
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      ports.allocations.admin = {
        port = cfg.port;
        host = config.project.address;
        owner = "project.admin";
      };

      services.managed.admin = {
        enable = true;
        command = "${chipsSync} serve-static --root ${adminSite} --bind ${config.project.address}:${toString cfg.port}";
        readiness.http = "http://${config.project.address}:${toString cfg.port}/config.json";
      };
    }

    (mkIf (config.project.proxy == "haproxy") {
      # Supervisord's HTTP API lives same-origin under the dashboard host,
      # with strict Host + Origin validation preceding the catch-all admin route.
      services.haproxy.routes = {
        admin-api = {
          host = cfg.host;
          backend = "supervisord";
          priority = 50;
          pathExact = ["/RPC2"];
          pathBeg = ["/program/" "/supervisor/"];
          allowedOrigins = [
            "https://${cfg.host}"
            "http://${cfg.host}"
          ];
        };
        admin = {
          host = cfg.host;
          backend = "admin";
          priority = 600;
        };
      };

      services.haproxy.backends.admin.servers = [
        {
          name = "admin";
          address = "${config.project.address}:${toString cfg.port}";
        }
      ];
    })

    (mkIf (config.project.proxy == "traefik") {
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
        services.admin.loadBalancer.servers = [
          {url = "http://${config.project.address}:${toString cfg.port}";}
        ];
      };
    })
  ]);
}
