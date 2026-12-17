{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit
    (lib)
    attrNames
    escapeShellArg
    filterAttrs
    imap0
    listToAttrs
    mapAttrs'
    mapAttrsToList
    mkEnableOption
    mkIf
    mkOption
    mkPackageOption
    nameValuePair
    optional
    optionalString
    sort
    types
    ;

  cfg = config.services.sql-tap;
  projectAddress = config.project.address;

  sortedNames = sort builtins.lessThan (attrNames cfg.instances);
  nameToIndex = listToAttrs (imap0 (i: name: {
      inherit name;
      value = i;
    })
    sortedNames);

  enabledInstances = filterAttrs (_: opts: opts.enable) cfg.instances;
in {
  options = with types; {
    services.sql-tap = {
      package = mkPackageOption pkgs "sql-tap" {};

      listenBasePort = mkOption {
        type = port;
        default = 9081;
        description = "Base port for proxy listeners. Each instance gets base + index.";
      };

      grpcBasePort = mkOption {
        type = port;
        default = 9091;
        description = "Base port for gRPC servers. Each instance gets base + index.";
      };

      instances = mkOption {
        type = attrsOf (submodule ({
          name,
          config,
          ...
        }: let
          idx = nameToIndex.${name};
        in {
          options = {
            enable = mkEnableOption "Enable this sql-tap instance";

            driver = mkOption {
              type = enum ["postgres" "mysql"];
              description = "Database driver (postgres or mysql).";
            };

            upstream = mkOption {
              type = str;
              description = "Upstream database address (e.g. localhost:5432).";
            };

            listenPort = mkOption {
              type = port;
              default = cfg.listenBasePort + idx;
              description = "Port for the sql-tap proxy to listen on.";
            };

            listen = mkOption {
              type = str;
              default = "${projectAddress}:${toString config.listenPort}";
              readOnly = true;
              description = "Computed listen address for the sql-tap proxy.";
            };

            grpcPort = mkOption {
              type = port;
              default = cfg.grpcBasePort + idx;
              description = "Port for the gRPC server.";
            };

            grpc = mkOption {
              type = str;
              default = "${projectAddress}:${toString config.grpcPort}";
              readOnly = true;
              description = "Computed gRPC address for the TUI client.";
            };

            dsnEnv = mkOption {
              type = str;
              default = "DATABASE_URL";
              description = "Environment variable containing DSN for EXPLAIN support.";
            };

            envFile = mkOption {
              type = nullOr str;
              default = null;
              description = "Runtime path to an environment file sourced before starting sql-tapd.";
            };
          };
        }));
        default = {};
        description = "sql-tap proxy instances.";
      };
    };
  };

  config = mkIf (enabledInstances != {}) {
    services.managed =
      mapAttrs' (
        name: opts: let
          sqltapdExec = pkgs.writeShellScriptBin "sql-tapd-${name}" ''
            ${optionalString (opts.envFile != null && opts.envFile != "") ''
              if [ -f ${escapeShellArg opts.envFile} ]; then
                set -o allexport
                source ${escapeShellArg opts.envFile}
                set +o allexport
              fi
            ''}
            exec ${cfg.package}/bin/sql-tapd \
              -driver ${escapeShellArg opts.driver} \
              -listen ${escapeShellArg opts.listen} \
              -upstream ${escapeShellArg opts.upstream} \
              -grpc ${escapeShellArg opts.grpc} \
              -dsn-env ${escapeShellArg opts.dsnEnv}
          '';
        in
          nameValuePair "sql-tapd-${name}" {
            enable = true;
            command = "${sqltapdExec}/bin/sql-tapd-${name}";
            ports = {
              listen = opts.listenPort;
              grpc = opts.grpcPort;
            };
            readiness.tcp = opts.listen;
          }
      )
      enabledInstances;

    devShell.contents =
      mapAttrsToList (
        name: opts:
          pkgs.writeShellScriptBin "sql-tap-${name}" ''
            exec ${cfg.package}/bin/sql-tap ${escapeShellArg opts.grpc} "$@"
          ''
      )
      enabledInstances;
  };
}
