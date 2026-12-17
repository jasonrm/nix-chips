{
  lib,
  config,
  ...
}: let
  inherit
    (lib)
    mapAttrs
    mkIf
    mkOption
    types
    ;

  cfg = config.services.httpServices;
in {
  options = with types; {
    services.httpServices = mkOption {
      default = {};
      description = ''
        One supervised HTTP process routed through the active proxy: delegates to
        services.managed.<name>.
      '';
      type = attrsOf (submodule ({name, ...}: {
        options = {
          command = mkOption {
            type = str;
            description = "Command to supervise.";
          };
          port = mkOption {
            type = port;
            description = "Port the service listens on (bound on project.address).";
          };
          host = mkOption {
            type = str;
            default = "${name}.${config.project.domainSuffix}";
            description = "Hostname routed to this service. Defaults to <name>.<domainSuffix>.";
          };
          autostart = mkOption {
            type = bool;
            default = false;
          };
          directory = mkOption {
            type = nullOr str;
            default = null;
            description = "Working directory for the supervised process (null = supervisord default).";
          };
          environment = mkOption {
            type = listOf str;
            default = [];
          };
          envFiles = mkOption {
            type = listOf (oneOf [path str]);
            default = [];
          };
          backendExtraConfig = mkOption {
            type = lines;
            default = "";
            description = "Raw lines appended to the backend block (e.g. timeout tunnel 1h).";
          };
          programExtraConfig = mkOption {
            type = attrs;
            default = {};
            description = "Extra attributes merged into the generated supervisord program.";
          };
        };
      }));
    };
  };

  config = mkIf (cfg != {}) {
    services.managed =
      mapAttrs (
        _: svc: {
          enable = true;
          inherit (svc) command autostart envFiles;
          workingDirectory = svc.directory;
          ports.http = svc.port;
          readiness.tcp = "${config.project.address}:${toString svc.port}";
          routes = [
            {
              inherit (svc) host;
              port = "http";
              inherit (svc) backendExtraConfig;
            }
          ];
          supervisord =
            {
              environment = svc.environment;
            }
            // svc.programExtraConfig;
        }
      )
      cfg;
  };
}
