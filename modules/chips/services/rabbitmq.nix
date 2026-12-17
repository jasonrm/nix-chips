{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit
    (lib)
    concatStringsSep
    elem
    generators
    mkDefault
    mkEnableOption
    mkIf
    mkOption
    mkPackageOption
    optional
    optionalAttrs
    types
    ;

  cfg = config.services.rabbitmq;
  hasStomp = elem "rabbitmq_web_stomp" cfg.plugins;
  stompPort = 15674;
  domain = config.project.domainSuffix;
  stompHost = "stomp.${domain}";
  mgmtHost = "rabbitmq.${domain}";
  proxyActive = config.project.proxy != "none";
  proxyPort =
    if config.project.proxy == "traefik" && !config.services.traefik.enableHttps
    then config.ports.http
    else config.ports.https;

  configFileContent = generators.toKeyValue {} cfg.configItems;
  configFile = pkgs.writeText "rabbitmq.conf" configFileContent;
  advancedConfigFile = pkgs.writeText "advanced.config" cfg.config;
  enabledPluginsFile = pkgs.writeText "enabled_plugins" "[ ${concatStringsSep "," cfg.plugins} ].\n";

  rabbitmqExec = pkgs.writeShellScriptBin "rabbitmq-exec" ''
    set -euo pipefail
    export HOME=${lib.escapeShellArg cfg.dataDir}
    export RABBITMQ_HOME=${lib.escapeShellArg cfg.dataDir}
    export RABBITMQ_MNESIA_BASE=${lib.escapeShellArg "${cfg.dataDir}/mnesia"}
    export RABBITMQ_LOG_BASE=${lib.escapeShellArg "${cfg.dataDir}/log"}
    export RABBITMQ_LOGS="-"
    export RABBITMQ_CONFIG_FILE=${configFile}
    export RABBITMQ_ENABLED_PLUGINS_FILE=${enabledPluginsFile}
    ${lib.optionalString (cfg.pluginDirs != []) "export RABBITMQ_PLUGINS_DIR=${lib.escapeShellArg (concatStringsSep ":" cfg.pluginDirs)}"}
    ${lib.optionalString (cfg.config != "") "export RABBITMQ_ADVANCED_CONFIG_FILE=${advancedConfigFile}"}
    mkdir -p "$RABBITMQ_MNESIA_BASE" "$RABBITMQ_LOG_BASE"
    exec ${cfg.package}/sbin/rabbitmq-server
  '';
in {
  imports = [];

  options.services.rabbitmq = with types; {
    enable = mkEnableOption "RabbitMQ server";

    package = mkPackageOption pkgs "rabbitmq-server" {};

    listenAddress = mkOption {
      type = str;
      default = config.project.address;
      description = "IP address RabbitMQ binds to for AMQP connections.";
    };

    port = mkOption {
      type = port;
      default = 5672;
      description = "Port RabbitMQ listens on for AMQP connections.";
    };

    dataDir = mkOption {
      type = str;
      default = "${config.dir.data}/rabbitmq";
      description = "Data directory for RabbitMQ.";
    };

    plugins = mkOption {
      type = listOf str;
      default = [];
      description = "RabbitMQ plugin names to enable.";
    };

    pluginDirs = mkOption {
      type = listOf path;
      default = [];
      description = "Directories containing external RabbitMQ plugins.";
    };

    managementPlugin = {
      enable = mkOption {
        type = bool;
        default = true;
        description = "Enable the RabbitMQ management plugin.";
      };
      port = mkOption {
        type = port;
        default = 15672;
        description = "Port for the RabbitMQ management UI/API.";
      };
    };

    configItems = mkOption {
      type = attrsOf str;
      default = {};
      description = "Key-value configuration written to rabbitmq.conf.";
    };

    config = mkOption {
      type = lines;
      default = "";
      description = "Verbatim Erlang-syntax advanced.config contents.";
    };
  };

  config = mkIf cfg.enable {
    services.rabbitmq = {
      configItems =
        {
          "listeners.tcp.1" = mkDefault "${cfg.listenAddress}:${toString cfg.port}";
        }
        // optionalAttrs cfg.managementPlugin.enable {
          "management.tcp.port" = mkDefault (toString cfg.managementPlugin.port);
          "management.tcp.ip" = mkDefault cfg.listenAddress;
          "management_agent.disable_metrics_collector" = mkDefault "true";
          "total_memory_available_override_value" = mkDefault "4GB";
        };
      plugins = optional cfg.managementPlugin.enable "rabbitmq_management";
    };

    services.managed.rabbitmq = {
      enable = true;
      command = "${rabbitmqExec}/bin/rabbitmq-exec";
      workingDirectory = cfg.dataDir;
      dirs = {
        ${cfg.dataDir}.mode = "0755";
        "${cfg.dataDir}/mnesia".mode = "0755";
        "${cfg.dataDir}/log".mode = "0755";
      };
      ports =
        {
          amqp = cfg.port;
        }
        // optionalAttrs cfg.managementPlugin.enable {
          management = cfg.managementPlugin.port;
        }
        // optionalAttrs hasStomp {
          stomp = stompPort;
        };
      readiness.tcp = "${cfg.listenAddress}:${toString cfg.port}";
      routes =
        (optional cfg.managementPlugin.enable {
          host = mgmtHost;
          port = "management";
          adminLink = {
            name = "RabbitMQ";
            path = "/";
          };
        })
        ++ (optional hasStomp {
          host = stompHost;
          port = "stomp";
        });
      runtimeEnv =
        {
          RABBITMQ_HOST = cfg.listenAddress;
          RABBITMQ_PORT = toString cfg.port;
        }
        // optionalAttrs hasStomp {
          RABBITMQ_STOMP_HOST =
            if proxyActive
            then stompHost
            else cfg.listenAddress;
          RABBITMQ_STOMP_PORT = toString (
            if proxyActive
            then proxyPort
            else stompPort
          );
        }
        // optionalAttrs cfg.managementPlugin.enable {
          RABBITMQ_MANAGEMENT_HOST =
            if proxyActive
            then mgmtHost
            else cfg.listenAddress;
          RABBITMQ_MANAGEMENT_PORT = toString (
            if proxyActive
            then proxyPort
            else cfg.managementPlugin.port
          );
        };
    };

    devShell.contents = [cfg.package];
  };
}
