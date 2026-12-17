{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (lib) concatLists concatMapStringsSep concatStringsSep elem escapeShellArg escapeShellArgs filter filterAttrs genAttrs hasInfix isAttrs isList mapAttrs mapAttrsToList mkDefault mkEnableOption mkIf mkMerge mkOption optional optionalAttrs optionalString optionals types;
  outerCfg = config;
  cfg = config.programs.supervisord;
  hasProjectDir = config.dir.project != null && config.dir.project != "/dev/null";
  mkOpt = type: default: mkOption {inherit type default;};
  syslogTarget = "syslog @udp:${cfg.syslog.host}:${toString cfg.syslog.port}";
  hasNl = s: hasInfix "\n" s || hasInfix "\r" s;

  fmtEnv = prog: k: v:
    if hasNl k || builtins.any (c: hasInfix c k) ["=" "," " " "\t"]
    then throw "programs.supervisord.programs.${prog}.environment: invalid key ${builtins.toJSON k}"
    else if hasNl v
    then throw "programs.supervisord.programs.${prog}.environment.${k}: newlines not allowed"
    else if hasInfix "\"" v
    then throw "programs.supervisord.programs.${prog}.environment.${k}: double quotes unsupported; use envFiles"
    else if v == "" || builtins.any (c: hasInfix c v) ["," "=" " " "\t"]
    then "${k}=\"${v}\""
    else "${k}=${v}";

  depWaits = dep: let
    r = (cfg.programs.${dep} or {}).readiness or null;
  in
    optionals (r != null) (
      optional (r.tcp != null) "${pkgs.wait4x}/bin/wait4x tcp ${escapeShellArg r.tcp} --timeout ${escapeShellArg r.timeout}"
      ++ optional (r.http != null) "${pkgs.wait4x}/bin/wait4x http ${escapeShellArg r.http} --timeout ${escapeShellArg r.timeout}"
      ++ optional (r.cmd != null) "${pkgs.wait4x}/bin/wait4x exec ${escapeShellArg "${pkgs.writeShellScript "supervisord-ready-${dep}" r.cmd}"} --timeout ${escapeShellArg r.timeout}"
    );

  wrapCmd = name: attrs: rawCmd: let
    waits = concatLists (map depWaits attrs.depends_on);
    envFiles =
      if (attrs.envFiles or null) == null
      then []
      else attrs.envFiles;
    p = attrs.restartPolicy;
    wrapper = pkgs.writeShellScript "supervisord-wrap-${name}" ''
      ${optionalString (envFiles != [] || waits != []) "set -e"}
      ${concatMapStringsSep "\n" (f: ''__ef=${escapeShellArg (toString f)}; [[ "$__ef" == */* ]] || __ef="./$__ef"; if [ -f "$__ef" ]; then set -a; source "$__ef"; set +a; fi'') envFiles}${optionalString (envFiles != []) "\nunset __ef"}
      ${concatStringsSep "\n" waits}
      ${optionalString ((envFiles != [] || waits != []) && p != null) "set +e"}
      ${
        if p != null
        then ''
          set -u; trap 'exit 143' TERM; trap 'exit 130' INT; exits=()
          while true; do
            ${rawCmd}; st=$?; now="$(${pkgs.coreutils}/bin/date +%s)"; recent=()
            for t in "''${exits[@]}"; do [ $((now - t)) -lt ${toString p.windowSeconds} ] && recent+=("$t"); done
            exits=("''${recent[@]}" "$now")
            if [ "''${#exits[@]}" -gt ${toString p.maxRestarts} ]; then echo "${name} exited $st ''${#exits[@]}x in ${toString p.windowSeconds}s; giving up" >&2; exit "$st"; fi
            echo "${name} exited $st; restarting in ${toString p.pauseSeconds}s" >&2; ${pkgs.coreutils}/bin/sleep ${toString p.pauseSeconds}
          done
        ''
        else "exec ${rawCmd}"
      }
    '';
  in
    if waits != [] || p != null || envFiles != []
    then "${wrapper}"
    else rawCmd;

  renderProgram = name: attrs: let
    addS = lf:
      if isList lf
      then lf ++ [syslogTarget]
      else [lf syslogTarget];
    ws =
      attrs
      // optionalAttrs (cfg.syslog.enable && !elem name cfg.syslog.excludePrograms) {
        stdout_logfile = addS attrs.stdout_logfile;
        stderr_logfile = addS attrs.stderr_logfile;
        syslog_facility = cfg.syslog.facility;
        syslog_stdout_priority = cfg.syslog.stdoutPriority;
        syslog_stderr_priority = cfg.syslog.stderrPriority;
      };
    envList =
      if isAttrs ws.environment
      then mapAttrsToList (fmtEnv name) ws.environment
      else
        map (e:
          if hasNl e
          then throw "programs.supervisord.programs.${name}.environment: newlines not allowed"
          else e)
        ws.environment;
    rawCmd =
      if isList ws.command
      then escapeShellArgs ws.command
      else toString ws.command;
    clean = filterAttrs (n: v: !elem n ["readiness" "restartPolicy" "envFiles"] && !elem v [null "" {} []]) (ws
      // {
        command = wrapCmd name ws rawCmd;
        environment = cfg.programEnvironment ++ envList;
      });
  in "[program:${name}]\n${lib.generators.toKeyValue {} (mapAttrs (_: v:
    if isList v
    then concatStringsSep "," (map toString v)
    else v)
  clean)}\n";

  renderGroup = name: members: let
    unk = filter (m: !(cfg.programs ? ${m})) members;
  in
    if unk != []
    then throw "programs.supervisord.groups.${name} references unknown programs: ${concatStringsSep ", " unk}"
    else "[group:${name}]\nprograms=${concatStringsSep "," members}\n\n";

  serverUrl = "http://${config.project.address}:${toString cfg.port}";
  configuration = pkgs.writeText "supervisord.ini" ''
    [supervisord]
    logfile=${
      if hasProjectDir
      then "${config.dir.log}/supervisord.log"
      else "%(ENV_SUPERVISORD_CWD)s/.chips/logs/supervisord.log"
    }
    pidfile=${
      if hasProjectDir
      then "${config.dir.data}/supervisord.pid"
      else "%(ENV_SUPERVISORD_CWD)s/.chips/supervisord.pid"
    }

    [inet_http_server]
    port=${config.project.address}:${toString cfg.port}

    [supervisorctl]
    serverurl=${serverUrl}

    ${concatStringsSep "" (mapAttrsToList renderProgram cfg.programs)}${concatStringsSep "" (mapAttrsToList renderGroup cfg.groups)}
  '';

  logType = with types; oneOf [path str (listOf (oneOf [path str]))];
  programOption = with types;
    {
      name,
      config,
      ...
    }: {
      options =
        genAttrs ["autostart" "stopasgroup" "killasgroup"] (_: mkOpt bool true)
        // genAttrs ["user" "group" "stopsignal" "restart_cmd_when_binary_changed" "restart_signal_when_binary_changed" "restart_directory_monitor" "restart_file_pattern" "restart_cmd_when_file_changed" "restart_signal_when_file_changed"] (_: mkOpt (nullOr str) null)
        // genAttrs ["startsecs" "stopwaitsecs" "killwaitsecs" "restartpause"] (_: mkOpt (nullOr int) null)
        // {
          autorestart = mkOpt (either bool (enum ["unexpected"])) (config.restartPolicy == null);
          command = mkOption {type = oneOf [path str (listOf str)];};
          stdout_logfile = mkOpt logType "/dev/stdout";
          stderr_logfile = mkOpt logType "/dev/stderr";
          directory = mkOpt (nullOr str) (
            if hasProjectDir
            then "${outerCfg.dir.data}/${name}/run"
            else "%(ENV_SUPERVISORD_CWD)s"
          );
          environment = mkOpt (either (listOf str) (attrsOf str)) [];
          envFiles = mkOpt (nullOr (listOf (oneOf [path str]))) [];
          depends_on = mkOpt (listOf str) [];
          readiness = mkOpt (nullOr (submodule {options = genAttrs ["tcp" "http" "cmd"] (_: mkOpt (nullOr str) null) // {timeout = mkOpt str "120s";};})) null;
          restartPolicy =
            mkOpt (nullOr (submodule {
              options = {
                maxRestarts = mkOpt ints.positive 3;
                windowSeconds = mkOpt ints.positive 60;
                pauseSeconds = mkOpt ints.unsigned 5;
              };
            }))
            null;
          restart_when_binary_changed = mkOpt bool false;
        };
    };

  runDirs = filter (v: v != null && !hasInfix "%(" v) (mapAttrsToList (_: p: p.directory) cfg.programs);
  supervisord = pkgs.writeShellScriptBin "supervisord" ''
    if [ "''${1-}" = "ctl" ]; then shift; exec ${cfg.pkg}/bin/supervisord ctl -s ${escapeShellArg serverUrl} "$@"; fi
    export SUPERVISORD_CWD="$(${pkgs.git}/bin/git rev-parse --show-toplevel 2>/dev/null || ${pkgs.jujutsu}/bin/jj root 2>/dev/null || echo "$PWD")"
    ${
      if hasProjectDir
      then "pid_file=${escapeShellArg "${config.dir.data}/supervisord.pid"}; log_file=${escapeShellArg "${config.dir.log}/supervisord.log"}"
      else ''pid_file="$SUPERVISORD_CWD/.chips/supervisord.pid"; log_file="$SUPERVISORD_CWD/.chips/logs/supervisord.log"''
    }
    ${pkgs.coreutils}/bin/mkdir -p "$(${pkgs.coreutils}/bin/dirname "$pid_file")" "$(${pkgs.coreutils}/bin/dirname "$log_file")" ${escapeShellArgs runDirs}
    if [ -f "$pid_file" ]; then
      existing="$(${pkgs.coreutils}/bin/cat "$pid_file" 2>/dev/null || true)"
      if [ -n "$existing" ] && kill -0 "$existing" 2>/dev/null; then echo "supervisord already running (pid $existing)" >&2; exit 1; fi
    fi
    exec ${cfg.pkg}/bin/supervisord --configuration=${configuration} "$@"
  '';
in {
  options.programs.supervisord = with types; {
    enable = mkEnableOption "use supervisord";
    pkg = mkOpt package pkgs.supervisord-go;
    user = mkOpt (nullOr str) "http";
    group = mkOpt (nullOr str) "http";
    port = mkOpt port config.ports.supervisord;
    programs = mkOpt (attrsOf (submodule programOption)) {};
    serviceMetadata = mkOpt (attrsOf (submodule {
      options =
        genAttrs ["bin" "endpoint"] (_: mkOpt (nullOr str) null)
        // {
          ports = mkOpt (attrsOf port) {};
          urls = mkOpt (listOf str) [];
        };
    })) {};
    groups = mkOpt (attrsOf (listOf str)) {};
    programEnvironment = mkOpt (listOf str) [];
    syslog = {
      enable = mkOpt bool false;
      host = mkOpt str config.project.address;
      port = mkOpt port 514;
      excludePrograms = mkOpt (listOf str) [];
      facility = mkOpt str "local7";
      stdoutPriority = mkOpt str "info";
      stderrPriority = mkOpt str "err";
    };
    output = mkOption {
      type = package;
      readOnly = true;
    };
  };

  config = mkMerge [
    (mkIf (cfg.enable || cfg.serviceMetadata != {}) {devShell.env.CHIPS_SERVICES_CONFIG = builtins.toJSON cfg.serviceMetadata;})
    (mkIf cfg.enable {
      ports.allocations.supervisord = {
        port = cfg.port;
        host = config.project.address;
        owner = "programs.supervisord";
      };
      devShell.contents = [supervisord (pkgs.writeShellScriptBin "supervisord-debug" "cat ${configuration}")];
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
        services.supervisord.loadBalancer.servers = [{url = serverUrl;}];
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
