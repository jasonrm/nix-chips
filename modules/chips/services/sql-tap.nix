{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (import ./_helpers.nix lib) opt ro;
  cfg = config.services.sql-tap;
  addr = config.project.address;
  idxOf = lib.listToAttrs (lib.imap0 (i: n: lib.nameValuePair n i) (lib.sort builtins.lessThan (lib.attrNames cfg.instances)));
  enabled = lib.filterAttrs (_: o: o.enable) cfg.instances;
in {
  options.services.sql-tap = with lib.types; {
    package = lib.mkPackageOption pkgs "sql-tap" {};
    listenBasePort = opt port 9081;
    grpcBasePort = opt port 9091;
    instances = opt (attrsOf (submodule ({
      name,
      config,
      ...
    }: {
      options = {
        enable = lib.mkEnableOption "sql-tap instance ${name}";
        driver = lib.mkOption {type = enum ["postgres" "mysql"];};
        upstream = lib.mkOption {type = str;};
        listenPort = opt port (cfg.listenBasePort + idxOf.${name});
        listen = ro str "${addr}:${toString config.listenPort}";
        grpcPort = opt port (cfg.grpcBasePort + idxOf.${name});
        grpc = ro str "${addr}:${toString config.grpcPort}";
        dsnEnv = opt str "DATABASE_URL";
        envFile = opt (nullOr str) null;
      };
    }))) {};
  };

  config = lib.mkIf (enabled != {}) {
    services.managed = lib.mapAttrs' (n: o:
      lib.nameValuePair "sql-tapd-${n}" {
        enable = true;
        command = lib.escapeShellArgs ["${cfg.package}/bin/sql-tapd" "-driver" o.driver "-listen" o.listen "-upstream" o.upstream "-grpc" o.grpc "-dsn-env" o.dsnEnv];
        envFiles = lib.optional (o.envFile != null && o.envFile != "") o.envFile;
        ports = {
          listen = o.listenPort;
          grpc = o.grpcPort;
        };
        readiness.tcp = o.listen;
      })
    enabled;
    devShell.contents = lib.mapAttrsToList (n: o: pkgs.writeShellScriptBin "sql-tap-${n}" ''exec ${cfg.package}/bin/sql-tap ${lib.escapeShellArg o.grpc} "$@"'') enabled;
  };
}
