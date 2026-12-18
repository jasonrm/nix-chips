{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (import ./_helpers.nix lib) ifThen opt;
  cfg = config.services.elasticmq;
  renderQ = n: q: ''
    "${n}" {
      fifo = ${lib.boolToString q.fifo}
      ${lib.optionalString q.fifo "contentBasedDeduplication = ${lib.boolToString q.contentBasedDeduplication}"}
      defaultVisibilityTimeout = ${toString q.defaultVisibilityTimeout} seconds
      delaySeconds = ${toString q.delaySeconds} seconds
      ${lib.optionalString (q.deadLetterQueue != null) ''deadLettersQueue { name = "${q.deadLetterQueue.name}", maxReceiveCount = ${toString q.deadLetterQueue.maxReceiveCount} }''}
    }
  '';
  genConf = pkgs.writeText "elasticmq.conf" ''
    include classpath("application.conf")
    node-address { protocol = "http", host = "${cfg.bindAddress}", port = ${toString cfg.port}, context-path = "" }
    rest-sqs { enabled = true, bind-port = ${toString cfg.port}, bind-hostname = "${cfg.bindAddress}", sqs-limits = strict }
    ${lib.optionalString (cfg.queues != {}) "queues {\n${lib.concatStringsSep "\n" (lib.mapAttrsToList renderQ cfg.queues)}\n}"}
  '';
  conf = ifThen (cfg.configFile != null) cfg.configFile genConf;
in {
  options.services.elasticmq = with lib.types; {
    enable = lib.mkEnableOption "ElasticMQ";
    package = lib.mkPackageOption pkgs "elasticmq-server-bin" {};
    bindAddress = opt str config.project.address;
    port = opt port 9324;
    configFile = opt (nullOr path) null;
    preferIPv4Stack = opt bool true;
    queues = opt (attrsOf (submodule {
      options = {
        fifo = opt bool false;
        contentBasedDeduplication = opt bool false;
        defaultVisibilityTimeout = opt ints.unsigned 30;
        delaySeconds = opt ints.unsigned 0;
        deadLetterQueue =
          opt (nullOr (submodule {
            options = {
              name = lib.mkOption {type = str;};
              maxReceiveCount = opt ints.positive 3;
            };
          }))
          null;
      };
    })) {};
  };

  config = lib.mkIf cfg.enable {
    services.managed.elasticmq = {
      enable = true;
      command = lib.getExe cfg.package;
      env.JAVA_TOOL_OPTIONS = "-Dconfig.file=${conf}${lib.optionalString cfg.preferIPv4Stack " -Djava.net.preferIPv4Stack=true"}";
      ports.http = cfg.port;
      readiness.tcp = "${cfg.bindAddress}:${toString cfg.port}";
      runtimeEnv.ELASTICMQ_BASE_URL = "http://${cfg.bindAddress}:${toString cfg.port}/queue/";
    };
  };
}
