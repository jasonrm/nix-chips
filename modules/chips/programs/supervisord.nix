{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (builtins) concatStringsSep;
  inherit
    (lib)
    attrsets
    concatLists
    concatMapStringsSep
    elem
    escapeShellArg
    escapeShellArgs
    filter
    filterAttrs
    hasInfix
    isAttrs
    isList
    mapAttrs
    mapAttrsToList
    mkDefault
    mkEnableOption
    mkIf
    mkMerge
    mkOption
    optional
    optionalAttrs
    optionalString
    optionals
    types
    ;

  cfg = config.programs.supervisord;

  hasProjectDir = config.dir.project != null && config.dir.project != "/dev/null";
  pidFileIni =
    if hasProjectDir
    then "${config.dir.data}/supervisord.pid"
    else "%(ENV_SUPERVISORD_CWD)s/.chips/supervisord.pid";
  logFileIni =
    if hasProjectDir
    then "${config.dir.log}/supervisord.log"
    else "%(ENV_SUPERVISORD_CWD)s/.chips/logs/supervisord.log";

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

  formatRawEnvEntry = programName: entry: let
    hasNewline = s: hasInfix "\n" s || hasInfix "\r" s;
  in
    if hasNewline entry
    then throw "programs.supervisord.programs.${programName}.environment: newlines are not allowed in supervisord environment values"
    else entry;

  mkDepReadinessCmds = depName: let
    dep = cfg.programs.${depName} or null;
    r =
      if dep != null
      then dep.readiness
      else null;
  in
    optionals (r != null) (
      optional (r.tcp != null) "${pkgs.wait4x}/bin/wait4x tcp ${escapeShellArg r.tcp} --timeout ${escapeShellArg r.timeout}"
      ++ optional (r.http != null) "${pkgs.wait4x}/bin/wait4x http ${escapeShellArg r.http} --timeout ${escapeShellArg r.timeout}"
      ++ optional (r.cmd != null) (let
        readyScript = pkgs.writeShellScript "supervisord-ready-${depName}" r.cmd;
      in "${pkgs.wait4x}/bin/wait4x exec ${escapeShellArg "${readyScript}"} --timeout ${escapeShellArg r.timeout}")
    );

  wrapCommandIfNeeded = name: attrs: rawCmd: let
    waitSteps = concatLists (map mkDepReadinessCmds attrs.depends_on);
    envFilesList =
      if (attrs.envFiles or null) == null
      then []
      else attrs.envFiles;
    policy = attrs.restartPolicy;
    needsWrapper = waitSteps != [] || policy != null || envFilesList != [];
    wrapper = pkgs.writeShellScript "supervisord-wrap-${name}" ''
      ${optionalString (envFilesList != [] || waitSteps != []) ''
        set -e
      ''}
      ${optionalString (envFilesList != []) ''
        ${concatMapStringsSep "\n" (f: ''
            __chips_env_file=${escapeShellArg (toString f)}
            if [[ "$__chips_env_file" != */* ]]; then
              __chips_env_file="./$__chips_env_file"
            fi
            if [ -f "$__chips_env_file" ]; then
              set -a
              source "$__chips_env_file"
              set +a
            fi
          '')
          envFilesList}
        unset __chips_env_file
      ''}
      ${optionalString (waitSteps != []) ''
        ${concatStringsSep "\n" waitSteps}
      ''}
      ${optionalString ((envFilesList != [] || waitSteps != []) && policy != null) ''
        set +e
      ''}
      ${
        if policy != null
        then ''
          set -u

          trap 'exit 143' TERM
          trap 'exit 130' INT

          exits=()

          while true; do
            ${rawCmd}
            status=$?
            now="$(${pkgs.coreutils}/bin/date +%s)"
            recent=()

            for exited_at in "''${exits[@]}"; do
              if [ $((now - exited_at)) -lt ${toString policy.windowSeconds} ]; then
                recent+=("$exited_at")
              fi
            done

            exits=("''${recent[@]}" "$now")

            if [ "''${#exits[@]}" -gt ${toString policy.maxRestarts} ]; then
              echo "${name} exited with status $status ''${#exits[@]} times within ${toString policy.windowSeconds}s; not restarting" >&2
              exit "$status"
            fi

            echo "${name} exited with status $status; restarting in ${toString policy.pauseSeconds}s" >&2
            ${pkgs.coreutils}/bin/sleep ${toString policy.pauseSeconds}
          done
        ''
        else ''
          exec ${rawCmd}
        ''
      }
    '';
  in
    if needsWrapper
    then "${wrapper}"
    else rawCmd;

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
      else map (formatRawEnvEntry name) programAttrs.environment;
    rawCommandStr =
      if isList programAttrs.command
      then escapeShellArgs programAttrs.command
      else toString programAttrs.command;
    commandStr = wrapCommandIfNeeded name programAttrs rawCommandStr;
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
    ${lib.generators.toKeyValue {} (mapAttrs prepProgramAttrs (filterAttrs programAttrFilter programAttrs))}
  '';

  programAttrFilter = n: v:
    if elem n ["readiness" "restartPolicy" "envFiles"]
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

  prepProgramAttrs = _name: value:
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
    [supervisord]
    logfile=${logFileIni}
    pidfile=${pidFileIni}

    [inet_http_server]
    port=${config.project.address}:${toString cfg.port}

    [supervisorctl]
    serverurl=${serverUrl}

    ${concatStringsSep "" programEntries}
    ${concatStringsSep "" groupEntries}
  '';

  programOption = with types;
    {
      name,
      config,
      ...
    }: {
      options = {
        autostart = mkOption {
          type = bool;
          default = true;
          description = "Should the supervised command run on supervisord start? Defaults to true.";
        };
        autorestart = mkOption {
          type = either bool (enum ["unexpected"]);
          default = config.restartPolicy == null;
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
            if hasProjectDir
            then config.dir.data + "/${name}/run"
            else "%(ENV_SUPERVISORD_CWD)s";
          defaultText = "<dir.data>/<name>/run when dir.project is set, else %(ENV_SUPERVISORD_CWD)s";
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
          description = "Optional environment files sourced before starting the program. Absent files are skipped cleanly; present files that exit non-zero abort startup.";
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

  # Note: inside programOption submodule, `config` shadows top-level `config`!
  # Fix directory default via outer `dirProjectData` binding below.
  dirData = config.dir.data;

  programOptionFixed = with types;
    {
      name,
      config,
      ...
    }: let
      base = programOption {inherit name config;};
    in {
      options =
        base.options
        // {
          directory = mkOption {
            type = nullOr str;
            default =
              if hasProjectDir
              then "${dirData}/${name}/run"
              else "%(ENV_SUPERVISORD_CWD)s";
          };
        };
    };

  programRunDirectories = filter (v: v != null && !(hasInfix "%(" v)) (
    mapAttrsToList (_name: p: p.directory) cfg.programs
  );

  supervisord-debug = pkgs.writeShellScriptBin "supervisord-debug" ''
    cat ${configuration}
  '';

  supervisord = pkgs.writeShellScriptBin "supervisord" ''
    if [ "''${1-}" = "ctl" ]; then
      shift
      exec ${cfg.pkg}/bin/supervisord ctl -s ${escapeShellArg serverUrl} "$@"
    fi

    export SUPERVISORD_CWD="$(${pkgs.git}/bin/git rev-parse --show-toplevel 2>/dev/null || ${pkgs.jujutsu}/bin/jj root 2>/dev/null || echo "$PWD")"

    ${
      if hasProjectDir
      then ''
        pid_file=${escapeShellArg "${config.dir.data}/supervisord.pid"}
        log_file=${escapeShellArg "${config.dir.log}/supervisord.log"}
      ''
      else ''
        pid_file="$SUPERVISORD_CWD/.chips/supervisord.pid"
        log_file="$SUPERVISORD_CWD/.chips/logs/supervisord.log"
      ''
    }

    ${pkgs.coreutils}/bin/mkdir -p \
      "$(${pkgs.coreutils}/bin/dirname "$pid_file")" \
      "$(${pkgs.coreutils}/bin/dirname "$log_file")" \
      ${concatStringsSep " " (map escapeShellArg programRunDirectories)}

    if [ -f "$pid_file" ]; then
      existing_pid="$(${pkgs.coreutils}/bin/cat "$pid_file" 2>/dev/null || true)"
      if [ -n "$existing_pid" ] && kill -0 "$existing_pid" 2>/dev/null; then
        echo "supervisord is already running (pid $existing_pid, pidfile $pid_file)" >&2
        exit 1
      fi
    fi

    exec ${cfg.pkg}/bin/supervisord --configuration=${configuration} "$@"
  '';
in {
  options.programs.supervisord = with types; {
    enable = mkEnableOption "use supervisord";
    pkg = mkOption {
      type = package;
      default = pkgs.supervisord-go;
      description = "Supervisord package.";
    };
    user = mkOption {
      type = nullOr str;
      default = "http";
    };
    group = mkOption {
      type = nullOr str;
      default = "http";
    };
    port = mkOption {
      type = port;
      default = config.ports.supervisord;
    };
    programs = mkOption {
      default = {};
      type = attrsOf (submodule programOptionFixed);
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
            type = attrsOf port;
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
        type = port;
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

  config = mkMerge [
    (mkIf (cfg.enable || cfg.serviceMetadata != {}) {
      devShell.env.CHIPS_SERVICES_CONFIG = builtins.toJSON cfg.serviceMetadata;
    })

    (mkIf cfg.enable {
      ports.allocations.supervisord = {
        port = cfg.port;
        host = config.project.address;
        owner = "programs.supervisord";
      };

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

      services.traefik = mkIf (config.project.proxy == "traefik") {
        routers.supervisord = {
          service = "supervisord";
          rule = "Host(`supervisord.${config.project.domainSuffix}`)";
        };
        services.supervisord = {
          loadBalancer.servers = [{url = serverUrl;}];
        };
      };

      services.haproxy = mkIf (config.project.proxy == "haproxy") {
        virtualHosts.supervisord = {
          host = "supervisord.${config.project.domainSuffix}";
          backend = "supervisord";
        };
        backends.supervisord.servers = [
          {
            name = "supervisord";
            address = "${config.project.address}:${toString cfg.port}";
          }
        ];
      };
    })
  ];
}
