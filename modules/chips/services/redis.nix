{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (import ./_helpers.nix lib) dirs0755 ifThen opt;
  topConfig = config;
  cfg = config.services.redis;
  mkVal = v: ifThen (v == true) "yes" (ifThen (v == false) "no" (lib.generators.mkValueStringDefault {} v));
  redisConf = s:
    pkgs.writeText "redis.conf" (lib.generators.toKeyValue {
      listsAsDuplicateKeys = true;
      mkKeyValue = lib.generators.mkKeyValueDefault {mkValueString = mkVal;} " ";
    } (lib.filterAttrs (_: v: v != null) s));
  redisName = n: "redis" + lib.optionalString (n != "") ("-" + n);
  enabled = lib.filterAttrs (_: c: c.enable) cfg.servers;
  tcp = lib.filterAttrs (_: c: c.port > 0) enabled;
  primary = ifThen (enabled ? "" && enabled."".port > 0) enabled."" (ifThen (tcp != {}) (lib.head (lib.attrValues tcp)) null);
  serverBin = "${cfg.package}/bin/${cfg.package.serverBin or "redis-server"}";
in {
  options.services.redis = with lib.types; {
    enable = lib.mkEnableOption "Redis server";
    package = lib.mkPackageOption pkgs "redis" {};
    servers = opt (attrsOf (submodule ({
      name,
      config,
      ...
    }: {
      options = {
        enable = lib.mkEnableOption "Redis instance ${name}";
        bind = opt (nullOr str) topConfig.project.address;
        port = opt (ints.between 0 65535) (ifThen (name == "") topConfig.ports.redis 0);
        dataDir = opt str "${topConfig.dir.data}/${redisName name}";
        unixSocket = opt (nullOr str) null;
        unixSocketPerm = opt int 660;
        logLevel = opt str "notice";
        databases = opt int 16;
        save = opt (listOf (listOf (oneOf [int str]))) [];
        settings = opt (attrsOf (nullOr (oneOf [bool int str (listOf str)]))) {};
        extraParams = opt (listOf str) [];
        user = opt str "";
        group = opt str "";
      };
      config.settings =
        {
          daemonize = lib.mkDefault false;
          port = lib.mkDefault config.port;
          loglevel = lib.mkDefault config.logLevel;
          databases = lib.mkDefault config.databases;
          dir = lib.mkDefault config.dataDir;
        }
        // lib.optionalAttrs (config.bind != null) {bind = lib.mkDefault config.bind;}
        // lib.optionalAttrs (config.unixSocket != null) {
          unixsocket = lib.mkDefault config.unixSocket;
          unixsocketperm = lib.mkDefault config.unixSocketPerm;
        }
        // lib.optionalAttrs (config.save != []) {save = lib.mkDefault (map (e: lib.concatStringsSep " " (map toString e)) config.save);};
    }))) {};
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {services.redis.servers."".enable = lib.mkDefault true;})
    (lib.mkIf (enabled != {}) {
      services.managed = lib.mapAttrs' (n: c:
        lib.nameValuePair (redisName n) {
          enable = true;
          command = "${serverBin} ${redisConf c.settings} ${lib.escapeShellArgs c.extraParams}";
          dirs = dirs0755 ([c.dataDir] ++ lib.optional (c.unixSocket != null) (builtins.dirOf c.unixSocket));
          ports = lib.optionalAttrs (c.port > 0) {redis = c.port;};
          readiness = lib.optionalAttrs (c.port > 0) {tcp = "${ifThen (c.bind != null) c.bind topConfig.project.address}:${toString c.port}";};
        })
      enabled;
      devShell = {
        contents = [cfg.package];
        env = lib.optionalAttrs (primary != null) {
          REDIS_HOST = lib.mkDefault (ifThen (primary.bind != null) primary.bind topConfig.project.address);
          REDIS_PORT = lib.mkDefault (toString primary.port);
        };
      };
    })
  ];
}
