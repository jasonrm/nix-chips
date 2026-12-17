{
  lib,
  pkgs,
  config,
  ...
}:
with lib; let
  cfg = config.programs.supervisord;

  inherit (builtins) concatStringsSep;

  syslogLogFile = "syslog @udp:${cfg.syslog.host}:${toString cfg.syslog.port}";
  appendSyslogLogFile = logFile:
    if isList logFile
    then logFile ++ [syslogLogFile]
    else [logFile syslogLogFile];

  formatEnvEntry = programName: key: value: let
    hasNewline = s: hasInfix "\n" s || hasInfix "\r" s;
    needsQuotes = s:
      s
      == ""
      || hasInfix "," s
      || hasInfix "=" s
      || hasInfix " " s
      || hasInfix "\t" s;
  in
    if hasNewline key || hasInfix "=" key || hasInfix "," key || hasInfix " " key || hasInfix "\t" key
    then throw "programs.supervisord.programs.${programName}.environment: invalid environment variable name ${builtins.toJSON key}"
    else if hasNewline value
    then throw "programs.supervisord.programs.${programName}.environment.${key}: newlines are not allowed in supervisord environment values"
    else if hasInfix "\"" value
    then throw "programs.supervisord.programs.${programName}.environment.${key}: double quotes are not supported by supervisord-go environment parsing; use envFiles instead"
    else if needsQuotes value
    then "${key}=\"${value}\""
    else "${key}=${value}";

  wrapProgramAttrs = name: attrs: let
    shouldForwardToSyslog = cfg.syslog.enable && !(elem name cfg.syslog.excludePrograms);
    programAttrs =
      attrs
      // optionalAttrs shouldForwardToSyslog {
        stdout_logfile = appendSyslogLogFile attrs.stdout_logfile;
        stderr_logfile = appendSyslogLogFile attrs.stderr_logfile;
        syslog_facility = cfg.syslog.facility;
        syslog_stdout_priority = cfg.syslog.stdoutPriority;
        syslog_stderr_priority = cfg.syslog.stderrPriority;
      };
    envList =
      if isAttrs programAttrs.environment
      then mapAttrsToList (formatEnvEntry name) programAttrs.environment
      else programAttrs.environment;
    commandStr =
      if isList programAttrs.command
      then escapeShellArgs programAttrs.command
      else programAttrs.command;
  in
    programAttrs
    // {
      command = commandStr;
      environment = cfg.programEnvironment ++ envList;
    };

  programEntry = name: attrs: let
    programAttrs = wrapProgramAttrs name attrs;
  in ''
    [program:${name}]
    ${generators.toKeyValue {} (mapAttrs prepProgramAttrs (filterAttrs programAttrFilter programAttrs))}
  '';

  programAttrFilter = n: v:
    if elem n ["readiness" "restartPolicy"]
    then false
    else if v == null
    then false
    else if v == ""
    then false
    else if v == {}
    then false
    else if v == []
    then false
    else true;

  prepProgramAttrs = name: value:
    if isList value
    then concatStringsSep "," (map toString value)
    else value;

  programEntries = attrsets.mapAttrsToList programEntry cfg.programs;

  groupEntry = name: members: let
    unknown = filter (m: !(cfg.programs ? ${m})) members;
  in
    if unknown != []
    then throw "programs.supervisord.groups.${name} references unknown programs: ${concatStringsSep ", " unknown}"
    else ''
      [group:${name}]
      programs=${concatStringsSep "," members}

    '';
  groupEntries = attrsets.mapAttrsToList groupEntry cfg.groups;

  serverUrl = "http://${config.project.address}:${toString cfg.port}";
  configuration = pkgs.writeText "supervisord.ini" ''
    [inet_http_server]
    port=${config.project.address}:${toString cfg.port}

    [supervisorctl]
    serverurl=${serverUrl}

    ${(concatStringsSep "" programEntries)}
    ${(concatStringsSep "" groupEntries)}
  '';

  programOption = with types;
    {name, ...}: {
      options = {
        autostart = mkOption {
          type = bool;
          default = true;
          description = "Should the supervised command run on supervisord start? Defaults to true.";
        };
        autorestart = mkOption {
          type = either bool (enum ["unexpected"]);
          default = true;
        };
        user = mkOption {
          type = nullOr str;
          default = null;
        };
        group = mkOption {
          type = nullOr str;
          default = null;
        };
        stopsignal = mkOption {
          type = nullOr str;
          default = null;
        };
        command = mkOption {
          type = oneOf [
            path
            str
            (listOf str)
          ];
          description = "Command to supervise. It can be given as full path to executable or can be calculated via PATH variable. Command line parameters also should be supplied in this string.";
        };
        stdout_logfile = mkOption {
          type = oneOf [
            path
            str
            (listOf (oneOf [path str]))
          ];
          default = "/dev/stdout";
        };
        stderr_logfile = mkOption {
          type = oneOf [
            path
            str
            (listOf (oneOf [path str]))
          ];
          default = "/dev/stderr";
        };
        stopasgroup = mkOption {
          type = bool;
          default = true;
        };
        killasgroup = mkOption {
          type = bool;
          default = true;
        };
        startsecs = mkOption {
          type = nullOr int;
          default = null;
        };
        stopwaitsecs = mkOption {
          type = nullOr int;
          default = null;
        };
        killwaitsecs = mkOption {
          type = nullOr int;
          default = null;
        };
        directory = mkOption {
          type = nullOr str;
          default =
            if config.dir.project != null && config.dir.project != "/dev/null"
            then config.dir.data + "/${name}/run"
            else "%(ENV_SUPERVISORD_CWD)s";
        };
        environment = mkOption {
          type = either (listOf str) (attrsOf str);
          default = [];
        };
        envFiles = mkOption {
          type = nullOr (
            listOf (oneOf [
              path
              str
            ])
          );
          default = [];
        };
        depends_on = mkOption {
          type = listOf str;
          default = [];
        };
        readiness = mkOption {
          type = nullOr (submodule {
            options = {
              tcp = mkOption {
                type = nullOr str;
                default = null;
              };
              http = mkOption {
                type = nullOr str;
                default = null;
              };
              cmd = mkOption {
                type = nullOr str;
                default = null;
              };
              timeout = mkOption {
                type = str;
                default = "120s";
              };
            };
          });
          default = null;
        };
        restartPolicy = mkOption {
          type = nullOr (submodule {
            options = {
              maxRestarts = mkOption {
                type = ints.positive;
                default = 3;
              };
              windowSeconds = mkOption {
                type = ints.positive;
                default = 60;
              };
              pauseSeconds = mkOption {
                type = ints.unsigned;
                default = 5;
              };
            };
          });
          default = null;
        };
        restartpause = mkOption {
          type = nullOr int;
          default = null;
          description = "Wait (at least) this amount of seconds after stopping supervised program before starting it again.";
        };
        restart_when_binary_changed = mkOption {
          type = bool;
          default = false;
          description = "Boolean value (false or true) to control if the supervised command should be restarted when its executable binary changes. Defaults to false.";
        };
        restart_cmd_when_binary_changed = mkOption {
          type = nullOr str;
          default = null;
          description = "The command to restart the program if the program binary itself is changed.";
        };
        restart_signal_when_binary_changed = mkOption {
          type = nullOr str;
          default = null;
          description = "The signal sent to the program for restarting if the program binary is changed.";
        };
        restart_directory_monitor = mkOption {
          type = nullOr str;
          default = null;
          description = "Path to be monitored for restarting purpose.";
        };
        restart_file_pattern = mkOption {
          type = nullOr str;
          default = null;
          description = "If a file changes under restart_directory_monitor and filename matches this pattern, the supervised command will be restarted.";
        };
        restart_cmd_when_file_changed = mkOption {
          type = nullOr str;
          default = null;
          description = "The command to restart the program if any monitored files under restart_directory_monitor with pattern restart_file_pattern are changed.";
        };
        restart_signal_when_file_changed = mkOption {
          type = nullOr str;
          default = null;
          description = "The signal will be sent to the proram, such as Nginx, for restarting if any monitored files under restart_directory_monitor with pattern restart_file_pattern are changed.";
        };
      };
    };

  programRunDirectories = filter (v: v != null && v != "%(ENV_SUPERVISORD_CWD)s") (
    attrsets.mapAttrsToList (
      name: programOption: programOption.directory
    )
    cfg.programs
  );

  supervisord-debug = pkgs.writeShellScriptBin "supervisord-debug" ''
    cat ${configuration}
  '';

  supervisord = pkgs.writeShellScriptBin "supervisord" ''
    ${optionalString (programRunDirectories != []) "${pkgs.coreutils}/bin/mkdir -p ${concatStringsSep " " (map escapeShellArg programRunDirectories)}"}
    export SUPERVISORD_CWD="$(${pkgs.git}/bin/git rev-parse --show-toplevel 2>/dev/null || echo "$PWD")"
    if [ "''${1-}" = "ctl" ]; then
      shift
      exec ${pkgs.supervisord-go}/bin/supervisord ctl -s ${escapeShellArg serverUrl} "$@"
    fi
    exec ${pkgs.supervisord-go}/bin/supervisord --configuration=${configuration} "$@"
  '';
in {
  imports = [
    # paths to other modules
  ];

  options = with types; {
    programs.supervisord = {
      enable = mkEnableOption "use supervisord";
      user = mkOption {
        type = nullOr str;
        default = "http";
      };
      group = mkOption {
        type = nullOr str;
        default = "http";
      };
      port = mkOption {
        type = int;
        default = config.ports.supervisord;
      };
      programs = mkOption {
        default = {};
        type = attrsOf (submodule programOption);
      };
      serviceMetadata = mkOption {
        type = attrsOf (submodule {
          options = {
            bin = mkOption {
              type = nullOr str;
              default = null;
            };
            endpoint = mkOption {
              type = nullOr str;
              default = null;
            };
            ports = mkOption {
              type = attrsOf types.port;
              default = {};
            };
            urls = mkOption {
              type = listOf str;
              default = [];
            };
          };
        });
        default = {};
        description = "Structured runtime service metadata serialized to CHIPS_SERVICES_CONFIG.";
      };
      groups = mkOption {
        default = {};
        type = attrsOf (listOf str);
        description = ''
          Named groups of supervised programs, emitted as [group:<name>]
          sections. Programs stay addressable by their plain names; groups
          additionally enable group operations (XML-RPC
          start/stopProcessGroup) and grouping in the web UI and
          GET /program/list.
        '';
      };
      programEnvironment = mkOption {
        type = listOf str;
        default = [];
        description = "Environment entries added to every supervised program.";
      };
      syslog = {
        enable = mkOption {
          type = bool;
          default = false;
          description = "Mirror supervised program stdout and stderr to a UDP syslog endpoint.";
        };
        host = mkOption {
          type = str;
          default = config.project.address;
          description = "UDP syslog host used when supervisord syslog forwarding is enabled.";
        };
        port = mkOption {
          type = int;
          default = 514;
          description = "UDP syslog port used when supervisord syslog forwarding is enabled.";
        };
        excludePrograms = mkOption {
          type = listOf str;
          default = [];
          description = "Supervisord program names excluded from UDP syslog forwarding.";
        };
        facility = mkOption {
          type = str;
          default = "local7";
          description = "Syslog facility for forwarded supervised program logs.";
        };
        stdoutPriority = mkOption {
          type = str;
          default = "info";
          description = "Syslog priority for forwarded stdout logs.";
        };
        stderrPriority = mkOption {
          type = str;
          default = "err";
          description = "Syslog priority for forwarded stderr logs.";
        };
      };

      output = mkOption {
        type = package;
        readOnly = true;
      };
    };
  };

  config = mkIf cfg.enable {
    programs.supervisord.programs =
      mapAttrs (
        name: service: let
          beforeServices = filter isString (
            mapAttrsToList (
              beforeName: service:
                if (any (v: v == "${name}.service") service.before)
                then beforeName
                else null
            )
            config.systemd.services
          );
          afterServices = filter (v: hasAttrByPath [v] config.programs.supervisord.programs) (
            map (removeSuffix ".service") service.after
          );
          baseEnvFile = pkgs.writeText "${name}.env" (
            concatStringsSep "\n" (mapAttrsToList (name: value: "${name}=${value}") service.environment)
          );
          additionalEnv = (
            optionals (hasAttrByPath ["serviceConfig" "EnvironmentFile"] service) (
              map toString (
                if service.serviceConfig.EnvironmentFile == null
                then []
                else if isList service.serviceConfig.EnvironmentFile
                then service.serviceConfig.EnvironmentFile
                else [service.serviceConfig.EnvironmentFile]
              )
            )
          );
        in
          filterAttrs (n: v: v != {}) {
            autostart = mkDefault (service.wantedBy != []);
            command = mkDefault "${service.serviceConfig.ExecStart}";
            depends_on = mkDefault (beforeServices ++ afterServices);
            envFiles = [baseEnvFile] ++ additionalEnv;
          }
          // (optionalAttrs (hasAttrByPath ["serviceConfig" "WorkingDirectory"] service) {
            directory = "${service.serviceConfig.WorkingDirectory}";
          })
          // (optionalAttrs (hasAttrByPath ["serviceConfig" "Type"] service) {
            autorestart =
              if service.serviceConfig.Type == "oneshot"
              then false
              else true;
          })
      )
      config.systemd.services;

    devShell = {
      contents = [
        supervisord
        supervisord-debug
      ];
    };

    programs.taskfile = {
      enable = mkDefault true;
      config.tasks.dev = {
        desc = mkDefault "Run Development Services";
        cmds = mkDefault ["${supervisord}/bin/supervisord"];
      };
    };

    programs.supervisord.output = supervisord;

    services.traefik = {
      routers = {
        supervisord = {
          service = "supervisord";
          rule = "Host(`supervisord.${config.project.domainSuffix}`)";
        };
      };
      services = {
        supervisord = {
          loadBalancer.servers = [{url = serverUrl;}];
        };
      };
    };

    services.haproxy.virtualHosts.supervisord = {
      host = "supervisord.${config.project.domainSuffix}";
      backend = "supervisord";
    };
    services.haproxy.backends.supervisord.servers = [
      {
        name = "supervisord";
        address = "${config.project.address}:${toString cfg.port}";
      }
    ];
  };
}
