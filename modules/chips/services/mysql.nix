{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (import ./_helpers.nix lib) dirs0755 ifThen opt ro;
  inherit (lib) concatMap concatMapStrings concatStringsSep escapeShellArg head mapAttrsToList mkDefault mkIf mkMerge optional optionalAttrs optionalString replaceStrings splitString unique;
  format = pkgs.formats.ini {listsAsDuplicateKeys = true;};
  cfg = config.services.mysql;
  runDir = "${cfg.dataDir}/run";
  logDir = "${cfg.dataDir}/log";
  dataDir = "${cfg.dataDir}/data";
  socket = "${runDir}/mysqld.sock";
  conf = format.generate "my.cnf" cfg.settings;

  ms = cfg.settings.mysqld or {};
  optDir = k: fn: optional (ms ? ${k} && builtins.isString ms.${k}) (fn ms.${k});
  extraDirs = unique (optDir "log_bin" builtins.dirOf ++ optDir "relay_log" builtins.dirOf ++ optDir "innodb_log_group_home_dir" (x: x));
  escId = s: "`${replaceStrings ["`"] ["``"] s}`";
  escSql = s: "'${replaceStrings ["\\" "'"] ["\\\\" "\\'"] s}'";
  fmtTarget = t: let
    p = splitString "." t;
    f = x: ifThen (x == "*") "*" (escId x);
  in
    ifThen (t == "*.*") "*.*" (ifThen (builtins.length p == 2) "${f (builtins.elemAt p 0)}.${f (builtins.elemAt p 1)}" (escId t));
  hosts = unique ["localhost" config.project.address cfg.host];

  ensureFile = pkgs.writeText "ensure.sql" ''
    ${concatMapStrings (db: "CREATE DATABASE IF NOT EXISTS ${escId db};\n") cfg.ensureDatabases}
    ${concatMapStrings (u: concatStringsSep "\n" (concatMap (h: let uh = "${escSql u.name}@${escSql h}"; in ["CREATE USER IF NOT EXISTS ${uh};"] ++ mapAttrsToList (db: p: "GRANT ${p} ON ${fmtTarget db} TO ${uh};") u.ensurePermissions) hosts) + "\n") cfg.ensureUsers}
  '';

  mysqld = pkgs.writeShellScriptBin "mysqld" ''
    set -euo pipefail
    mkdir -p ${escapeShellArg runDir} ${escapeShellArg logDir} ${concatStringsSep " " (map escapeShellArg extraDirs)}
    if [ ! -d ${escapeShellArg dataDir} ]; then
      tmp=${escapeShellArg dataDir}".init.$$"; trap 'rm -rf "$tmp"' EXIT; rm -rf "$tmp"
      ${cfg.package}/bin/mysqld --defaults-file=${conf} --datadir="$tmp" --basedir=${cfg.package} --initialize-insecure ${optionalString (cfg.initialScript != null) "--init-file=${cfg.initialScript}"}
      mv "$tmp" ${escapeShellArg dataDir}; trap - EXIT
    fi
    exec ${cfg.package}/bin/mysqld --defaults-file=${conf} --datadir=${escapeShellArg dataDir} --basedir=${cfg.package} --init-file=${ensureFile}
  '';
  mkClient = n: pkgs.writeShellScriptBin n ''exec ${cfg.clientPackage}/bin/${n} --defaults-file=${conf} "$@"'';
  clientDefaults = {
    socket = mkDefault socket;
    host = mkDefault cfg.host;
    port = mkDefault cfg.port;
    get_server_public_key = mkDefault 1;
  };
in {
  options.services.mysql = with lib.types; {
    enable = lib.mkEnableOption "MySQL server";
    package = opt package pkgs.mysql84;
    clientPackage = opt package cfg.package;
    enableClient = opt bool cfg.enable;
    dataDir = opt str "${config.dir.data}/mysql";
    host = opt str config.project.address;
    port = opt port config.ports.mysql;
    socket = ro str socket;
    settings = opt format.type {};
    ensureDatabases = opt (listOf str) [];
    ensureUsers = opt (listOf (submodule {
      options = {
        name = lib.mkOption {type = str;};
        ensurePermissions = opt (attrsOf str) {};
      };
    })) [];
    initialScript = opt (nullOr path) null;
  };

  config = mkMerge [
    (mkIf (cfg.enable || cfg.enableClient) {
      services.mysql.settings = {
        mysql = clientDefaults;
        mysqldump = clientDefaults;
        mysqld = {
          bind-address = mkDefault cfg.host;
          port = mkDefault cfg.port;
          tls_version = mkDefault "";
          mysqlx = mkDefault 0;
          skip_name_resolve = mkDefault 1;
          socket = mkDefault socket;
          log_bin = mkDefault "${logDir}/binlog";
          relay_log = mkDefault "${logDir}/relaylog";
          innodb_log_group_home_dir = mkDefault logDir;
        };
      };
      devShell.env =
        {
          MYSQL_HOST = mkDefault cfg.host;
          MYSQL_PORT = mkDefault (toString cfg.port);
        }
        // optionalAttrs cfg.enable {MYSQL_UNIX_PORT = mkDefault socket;}
        // optionalAttrs (cfg.ensureUsers != []) {MYSQL_USER = mkDefault (head cfg.ensureUsers).name;}
        // optionalAttrs (cfg.ensureDatabases != []) {MYSQL_DATABASE = mkDefault (head cfg.ensureDatabases);};
    })
    (mkIf cfg.enableClient {devShell.contents = [(mkClient "mysql") (mkClient "mysqldump")];})
    (mkIf cfg.enable {
      project.directories = dirs0755 [cfg.dataDir runDir logDir];
      ports.allocations.mysql = {
        port = cfg.port;
        host = cfg.host;
        owner = "services.mysql";
      };
      programs.supervisord.programs.mysql = {
        stopwaitsecs = 60;
        startsecs = 5;
        readiness.tcp = "${cfg.host}:${toString cfg.port}";
        command = "${mysqld}/bin/mysqld";
      };
      devShell.contents = [mysqld];
    })
  ];
}
