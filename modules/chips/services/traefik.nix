{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (import ./_helpers.nix lib) opt;
  cfg = config.services.traefik;
  staticDir = pkgs.writeTextFile {
    name = "traefik-conf";
    destination = "/static.yaml";
    text = builtins.toJSON {
      http = lib.filterAttrs (_: v: v != {}) {
        inherit (cfg) middlewares services;
        routers =
          {
            traefik = {
              entryPoints = ["traefik"];
              service = "api@internal";
              rule = "PathPrefix(`/`)";
            };
          }
          // cfg.routers;
      };
    };
  };
  eps = {inherit (cfg.entryPoints) http traefik;} // lib.optionalAttrs cfg.enableHttps {inherit (cfg.entryPoints) https;};
  conf = pkgs.writeText "traefik.yaml" (builtins.toJSON (lib.filterAttrs (_: v: v != {}) {
    inherit (cfg) certificatesResolvers;
    entryPoints = lib.mapAttrs (_: v:
      lib.filterAttrs (_: x: x != {}) {
        http = v.http or {};
        address = "${config.project.address}:${toString v.port}";
      })
    eps;
    api.dashboard = true;
    log.level = cfg.logLevel;
    providers.file.filename = "${staticDir}/static.yaml";
  }));
  execBin = pkgs.writeShellScriptBin "traefik-exec" ''
    ${lib.optionalString (cfg.environmentFile != null && cfg.environmentFile != "") ''[ -f ${lib.escapeShellArg cfg.environmentFile} ] && { set -a; source ${lib.escapeShellArg cfg.environmentFile}; set +a; }''}
    exec ${lib.getExe cfg.package} --configfile=${conf}
  '';
  alloc = n: port: {
    ${n} = {
      inherit port;
      host = config.project.address;
      owner = "services.traefik";
    };
  };
in {
  options.services.traefik = with lib.types; {
    enable = lib.mkEnableOption "traefik";
    package = lib.mkPackageOption pkgs "traefik" {};
    enableHttps = lib.mkEnableOption "HTTPS entry point";
    debug = lib.mkEnableOption "debug";
    logLevel = opt str "error";
    environment = opt (listOf str) [];
    environmentFile = opt (nullOr str) null;
    domains = opt (listOf str) ["localhost"];
    certificatesResolvers = opt attrs {};
    middlewares = opt attrs {};
    routers = opt attrs {};
    services = opt attrs {};
    entryPoints = {
      http.port = opt port config.ports.http;
      traefik.port = opt port config.ports.traefik;
      https = {
        port = opt port config.ports.https;
        http = opt attrs {};
      };
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      ports.allocations = alloc "traefik-http" cfg.entryPoints.http.port // alloc "traefik-dashboard" cfg.entryPoints.traefik.port // lib.optionalAttrs cfg.enableHttps (alloc "traefik-https" cfg.entryPoints.https.port);
      programs.supervisord.programs.traefik = {
        command = "${lib.optionalString pkgs.stdenv.hostPlatform.isDarwin "sudo -E "}${execBin}/bin/traefik-exec";
        environment = cfg.environment;
      };
      devShell.contents = [(pkgs.writeShellScriptBin "traefik-debug" ''echo "traefik config: ${conf}"; cat ${conf}; echo "traefik static config: ${staticDir}/static.yaml"; cat ${staticDir}/static.yaml'')];
    })
    (lib.mkIf cfg.debug {
      devShell.hooks.traefik-debug = {
        phase = "setup";
        when = "always";
        script = ''echo "traefik config: ${conf}"; echo "traefik static config: ${staticDir}/static.yaml"'';
      };
    })
  ];
}
