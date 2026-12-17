{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit
    (lib)
    attrValues
    escapeShellArgs
    filterAttrs
    generators
    head
    mapAttrs'
    mkDefault
    mkEnableOption
    mkIf
    mkMerge
    mkOption
    mkPackageOption
    nameValuePair
    optional
    optionalAttrs
    optionalString
    types
    ;

  topConfig = config;
  cfg = config.services.redis;

  mkValueString = value:
    if value == true
    then "yes"
    else if value == false
    then "no"
    else generators.mkValueStringDefault {} value;

  redisConfig = settings:
    pkgs.writeText "redis.conf" (
      generators.toKeyValue {
        listsAsDuplicateKeys = true;
        mkKeyValue = generators.mkKeyValueDefault {inherit mkValueString;} " ";
      } (filterAttrs (_: v: v != null) settings)
    );

  redisName = name: "redis" + optionalString (name != "") ("-" + name);
  enabledServers = filterAttrs (_: conf: conf.enable) cfg.servers;
  tcpServers = filterAttrs (_: conf: conf.port > 0) enabledServers;
  primaryServer =
    if enabledServers ? "" && enabledServers."".port > 0
    then enabledServers.""
    else if tcpServers != {}
    then head (attrValues tcpServers)
    else null;

  serverBin = "${cfg.package}/bin/${cfg.package.serverBin or "redis-server"}";
in {
  imports = [];

  options.services.redis = with types; {
    enable = mkEnableOption "Redis server";

    package = mkPackageOption pkgs "redis" {};

    servers = mkOption {
      default = {};
      description = "Redis server instances.";
      type = attrsOf (submodule ({
        name,
        config,
        ...
      }: {
        options = {
          enable = mkEnableOption "Redis server instance ${name}";

          bind = mkOption {
            type = nullOr str;
            default = topConfig.project.address;
            description = "IP interface to bind to (null binds all interfaces).";
          };

          port = mkOption {
            type = ints.between 0 65535;
            default =
              if name == ""
              then topConfig.ports.redis
              else 0;
            description = "TCP port to listen on (0 disables TCP).";
          };

          dataDir = mkOption {
            type = str;
            default = "${topConfig.dir.data}/${redisName name}";
            description = "Directory for Redis persistence files.";
          };

          unixSocket = mkOption {
            type = nullOr str;
            default = null;
            description = "Optional UNIX socket path.";
          };

          unixSocketPerm = mkOption {
            type = int;
            default = 660;
          };

          logLevel = mkOption {
            type = str;
            default = "notice";
          };

          databases = mkOption {
            type = int;
            default = 16;
          };

          save = mkOption {
            type = listOf (listOf (oneOf [int str]));
            default = [];
          };

          settings = mkOption {
            type = attrsOf (nullOr (oneOf [bool int str (listOf str)]));
            default = {};
            description = "Redis configuration directives written to redis.conf.";
          };

          extraParams = mkOption {
            type = listOf str;
            default = [];
          };

          user = mkOption {
            type = str;
            default = "";
          };

          group = mkOption {
            type = str;
            default = "";
          };
        };

        config = {
          settings =
            {
              daemonize = mkDefault false;
              port = mkDefault config.port;
              loglevel = mkDefault config.logLevel;
              databases = mkDefault config.databases;
              dir = mkDefault config.dataDir;
            }
            // optionalAttrs (config.bind != null) {
              bind = mkDefault config.bind;
            }
            // optionalAttrs (config.unixSocket != null) {
              unixsocket = mkDefault config.unixSocket;
              unixsocketperm = mkDefault config.unixSocketPerm;
            }
            // optionalAttrs (config.save != []) {
              save = mkDefault (map (entry: builtins.concatStringsSep " " (map toString entry)) config.save);
            };
        };
      }));
    };
  };

  config = mkMerge [
    (mkIf cfg.enable {
      services.redis.servers."" = {
        enable = mkDefault true;
      };
    })

    (mkIf (enabledServers != {}) {
      services.managed =
        mapAttrs' (
          name: conf: let
            svcName = redisName name;
            bindHost =
              if conf.bind != null
              then conf.bind
              else topConfig.project.address;
          in
            nameValuePair svcName {
              enable = true;
              command = "${serverBin} ${redisConfig conf.settings} ${escapeShellArgs conf.extraParams}";
              dirs =
                {
                  ${conf.dataDir}.mode = "0755";
                }
                // optionalAttrs (conf.unixSocket != null) {
                  ${builtins.dirOf conf.unixSocket}.mode = "0755";
                };
              ports = optionalAttrs (conf.port > 0) {
                redis = conf.port;
              };
              readiness = optionalAttrs (conf.port > 0) {
                tcp = "${bindHost}:${toString conf.port}";
              };
            }
        )
        enabledServers;

      devShell = {
        contents = [cfg.package];
        env = optionalAttrs (primaryServer != null) {
          REDIS_HOST = mkDefault (
            if primaryServer.bind != null
            then primaryServer.bind
            else topConfig.project.address
          );
          REDIS_PORT = mkDefault (toString primaryServer.port);
        };
      };
    })
  ];
}
