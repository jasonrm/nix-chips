{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit
    (lib)
    concatMap
    concatStringsSep
    escapeShellArgs
    filter
    getExe
    hasInfix
    listToAttrs
    mapAttrs'
    mkEnableOption
    mkIf
    mkMerge
    mkOption
    nameValuePair
    optional
    optionalAttrs
    types
    unique
    ;

  cfg = config.services.victorialogs;
  httpAddress = "${cfg.host}:${toString cfg.portHttp}";
  syslogUdpAddress = "${cfg.syslogUdpHost}:${toString cfg.syslogUdpPort}";
  logsDomain = "logs.${config.project.domainSuffix}";

  args =
    [
      "-storageDataPath=${cfg.dataDir}"
      "-httpListenAddr=${httpAddress}"
    ]
    ++ optional cfg.syslogUdp.enable "-syslog.listenAddr.udp=${syslogUdpAddress}"
    ++ cfg.extraArgs;

  envAttrs =
    {
      VICTORIALOGS_URL = "http://${httpAddress}";
      VICTORIALOGS_DOMAIN = logsDomain;
    }
    // optionalAttrs cfg.syslogUdp.enable {
      SYSLOG_HOST = cfg.syslogUdpHost;
      SYSLOG_PORT_UDP = toString cfg.syslogUdpPort;
    };

  json = pkgs.formats.json {};
  vectorDataDir = "${config.dir.data}/victorialogs/vector";
  hasFileInputs = cfg.fileInputs != {};

  vectorConfigAttrs = {
    data_dir = vectorDataDir;
    sources =
      mapAttrs' (
        name: input:
          nameValuePair "src_${name}" {
            type = "file";
            include = input.include;
            read_from = "beginning";
            max_line_bytes = input.maxLineBytes;
            glob_minimum_cooldown_ms = 1000;
            acknowledgements.enabled = true;
          }
      )
      cfg.fileInputs;
    transforms =
      mapAttrs' (
        name: input:
          nameValuePair "xform_${name}" {
            type = "remap";
            inputs = ["src_${name}"];
            source =
              if input.format == "jsonl"
              then ". = parse_json!(.message)"
              else ''._msg = .message; .service = "${name}"'';
          }
      )
      cfg.fileInputs;
    sinks =
      mapAttrs' (
        name: input:
          nameValuePair "vl_${name}" {
            type = "http";
            inputs = ["xform_${name}"];
            uri = "http://${httpAddress}/insert/jsonline?_stream_fields=${concatStringsSep "," input.streamFields}&_msg_field=_msg&_time_field=_time";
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
          }
      )
      cfg.fileInputs;
  };

  vectorConfigFile = json.generate "victorialogs-vector.json" vectorConfigAttrs;

  isGlob = s: hasInfix "*" s || hasInfix "?" s || hasInfix "[" s;
  fileInputDirs = unique (
    filter (d: !isGlob d) (
      concatMap (input: map builtins.dirOf input.include) (lib.attrValues cfg.fileInputs)
    )
  );
in {
  options = {
    services.victorialogs = {
      enable = mkEnableOption "enable VictoriaLogs";

      package = mkOption {
        type = types.package;
        default = pkgs.victorialogs;
        description = "VictoriaLogs package to run.";
      };

      vectorPackage = mkOption {
        type = types.package;
        default = pkgs.vector;
        description = "Vector package used when fileInputs is non-empty.";
      };

      host = mkOption {
        type = types.str;
        default = config.project.address;
        description = "Address for the VictoriaLogs HTTP listener.";
      };

      portHttp = mkOption {
        type = types.port;
        default = config.ports.victorialogsHttp;
        description = "Port for the VictoriaLogs HTTP listener and web UI.";
      };

      dataDir = mkOption {
        type = types.str;
        default = "${config.dir.data}/victorialogs/data";
        description = "Directory where VictoriaLogs stores indexed log data.";
      };

      logDir = mkOption {
        type = types.str;
        default = "${config.dir.data}/victorialogs/logs";
        description = "Directory where supervisord writes the VictoriaLogs process logs.";
      };

      stdoutLogFile = mkOption {
        type = types.str;
        default = "${cfg.logDir}/stdout.log";
        description = "File where supervisord writes VictoriaLogs stdout.";
      };

      stderrLogFile = mkOption {
        type = types.str;
        default = "${cfg.logDir}/stderr.log";
        description = "File where supervisord writes VictoriaLogs stderr.";
      };

      syslogUdp = {
        enable = mkOption {
          type = types.bool;
          default = true;
          description = "Enable the VictoriaLogs UDP syslog listener.";
        };

        host = mkOption {
          type = types.str;
          default = config.project.address;
          description = "Address for the VictoriaLogs UDP syslog listener.";
        };

        port = mkOption {
          type = types.port;
          default = config.ports.victorialogsSyslogUdp;
          description = "Port for the VictoriaLogs UDP syslog listener.";
        };
      };

      syslogUdpHost = mkOption {
        type = types.str;
        default = cfg.syslogUdp.host;
        readOnly = true;
        description = "Resolved address for the VictoriaLogs UDP syslog listener.";
      };

      syslogUdpPort = mkOption {
        type = types.port;
        default = cfg.syslogUdp.port;
        readOnly = true;
        description = "Resolved port for the VictoriaLogs UDP syslog listener.";
      };

      fileInputs = mkOption {
        default = {};
        description = "File log inputs tailed by a managed Vector forwarder into VictoriaLogs.";
        type = types.attrsOf (types.submodule {
          options = {
            include = mkOption {
              type = types.listOf types.str;
              description = "File paths or globs to tail.";
            };
            format = mkOption {
              type = types.enum ["jsonl" "lines"];
              default = "jsonl";
              description = "Input line format.";
            };
            streamFields = mkOption {
              type = types.listOf types.str;
              default = ["service" "channel" "level_name"];
              description = "Fields promoted to VictoriaLogs stream labels.";
            };
            maxLineBytes = mkOption {
              type = types.ints.positive;
              default = 1048576;
              description = "Maximum log line length in bytes.";
            };
          };
        });
      };

      extraArgs = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "Additional command-line arguments passed to victoria-logs.";
      };

      extraEnvironment = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "Additional environment entries for the VictoriaLogs process.";
      };
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      devShell.contents = [cfg.package];

      programs.supervisord.syslog = mkIf cfg.syslogUdp.enable {
        enable = true;
        host = cfg.syslogUdpHost;
        port = cfg.syslogUdpPort;
        excludePrograms = ["victorialogs" "victorialogs-vector"];
      };

      services.managed.victorialogs = {
        enable = true;
        command = "${getExe cfg.package} ${escapeShellArgs args}";
        dirs = {
          ${cfg.dataDir}.mode = "0755";
          ${cfg.logDir}.mode = "0755";
        };
        ports =
          {
            http = cfg.portHttp;
          }
          // optionalAttrs cfg.syslogUdp.enable {
            syslog = cfg.syslogUdpPort;
          };
        readiness.http = "http://${httpAddress}/health";
        routes = [
          {
            host = logsDomain;
            port = "http";
            backendExtraConfig = ''
              http-request redirect location /select/vmui code 302 if { path / }
            '';
            adminLink = {
              name = "Logs";
              path = "/";
            };
          }
        ];
        runtimeEnv = envAttrs;
        supervisord = {
          environment = cfg.extraEnvironment;
          stdout_logfile = cfg.stdoutLogFile;
          stderr_logfile = cfg.stderrLogFile;
        };
      };
    }

    (mkIf hasFileInputs {
      services.managed.victorialogs-vector = {
        enable = true;
        command = "${getExe cfg.vectorPackage} --config ${vectorConfigFile}";
        dependsOn = ["victorialogs"];
        dirs =
          {
            ${vectorDataDir}.mode = "0755";
          }
          // listToAttrs (map (d: nameValuePair d {mode = "0755";}) fileInputDirs);
      };
    })
  ]);
}
