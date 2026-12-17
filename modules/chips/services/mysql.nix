{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit
    (lib)
    concatMap
    concatMapStrings
    concatStringsSep
    escapeShellArg
    head
    mapAttrsToList
    mkDefault
    mkEnableOption
    mkIf
    mkMerge
    mkOption
    optional
    optionalAttrs
    optionalString
    replaceStrings
    splitString
    types
    unique
    ;

  format = pkgs.formats.ini {listsAsDuplicateKeys = true;};

  cfg = config.services.mysql;
  runDir = "${cfg.dataDir}/run";
  logDir = "${cfg.dataDir}/log";
  dataDir = "${cfg.dataDir}/data";
  socket = "${runDir}/mysqld.sock";

  configFile = format.generate "my.cnf" cfg.settings;

  mysqldSettings = cfg.settings.mysqld or {};
  extraParentDirs = unique (
    (optional (mysqldSettings ? log_bin && builtins.isString mysqldSettings.log_bin) (builtins.dirOf mysqldSettings.log_bin))
    ++ (optional (mysqldSettings ? relay_log && builtins.isString mysqldSettings.relay_log) (builtins.dirOf mysqldSettings.relay_log))
  );
  extraDirs = unique (
    optional (mysqldSettings ? innodb_log_group_home_dir && builtins.isString mysqldSettings.innodb_log_group_home_dir) mysqldSettings.innodb_log_group_home_dir
  );

  escapeIdent = s: "`${replaceStrings ["`"] ["``"] s}`";
  escapeSqlStr = s: "'${replaceStrings ["\\" "'"] ["\\\\" "\\'"] s}'";
  formatGrantTarget = target: let
    parts = splitString "." target;
    formatPart = p:
      if p == "*"
      then "*"
      else escapeIdent p;
  in
    if target == "*.*"
    then "*.*"
    else if builtins.length parts == 2
    then "${formatPart (builtins.elemAt parts 0)}.${formatPart (builtins.elemAt parts 1)}"
    else escapeIdent target;

  hosts = unique ["localhost" config.project.address cfg.host];

  ensureFile = pkgs.writeText "ensure.sql" ''
    ${concatMapStrings (database: "CREATE DATABASE IF NOT EXISTS ${escapeIdent database};\n") cfg.ensureDatabases}
    ${concatMapStrings (
        user:
          concatStringsSep "\n" (
            concatMap (
              host: let
                userAtHost = "${escapeSqlStr user.name}@${escapeSqlStr host}";
              in
                ["CREATE USER IF NOT EXISTS ${userAtHost};"]
                ++ (mapAttrsToList (
                    database: permission: "GRANT ${permission} ON ${formatGrantTarget database} TO ${userAtHost};"
                  )
                  user.ensurePermissions)
            )
            hosts
          )
          + "\n"
      )
      cfg.ensureUsers}
  '';

  mysqld = pkgs.writeShellScriptBin "mysqld" ''
    set -euo pipefail
    mkdir -p ${escapeShellArg runDir} ${escapeShellArg logDir} \
      ${concatStringsSep " " (map escapeShellArg (extraParentDirs ++ extraDirs))}

    if [ ! -d ${escapeShellArg dataDir} ]; then
      echo "Initializing MySQL database..."
      tmp_init=${escapeShellArg dataDir}".init.$$"
      trap 'rm -rf "$tmp_init"' EXIT
      rm -rf "$tmp_init"
      ${cfg.package}/bin/mysqld \
        --defaults-file=${configFile} \
        --datadir="$tmp_init" \
        --basedir=${cfg.package} \
        --initialize-insecure \
        ${optionalString (cfg.initialScript != null) "--init-file=${cfg.initialScript}"}
      mv "$tmp_init" ${escapeShellArg dataDir}
      trap - EXIT
    fi

    exec ${cfg.package}/bin/mysqld \
      --defaults-file=${configFile} \
      --datadir=${escapeShellArg dataDir} \
      --basedir=${cfg.package} \
      --init-file=${ensureFile}
  '';

  mysql = pkgs.writeShellScriptBin "mysql" ''
    exec ${cfg.clientPackage}/bin/mysql \
      --defaults-file=${configFile} \
      "$@"
  '';

  mysqldump = pkgs.writeShellScriptBin "mysqldump" ''
    exec ${cfg.clientPackage}/bin/mysqldump \
      --defaults-file=${configFile} \
      "$@"
  '';

  defaultUser =
    if cfg.ensureUsers != []
    then (head cfg.ensureUsers).name
    else null;
  defaultDb =
    if cfg.ensureDatabases != []
    then head cfg.ensureDatabases
    else null;
in {
  imports = [];

  options.services.mysql = with types; {
    enable = mkEnableOption "MySQL server";

    package = mkOption {
      type = package;
      default = pkgs.mysql84;
      description = "MySQL server package.";
    };

    clientPackage = mkOption {
      type = package;
      default = cfg.package;
      description = "MySQL client package used for mysql and mysqldump wrappers.";
    };

    enableClient = mkOption {
      type = bool;
      default = cfg.enable;
      description = "Provide mysql and mysqldump CLI wrappers in devShell even when the daemon is disabled.";
    };

    dataDir = mkOption {
      type = str;
      default = "${config.dir.data}/mysql";
      description = "Base directory for MySQL data, logs, and socket.";
    };

    host = mkOption {
      type = str;
      default = config.project.address;
      description = "Bind address for MySQL.";
    };

    port = mkOption {
      type = port;
      default = config.ports.mysql;
      description = "TCP port for MySQL.";
    };

    socket = mkOption {
      type = str;
      default = socket;
      readOnly = true;
      description = "Path to the MySQL UNIX socket.";
    };

    settings = mkOption {
      type = format.type;
      default = {};
      description = "MySQL INI configuration written to my.cnf.";
    };

    ensureDatabases = mkOption {
      type = listOf str;
      default = [];
      description = "Databases created automatically at startup.";
    };

    ensureUsers = mkOption {
      type = listOf (submodule {
        options = {
          name = mkOption {
            type = str;
            description = "MySQL username.";
          };
          ensurePermissions = mkOption {
            type = attrsOf str;
            default = {};
            description = "Map of '<db>.<table>' -> '<privileges>' grants.";
          };
        };
      });
      default = [];
      description = "Database users and grants ensured at startup.";
    };

    initialScript = mkOption {
      type = nullOr path;
      default = null;
      description = "Optional SQL file executed on initial database bootstrap.";
    };
  };

  config = mkMerge [
    (mkIf (cfg.enable || cfg.enableClient) {
      services.mysql.settings = {
        mysql = {
          socket = mkDefault socket;
          host = mkDefault cfg.host;
          port = mkDefault cfg.port;
          get_server_public_key = mkDefault 1;
        };
        mysqldump = {
          socket = mkDefault socket;
          host = mkDefault cfg.host;
          port = mkDefault cfg.port;
          get_server_public_key = mkDefault 1;
        };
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
        // optionalAttrs cfg.enable {
          MYSQL_UNIX_PORT = mkDefault socket;
        }
        // optionalAttrs (defaultUser != null) {
          MYSQL_USER = mkDefault defaultUser;
        }
        // optionalAttrs (defaultDb != null) {
          MYSQL_DATABASE = mkDefault defaultDb;
        };
    })

    (mkIf cfg.enableClient {
      devShell.contents = [
        mysql
        mysqldump
      ];
    })

    (mkIf cfg.enable {
      project.directories = {
        "${cfg.dataDir}".mode = "0755";
        "${runDir}".mode = "0755";
        "${logDir}".mode = "0755";
      };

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
