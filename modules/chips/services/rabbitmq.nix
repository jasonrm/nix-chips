{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (import ./_helpers.nix lib) dirs0755 ifThen opt;
  cfg = config.services.rabbitmq;
  hasStomp = lib.elem "rabbitmq_web_stomp" cfg.plugins;
  stompPort = 15674;
  stompHost = "stomp.${config.project.domainSuffix}";
  mgmtHost = "rabbitmq.${config.project.domainSuffix}";
  proxyActive = config.project.proxy != "none";
  proxyPort = ifThen (config.project.proxy == "traefik" && !config.services.traefik.enableHttps) config.ports.http config.ports.https;
  confFile = pkgs.writeText "rabbitmq.conf" (lib.generators.toKeyValue {} cfg.configItems);
  advFile = pkgs.writeText "advanced.config" cfg.config;
  pluginsFile = pkgs.writeText "enabled_plugins" "[ ${lib.concatStringsSep "," cfg.plugins} ].\n";
in {
  options.services.rabbitmq = with lib.types; {
    enable = lib.mkEnableOption "RabbitMQ server";
    package = lib.mkPackageOption pkgs "rabbitmq-server" {};
    listenAddress = opt str config.project.address;
    port = opt port 5672;
    dataDir = opt str "${config.dir.data}/rabbitmq";
    plugins = opt (listOf str) [];
    pluginDirs = opt (listOf path) [];
    managementPlugin = {
      enable = opt bool true;
      port = opt port 15672;
    };
    configItems = opt (attrsOf str) {};
    config = opt lines "";
  };

  config = lib.mkIf cfg.enable {
    services.rabbitmq = {
      configItems =
        {"listeners.tcp.1" = lib.mkDefault "${cfg.listenAddress}:${toString cfg.port}";}
        // lib.optionalAttrs cfg.managementPlugin.enable {
          "management.tcp.port" = lib.mkDefault (toString cfg.managementPlugin.port);
          "management.tcp.ip" = lib.mkDefault cfg.listenAddress;
          "management_agent.disable_metrics_collector" = lib.mkDefault "true";
          "total_memory_available_override_value" = lib.mkDefault "4GB";
        };
      plugins = lib.optional cfg.managementPlugin.enable "rabbitmq_management";
    };

    services.managed.rabbitmq = {
      enable = true;
      command = "${cfg.package}/sbin/rabbitmq-server";
      workingDirectory = cfg.dataDir;
      env =
        {
          HOME = cfg.dataDir;
          RABBITMQ_HOME = cfg.dataDir;
          RABBITMQ_MNESIA_BASE = "${cfg.dataDir}/mnesia";
          RABBITMQ_LOG_BASE = "${cfg.dataDir}/log";
          RABBITMQ_LOGS = "-";
          RABBITMQ_CONFIG_FILE = "${confFile}";
          RABBITMQ_ENABLED_PLUGINS_FILE = "${pluginsFile}";
        }
        // lib.optionalAttrs (cfg.pluginDirs != []) {RABBITMQ_PLUGINS_DIR = lib.concatStringsSep ":" cfg.pluginDirs;}
        // lib.optionalAttrs (cfg.config != "") {RABBITMQ_ADVANCED_CONFIG_FILE = "${advFile}";};
      dirs = dirs0755 [cfg.dataDir "${cfg.dataDir}/mnesia" "${cfg.dataDir}/log"];
      ports = {amqp = cfg.port;} // lib.optionalAttrs cfg.managementPlugin.enable {management = cfg.managementPlugin.port;} // lib.optionalAttrs hasStomp {stomp = stompPort;};
      readiness.tcp = "${cfg.listenAddress}:${toString cfg.port}";
      routes =
        lib.optional cfg.managementPlugin.enable {
          host = mgmtHost;
          port = "management";
          adminLink = {
            name = "RabbitMQ";
            path = "/";
          };
        }
        ++ lib.optional hasStomp {
          host = stompHost;
          port = "stomp";
        };
      runtimeEnv =
        {
          RABBITMQ_HOST = cfg.listenAddress;
          RABBITMQ_PORT = toString cfg.port;
        }
        // lib.optionalAttrs hasStomp {
          RABBITMQ_STOMP_HOST = ifThen proxyActive stompHost cfg.listenAddress;
          RABBITMQ_STOMP_PORT = toString (ifThen proxyActive proxyPort stompPort);
        }
        // lib.optionalAttrs cfg.managementPlugin.enable {
          RABBITMQ_MANAGEMENT_HOST = ifThen proxyActive mgmtHost cfg.listenAddress;
          RABBITMQ_MANAGEMENT_PORT = toString (ifThen proxyActive proxyPort cfg.managementPlugin.port);
        };
    };
    devShell.contents = [cfg.package];
  };
}
