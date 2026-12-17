{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (import ./_helpers.nix lib) dirs0755 ifThen opt ro;
  inherit (lib) attrValues concatMap concatStringsSep escapeShellArgs filter getExe hasInfix mapAttrs' mkIf nameValuePair optional optionalAttrs unique;
  cfg = config.services.victorialogs;
  httpAddress = "${cfg.host}:${toString cfg.portHttp}";
  logsDomain = "logs.${config.project.domainSuffix}";
  vectorDataDir = "${config.dir.data}/victorialogs/vector";
  isGlob = s: hasInfix "*" s || hasInfix "?" s || hasInfix "[" s;
  fileInputDirs = unique (filter (d: !isGlob d) (concatMap (i: map builtins.dirOf i.include) (attrValues cfg.fileInputs)));
  args = ["-storageDataPath=${cfg.dataDir}" "-httpListenAddr=${httpAddress}"] ++ optional cfg.syslogUdp.enable "-syslog.listenAddr.udp=${cfg.syslogUdpHost}:${toString cfg.syslogUdpPort}" ++ cfg.extraArgs;

  vectorConf = (pkgs.formats.json {}).generate "victorialogs-vector.json" {
    data_dir = vectorDataDir;
    sources = mapAttrs' (n: i:
      nameValuePair "src_${n}" {
        type = "file";
        inherit (i) include;
        read_from = "beginning";
        max_line_bytes = i.maxLineBytes;
        glob_minimum_cooldown_ms = 1000;
        acknowledgements.enabled = true;
      })
    cfg.fileInputs;
    transforms = mapAttrs' (n: i:
      nameValuePair "xform_${n}" {
        type = "remap";
        inputs = ["src_${n}"];
        source = ifThen (i.format == "jsonl") ". = parse_json!(.message)" ''._msg = .message; .service = "${n}"'';
      })
    cfg.fileInputs;
    sinks = mapAttrs' (n: i:
      nameValuePair "vl_${n}" {
        type = "http";
        inputs = ["xform_${n}"];
        uri = "http://${httpAddress}/insert/jsonline?_stream_fields=${concatStringsSep "," i.streamFields}&_msg_field=_msg&_time_field=_time";
        encoding.codec = "json";
        framing.method = "newline_delimited";
        compression = "gzip";
        batch.timeout_secs = 1;
        healthcheck.enabled = false;
        buffer = {
          type = "disk";
          max_size = 268435488;
          when_full = "block";
        };
      })
    cfg.fileInputs;
  };
in {
  options.services.victorialogs = with lib.types; {
    enable = lib.mkEnableOption "VictoriaLogs";
    package = opt package pkgs.victorialogs;
    vectorPackage = opt package pkgs.vector;
    host = opt str config.project.address;
    portHttp = opt port config.ports.victorialogsHttp;
    dataDir = opt str "${config.dir.data}/victorialogs/data";
    logDir = opt str "${config.dir.data}/victorialogs/logs";
    stdoutLogFile = opt str "${cfg.logDir}/stdout.log";
    stderrLogFile = opt str "${cfg.logDir}/stderr.log";
    syslogUdp = {
      enable = opt bool true;
      host = opt str config.project.address;
      port = opt port config.ports.victorialogsSyslogUdp;
    };
    syslogUdpHost = ro str cfg.syslogUdp.host;
    syslogUdpPort = ro port cfg.syslogUdp.port;
    fileInputs = opt (attrsOf (submodule {
      options = {
        include = lib.mkOption {type = listOf str;};
        format = opt (enum ["jsonl" "lines"]) "jsonl";
        streamFields = opt (listOf str) ["service" "channel" "level_name"];
        maxLineBytes = opt ints.positive 1048576;
      };
    })) {};
    extraArgs = opt (listOf str) [];
    extraEnvironment = opt (listOf str) [];
  };

  config = mkIf cfg.enable {
    devShell.contents = [cfg.package];
    programs.supervisord.syslog = mkIf cfg.syslogUdp.enable {
      enable = true;
      host = cfg.syslogUdpHost;
      port = cfg.syslogUdpPort;
      excludePrograms = ["victorialogs" "victorialogs-vector"];
    };
    services.managed =
      {
        victorialogs = {
          enable = true;
          command = "${getExe cfg.package} ${escapeShellArgs args}";
          dirs = dirs0755 [cfg.dataDir cfg.logDir];
          ports = {http = cfg.portHttp;} // optionalAttrs cfg.syslogUdp.enable {syslog = cfg.syslogUdpPort;};
          readiness.http = "http://${httpAddress}/health";
          routes = [
            {
              host = logsDomain;
              port = "http";
              backendExtraConfig = "http-request redirect location /select/vmui code 302 if { path / }";
              adminLink = {
                name = "Logs";
                path = "/";
              };
            }
          ];
          runtimeEnv =
            {
              VICTORIALOGS_URL = "http://${httpAddress}";
              VICTORIALOGS_DOMAIN = logsDomain;
            }
            // optionalAttrs cfg.syslogUdp.enable {
              SYSLOG_HOST = cfg.syslogUdpHost;
              SYSLOG_PORT_UDP = toString cfg.syslogUdpPort;
            };
          supervisord = {
            environment = cfg.extraEnvironment;
            stdout_logfile = cfg.stdoutLogFile;
            stderr_logfile = cfg.stderrLogFile;
          };
        };
      }
      // optionalAttrs (cfg.fileInputs != {}) {
        victorialogs-vector = {
          enable = true;
          command = "${getExe cfg.vectorPackage} --config ${vectorConf}";
          dependsOn = ["victorialogs"];
          dirs = dirs0755 ([vectorDataDir] ++ fileInputDirs);
        };
      };
  };
}
