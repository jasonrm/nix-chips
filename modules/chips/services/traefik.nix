{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit
    (lib)
    filterAttrs
    getExe
    mapAttrs
    mkEnableOption
    mkIf
    mkMerge
    mkOption
    mkPackageOption
    optionalAttrs
    optionalString
    types
    ;
  inherit (pkgs) writeText;

  cfg = config.services.traefik;

  innerConfig = {
    http = filterAttrs (_: v: v != {}) {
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

  staticConfDir = pkgs.writeTextFile {
    name = "traefik-conf";
    destination = "/static.yaml";
    text = builtins.toJSON innerConfig;
  };

  activeEntryPoints =
    {
      inherit (cfg.entryPoints) http traefik;
    }
    // optionalAttrs cfg.enableHttps {
      inherit (cfg.entryPoints) https;
    };

  serverConfig = filterAttrs (_: v: v != {}) {
    inherit (cfg) certificatesResolvers;

    entryPoints =
      mapAttrs (
        _: v:
          filterAttrs (_: val: val != {}) {
            http = v.http or {};
            address = "${config.project.address}:${toString v.port}";
          }
      )
      activeEntryPoints;

    api = {
      dashboard = true;
    };

    log = {
      level = cfg.logLevel;
    };

    providers.file = {
      filename = "${staticConfDir}/static.yaml";
    };
  };

  traefikConf = writeText "traefik.yaml" (builtins.toJSON serverConfig);

  traefikExec = pkgs.writeShellScriptBin "traefik-exec" ''
    ${optionalString (cfg.environmentFile != null && cfg.environmentFile != "") ''
      if [ -f ${lib.escapeShellArg cfg.environmentFile} ]; then
        set -o allexport
        source ${lib.escapeShellArg cfg.environmentFile}
        set +o allexport
      fi
    ''}
    exec ${getExe cfg.package} --configfile=${traefikConf}
  '';

  traefik-debug = pkgs.writeShellScriptBin "traefik-debug" ''
    echo "traefik config: ${traefikConf}"
    cat ${traefikConf}
    echo "traefik static config: ${staticConfDir}/static.yaml"
    cat ${staticConfDir}/static.yaml
  '';
in {
  options = with types; {
    services.traefik = {
      enable = mkEnableOption "enable traefik";
      package = mkPackageOption pkgs "traefik" {};
      enableHttps = mkEnableOption "enable HTTPS entry point";
      debug = mkEnableOption "debug";
      logLevel = mkOption {
        type = str;
        default = "error";
      };
      environment = mkOption {
        type = listOf str;
        default = [];
      };
      environmentFile = mkOption {
        type = nullOr str;
        default = null;
      };
      domains = mkOption {
        type = listOf str;
        default = ["localhost"];
      };
      certificatesResolvers = mkOption {
        type = attrs;
        default = {};
      };
      middlewares = mkOption {
        type = attrs;
        default = {};
      };
      routers = mkOption {
        type = attrs;
        default = {};
      };
      services = mkOption {
        type = attrs;
        default = {};
      };
      entryPoints = {
        http = {
          port = mkOption {
            type = port;
            default = config.ports.http;
          };
        };
        traefik = {
          port = mkOption {
            type = port;
            default = config.ports.traefik;
          };
        };
        https = {
          port = mkOption {
            type = port;
            default = config.ports.https;
          };
          http = mkOption {
            type = attrs;
            default = {};
          };
        };
      };
    };
  };

  config = mkMerge [
    (mkIf cfg.enable {
      ports.allocations =
        {
          traefik-http = {
            port = cfg.entryPoints.http.port;
            host = config.project.address;
            owner = "services.traefik";
          };
          traefik-dashboard = {
            port = cfg.entryPoints.traefik.port;
            host = config.project.address;
            owner = "services.traefik";
          };
        }
        // optionalAttrs cfg.enableHttps {
          traefik-https = {
            port = cfg.entryPoints.https.port;
            host = config.project.address;
            owner = "services.traefik";
          };
        };

      programs.supervisord.programs.traefik = {
        command =
          if pkgs.stdenv.hostPlatform.isDarwin
          then "sudo -E ${traefikExec}/bin/traefik-exec"
          else "${traefikExec}/bin/traefik-exec";
        environment = cfg.environment;
      };

      devShell.contents = [traefik-debug];
    })
    (mkIf cfg.debug {
      devShell.hooks.traefik-debug = {
        phase = "setup";
        when = "always";
        script = ''
          echo "traefik config: ${traefikConf}"
          echo "traefik static config: ${staticConfDir}/static.yaml"
        '';
      };
    })
  ];
}
