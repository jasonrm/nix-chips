{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit
    (lib)
    concatMapStringsSep
    concatStringsSep
    getExe
    mapAttrsToList
    mkEnableOption
    mkIf
    mkOption
    mkPackageOption
    optional
    optionalString
    types
    ;

  cfg = config.services.elasticmq;

  renderQueue = name: q: ''
    "${name}" {
      fifo = ${lib.boolToString q.fifo}
      ${optionalString q.fifo "contentBasedDeduplication = ${lib.boolToString q.contentBasedDeduplication}"}
      defaultVisibilityTimeout = ${toString q.defaultVisibilityTimeout} seconds
      delaySeconds = ${toString q.delaySeconds} seconds
      ${optionalString (q.deadLetterQueue != null) ''
      deadLettersQueue {
        name = "${q.deadLetterQueue.name}"
        maxReceiveCount = ${toString q.deadLetterQueue.maxReceiveCount}
      }
    ''}
    }
  '';

  generatedConfig = pkgs.writeText "elasticmq.conf" ''
    include classpath("application.conf")

    node-address {
      protocol = "http"
      host = "${cfg.bindAddress}"
      port = ${toString cfg.port}
      context-path = ""
    }

    rest-sqs {
      enabled = true
      bind-port = ${toString cfg.port}
      bind-hostname = "${cfg.bindAddress}"
      sqs-limits = strict
    }

    ${optionalString (cfg.queues != {}) ''
      queues {
        ${concatStringsSep "\n" (mapAttrsToList renderQueue cfg.queues)}
      }
    ''}
  '';

  effectiveConfigFile =
    if cfg.configFile != null
    then cfg.configFile
    else generatedConfig;

  javaToolOptions = concatStringsSep " " (
    ["-Dconfig.file=${effectiveConfigFile}"]
    ++ optional cfg.preferIPv4Stack "-Djava.net.preferIPv4Stack=true"
  );
in {
  options = {
    services.elasticmq = with types; {
      enable = mkEnableOption "Enable elasticmq.";

      package = mkPackageOption pkgs "elasticmq-server-bin" {};

      bindAddress = mkOption {
        type = str;
        default = config.project.address;
        description = "Bind address for ElasticMQ HTTP listener.";
      };

      port = mkOption {
        type = port;
        default = 9324;
        description = "Port for ElasticMQ SQS HTTP listener.";
      };

      configFile = mkOption {
        type = nullOr path;
        default = null;
        description = "Custom ElasticMQ HOCON configuration file (overrides generated queues config).";
      };

      preferIPv4Stack = mkOption {
        type = bool;
        default = true;
        description = "Whether to pass -Djava.net.preferIPv4Stack=true to the JVM.";
      };

      queues = mkOption {
        default = {};
        description = "Declarative SQS queues generated into ElasticMQ HOCON when configFile is null.";
        type = attrsOf (submodule {
          options = {
            fifo = mkOption {
              type = bool;
              default = false;
            };
            contentBasedDeduplication = mkOption {
              type = bool;
              default = false;
            };
            defaultVisibilityTimeout = mkOption {
              type = ints.unsigned;
              default = 30;
            };
            delaySeconds = mkOption {
              type = ints.unsigned;
              default = 0;
            };
            deadLetterQueue = mkOption {
              default = null;
              type = nullOr (submodule {
                options = {
                  name = mkOption {type = str;};
                  maxReceiveCount = mkOption {
                    type = ints.positive;
                    default = 3;
                  };
                };
              });
            };
          };
        });
      };
    };
  };

  config = mkIf cfg.enable {
    services.managed.elasticmq = {
      enable = true;
      command = getExe cfg.package;
      env = {
        JAVA_TOOL_OPTIONS = javaToolOptions;
      };
      ports.http = cfg.port;
      readiness.tcp = "${cfg.bindAddress}:${toString cfg.port}";
      runtimeEnv = {
        ELASTICMQ_BASE_URL = "http://${cfg.bindAddress}:${toString cfg.port}/queue/";
      };
    };
  };
}
