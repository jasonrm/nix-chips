{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (import ./_helpers.nix lib) ifThen opt ro;
  inherit (lib) cartesianProduct concatMap concatMapStringsSep concatStringsSep drop elem escapeShellArg filter filterAttrs flatten foldl genAttrs hasInfix hasPrefix head imap0 mapAttrs mapAttrs' mapAttrsToList mkDefault mkEnableOption mkIf mkMerge nameValuePair optional optionalAttrs optionals optionalString removePrefix replaceStrings splitString toLower types unique;
  inherit (pkgs) writeText;
  inherit (pkgs.writers) writeBashBin;

  cfg = config.services.php;
  enabled = filterAttrs (_: i: i.enable) cfg.instances;
  nginx = config.services.nginx;
  hasProjectDir = config.dir.project != null && config.dir.project != "/dev/null";
  projectDir = ifThen (config.dir.project != null) config.dir.project ".";
  useDirectSsl = config.project.proxy == "none" && config.programs.lego.enable;
  escPhp = replaceStrings ["\\" "'"] ["\\\\" "\\'"];
  trim = s: let m = builtins.match "^[[:space:]]*(.*[^[:space:]])[[:space:]]*$" s; in ifThen (m == null) "" (head m);
  valStr = v: ifThen (true == v) "yes" (ifThen (false == v) "no" (toString v));
  reserved = ["CHIPS_PHP_UNSET_KEYS" "CHIPS_CLI_PHP_UNSET_KEYS"];
  iniEnvRefs = s: unique (map head (filter builtins.isList (builtins.split "\\$\\{([A-Za-z_][A-Za-z0-9_]*)\\}" s)));

  parsePrepend = line: raw: let
    dq = builtins.match "^\"([^\"]*)\"[[:space:]]*(;.*)?$" raw;
    sq = builtins.match "^'([^']*)'[[:space:]]*(;.*)?$" raw;
    unq = trim (head (builtins.match "^([^;]*)(;.*)?$" raw));
    mk = value: expandEnv: {inherit value expandEnv;};
  in
    ifThen (hasPrefix "\"" raw) (ifThen (dq == null) (throw "Invalid auto_prepend_file: ${line}") (mk (head dq) true))
    (ifThen (hasPrefix "'" raw) (ifThen (sq == null) (throw "Invalid auto_prepend_file: ${line}") (mk (head sq) false))
      (ifThen (hasInfix "\"" unq || hasInfix "'" unq) (throw "Invalid auto_prepend_file: ${line}") (mk unq true)));

  extractPrepend = iniText: let
    step = st: line: let
      sec = builtins.match "^[[:space:]]*\\[([^][]+)][[:space:]]*(;.*)?$" line;
      pm = ifThen st.g (builtins.match "^[[:space:]]*auto_prepend_file[[:space:]]*=[[:space:]]*(.*)$" line) null;
      p = parsePrepend line (head pm);
    in
      ifThen (sec != null) (st
        // {
          g = builtins.match "^(path|host)[[:space:]]*=.*$" (toLower (trim (head sec))) == null;
          k = st.k ++ [line];
        })
      (ifThen (pm != null) (st
        // {
          n = st.n + 1;
          f = ifThen (p.value == "" || toLower p.value == "none") [] [p];
        })
      (st // {k = st.k ++ [line];}));
    r = foldl step {
      g = true;
      n = 0;
      f = [];
      k = [];
    } (splitString "\n" iniText);
  in {
    files = r.f;
    native = r.n == 1 && r.f != [];
    stripped = concatStringsSep "\n" r.k;
  };

  renderReq = e:
    ifThen e.expandEnv
    "require_once ((static function (): string { return preg_replace_callback('/\\$\\{([A-Za-z_][A-Za-z0-9_]*)\\}/', static function (array $m): string { if ($m[1] === 'CHIPS_PHP_UNSET_KEYS' || $m[1] === 'CHIPS_CLI_PHP_UNSET_KEYS') return $m[0]; $v = getenv($m[1], true); return $v === false ? $m[0] : $v; }, '${escPhp e.value}'); })());"
    "require_once '${escPhp e.value}';";

  sharedEnvPrepend = writeText "chips-php-shared-env.php" ''
    <?php
    (function () {
      $u = getenv('CHIPS_PHP_UNSET_KEYS', true);
      $unset = array_flip(array_filter(explode(',', ($u !== false && $u !== ''') ? $u : ($_ENV['CHIPS_PHP_UNSET_KEYS'] ?? ''')), fn ($k) => preg_match('/^[A-Za-z_][A-Za-z0-9_]*$/', $k)));
      foreach (array_keys($unset) as $k) { putenv($k); unset($_ENV[$k], $_SERVER[$k]); }
      foreach (json_decode('${escPhp (builtins.toJSON cfg.sharedEnv)}', true) as $k => $d) {
        if (isset($unset[$k])) continue;
        $v = getenv($k, true); $r = ($v !== false) ? $v : $d;
        if (($_ENV[$k] ?? ''') === ''') $_ENV[$k] = $r;
        if (($_SERVER[$k] ?? ''') === ''') $_SERVER[$k] = $r;
        if ($v === false) putenv("$k=$d");
      }
    })();
  '';

  mkPrepend = tag: files: writeText "chips-php-prepend-${tag}.php" "<?php\n${optionalString (cfg.sharedEnv != {}) "require_once '${escPhp "${sharedEnvPrepend}"}';\n"}${concatMapStringsSep "\n" renderReq files}\n";
  resolveEf = f: let s = toString f; in ifThen (hasPrefix "/" s) s (ifThen hasProjectDir "${config.dir.project}/${removePrefix "./" s}" (ifThen (hasInfix "/" s) s "./${s}"));
  defaultExt = {
    enabled,
    all,
    ...
  }:
    with all; enabled ++ [memcached imagick redis] ++ optional (!(igbinary.meta.broken or false)) igbinary;
  pickGlobal = tc: pg: fb: ifThen config.toolchains.php.enable config.toolchains.php.${tc} (ifThen config.programs.php.enable config.programs.php.${pg} fb);
  checkKeys = pred:
    flatten (map (s: map (k: "${s.l}.${k}") (filter pred (builtins.attrNames s.a))) ([
        {
          l = "sharedEnv";
          a = cfg.sharedEnv;
        }
        {
          l = "phpEnv";
          a = cfg.phpEnv;
        }
      ]
      ++ mapAttrsToList (n: o: {
        l = "instances.${n}.phpEnv";
        a = o.phpEnv;
      })
      cfg.instances));
  extWith = base: ext: f: concatMap (e: e f) [base ({all, ...}: optional (all ? ${ext}) all.${ext})];

  mkPoolsFor = name: o: let
    base = cfg.poolConfig // optionalAttrs (cfg.poolSocketUser != "") {"listen.owner" = cfg.poolSocketUser;} // optionalAttrs (cfg.poolSocketGroup != "") {"listen.group" = cfg.poolSocketGroup;} // o.poolConfig;
    phpEnv = cfg.phpEnv // o.phpEnv;
    envFiles = map resolveEf o.envFiles;
    mkPool = v: {
      extra ? "",
      ext ? null,
      extraSettings ? {},
      ondemand ? true,
    }: let
      ec = o.php.extraConfig + optionalString (extra != "") "\n[PHP]\n${extra}";
      p = extractPrepend ec;
      refs = unique (concatMap (e: ifThen e.expandEnv (iniEnvRefs e.value) []) p.files);
      inheritEnv = filter (k: !(elem k reserved)) refs;
      useNative = cfg.sharedEnv == {} && p.native && !(builtins.any (k: elem k reserved) refs) && (inheritEnv == [] || (phpEnv == {} && envFiles == []));
    in {
      inherit (cfg) user group;
      inherit phpEnv envFiles inheritEnv;
      listen = "${o.runDir}/${v}.sock";
      settings = base // optionalAttrs ondemand {pm = mkDefault "ondemand";} // extraSettings;
      phpPackage = o.php.pkg.buildEnv {
        extensions = ifThen (ext == null) o.php.extensions (extWith o.php.extensions ext);
        extraConfig = ifThen useNative ec (optionalString (cfg.sharedEnv != {} || p.files != []) "auto_prepend_file=${mkPrepend "${name}-${v}" p.files}\n" + p.stripped);
      };
    };
  in
    mapAttrs' (v: spec: nameValuePair "${name}-${v}" (mkPool v spec)) {
      default = {
        ondemand = false;
        extraSettings."php_admin_value[spx.data_dir]" = "${o.dataDir}/spx";
      };
      spx = {
        ext = "spx";
        extra = "spx.data_dir=${o.dataDir}/spx\nspx.http_enabled=1\nspx.http_key=${o.spx.httpKey}\nspx.http_ip_whitelist=*";
      };
      xdebug = {
        ext = "xdebug";
        extra = "xdebug.mode=debug\nxdebug.start_with_request=trigger${optionalString (o.xdebug.clientHost != null) "\nxdebug.client_host=${o.xdebug.clientHost}"}";
      };
      excimer = {ext = "excimer";};
      pcov = {
        ext = "pcov";
        extra = "pcov.enabled=1\npcov.directory=${projectDir}\npcov.exclude=\"~(vendor|tests|node_modules)~\"";
      };
    };

  mkCliEnv = o: let
    pe = cfg.phpEnv // o.phpEnv;
    hasEf = o.envFiles != [];
    uKeys = m: builtins.attrNames (filterAttrs (_: v: v == "") m);
  in
    concatStringsSep "\n" (
      ["unset CHIPS_PHP_UNSET_KEYS CHIPS_CLI_PHP_UNSET_KEYS"]
      ++ mapAttrsToList (k: v: ifThen (v == "") "unset ${k}" "export ${k}=${escapeShellArg (valStr v)}") cfg.sharedEnv
      ++ optional hasEf ''
        declare -A __cs=() __cu=(); ${concatMapStringsSep "; " (k: "__cu[${escapeShellArg k}]=1") (uKeys cfg.sharedEnv)}
        __ct="$(${pkgs.coreutils}/bin/mktemp)"; trap '${pkgs.coreutils}/bin/rm -f "$__ct"' EXIT
        ${pkgs.coreutils}/bin/env -i ${pkgs.bash}/bin/bash -c 'set -e; unset PWD OLDPWD _ PATH; for f in "$@"; do [ -f "$f" ] && { set -a; { source "$f"; } >&2; set +a; }; done; exec ${pkgs.coreutils}/bin/env -u SHLVL -0' _ ${concatMapStringsSep " " (f: escapeShellArg (resolveEf f)) o.envFiles} > "$__ct" || exit $?
        while IFS= read -r -d "" __ce; do
          [[ "$__ce" == *=* ]] || continue; __ck="''${__ce%%=*}"; __cv="''${__ce#*=}"
          [[ "$__ck" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && [[ "$__ck" != CHIPS_PHP_UNSET_KEYS && "$__ck" != CHIPS_CLI_PHP_UNSET_KEYS ]] || continue
          if [ -z "$__cv" ]; then __cu["$__ck"]=1; unset '__cs[$__ck]'; else __cs["$__ck"]="$__cv"; unset '__cu[$__ck]'; fi
        done < "$__ct"
        ${pkgs.coreutils}/bin/rm -f "$__ct"; trap - EXIT
        for __ck in "''${!__cs[@]}"; do export "$__ck=''${__cs[$__ck]}"; done
      ''
      ++ mapAttrsToList (k: v: ifThen (v == "") ("unset ${k}" + optionalString hasEf "; __cu[${escapeShellArg k}]=1") ("export ${k}=${escapeShellArg (valStr v)}" + optionalString hasEf "; unset '__cu[${escapeShellArg k}]'")) pe
      ++ ifThen hasEf [
        ''[ "''${#__cu[@]}" -gt 0 ] && { for __ck in "''${!__cu[@]}"; do unset "$__ck"; done; ${optionalString (!(pe ? CHIPS_PHP_UNSET_KEYS)) ''__cl=("''${!__cu[@]}"); export CHIPS_PHP_UNSET_KEYS="$(IFS=,; printf '%s' "''${__cl[*]}")"''}; }; unset __ct __cs __cu __cl __ce __ck __cv''
      ] (optional (uKeys (cfg.sharedEnv // pe) != [] && !(pe ? CHIPS_PHP_UNSET_KEYS)) "export CHIPS_PHP_UNSET_KEYS=${escapeShellArg (concatStringsSep "," (uKeys (cfg.sharedEnv // pe)))}")
    );

  mkCli = n: o: let
    pre = mkCliEnv o;
    p = config.services.phpfpm.pools;
    ex = writeText "php-eximer-entry-${n}.php" ''
      <?php
      ${optionalString (cfg.sharedEnv != {}) "require_once '${escPhp "${sharedEnvPrepend}"}';"}
      ${concatMapStringsSep "\n" renderReq (extractPrepend o.php.extraConfig).files}
      (function () { if (!empty($_ENV['SENTRY_DSN'])) { require_once './vendor/autoload.php'; \Sentry\init(['dsn' => $_ENV['SENTRY_DSN'], 'traces_sample_rate' => (float) $_ENV['SENTRY_TRACES_SAMPLE_RATE'], 'profiles_sample_rate' => (float) $_ENV['SENTRY_PROFILES_SAMPLE_RATE'], 'environment' => $_ENV['SENTRY_ENVIRONMENT']]); $tx = \Sentry\startTransaction(new \Sentry\Tracing\TransactionContext(str_replace(':', '.', implode('.', array_slice($_SERVER['argv'] ?? ['unknown'], 0, 2))))); register_shutdown_function(fn () => $tx->finish()); } })();
    '';
  in
    optionals (p ? "${n}-pcov") [
      (writeBashBin "php-pcov-${n}" "${pre}\nexec ${p."${n}-pcov".phpPackage}/bin/php \"$@\"")
      (writeBashBin "pcov-report-${n}" "${pre}\ncd ${escapeShellArg projectDir}\nexec ${p."${n}-pcov".phpPackage}/bin/php -d pcov.enabled=1 vendor/bin/phpunit --coverage-html ${escapeShellArg "${o.dataDir}/pcov/html"} \"$@\"")
    ]
    ++ optional (p ? "${n}-excimer") (writeBashBin "php-excimer-${n}" "${pre}\nexec ${p."${n}-excimer".phpPackage}/bin/php -d auto_prepend_file=${ex} \"$@\"");

  envMap = types.attrsOf (types.oneOf [types.str types.int types.bool]);
  timeouts = t: concatMapStringsSep "\n" (k: "${k}_timeout ${t};") ["keepalive" "send" "client_body" "client_header" "proxy_connect" "proxy_read" "proxy_send" "fastcgi_connect" "fastcgi_read" "fastcgi_send" "memcached_connect" "memcached_read" "memcached_send"];
  fcgiPairs = cartesianProduct {
    c = ["default" "excimer" "xdebug" "pcov" "spx"];
    a = ["default" "spx"];
  };
  badKeys = checkKeys (k: builtins.match "[A-Za-z_][A-Za-z0-9_]*" k == null);
  resKeys = checkKeys (k: elem k reserved);
in {
  options.services.php = with types; {
    user = opt str "";
    group = opt str "";
    poolSocketUser = opt str cfg.user;
    poolSocketGroup = opt str cfg.group;
    php = opt (submodule {
      options = {
        pkg = opt package (pickGlobal "package" "pkg" pkgs.php);
        extensions = opt (functionTo (listOf package)) (pickGlobal "extensions" "extensions" defaultExt);
        extraConfig = opt lines (pickGlobal "extraConfig" "extraConfig" "");
      };
    }) {};
    poolConfig = opt envMap {
      pm = "static";
      "pm.max_children" = 4;
    };
    phpEnv = opt envMap {};
    sharedEnv = opt (attrsOf str) {};
    sharedEnvPrependFile = ro path sharedEnvPrepend;
    xdebug.clientHost = opt (nullOr str) null;
    spx.httpKey = opt str "A3F6E538";
    devCors = opt bool false;
    devTimeouts = opt str "1d";
    instances = opt (attrsOf (submodule ({name, ...}: let
      o = cfg.instances.${name};
    in {
      options = {
        enable = mkEnableOption "PHP app instance ${name}";
        domains = opt (listOf str) ["${name}.${config.project.domainSuffix}"];
        serverName = opt str (head o.domains);
        serverAliases = opt (listOf str) (drop 1 o.domains);
        publicDir = opt str (ifThen (config.dir.project != null) "${config.dir.project}/${name}/public" "${name}/public");
        dataDir = opt str "${config.dir.data}/php/${name}";
        runDir = opt str "${config.dir.data}/run/php/${name}";
        envFiles = opt (listOf (either path str)) [];
        php = {
          pkg = opt package cfg.php.pkg;
          extensions = opt (functionTo (listOf package)) cfg.php.extensions;
          extraConfig = opt lines cfg.php.extraConfig;
        };
        poolConfig = opt envMap cfg.poolConfig;
        phpEnv = opt envMap cfg.phpEnv;
        xdebug.clientHost = opt (nullOr str) cfg.xdebug.clientHost;
        spx.httpKey = opt str cfg.spx.httpKey;
        devCors = opt bool cfg.devCors;
        devTimeouts = opt str cfg.devTimeouts;
        virtualHost = opt (submodule (import "${pkgs.path}/nixos/modules/services/web-servers/nginx/vhost-options.nix")) {};
      };
    }))) {};
  };

  config = mkMerge [
    {
      assertions = [
        {
          assertion = badKeys == [];
          message = "services.php invalid environment variable name(s): ${concatStringsSep ", " badKeys}";
        }
        {
          assertion = resKeys == [];
          message = "services.php must not set reserved internal key(s): ${concatStringsSep ", " resKeys}";
        }
      ];
    }
    (mkIf (cfg.sharedEnv != {}) {
      services.phpfpm.extraPhpEnv = cfg.sharedEnv;
      devShell.env = mapAttrs (_: mkDefault) cfg.sharedEnv;
    })
    (mkIf (enabled != {}) (mkMerge [
      {
        services.phpfpm.pools = mkMerge (mapAttrsToList mkPoolsFor enabled);
        services.nginx = {
          enable = true;
          appendHttpConfig = ''
            map $http_cookie $cookie_backend { default default; "~*EXCIMER_ENABLED=" excimer; "~*XDEBUG_PROFILE=" excimer; "~*XDEBUG_SESSION=" xdebug; "~*XDEBUG_TRACE=" pcov; "~*SPX_" spx; }
            map $http_cookie $log_level { default warning; "~*XDEBUG_TRACE=" debug; }
            map $http_cookie $log_stack_trace_enabled { default ""; "~*XDEBUG_TRACE=" true; }
            map $arg_SPX_UI_URI $arg_backend { default default; "~.+" spx; }
            map $cookie_backend:$arg_backend:$instance $fastcgi_backend {
              ${concatStringsSep "\n" (flatten (mapAttrsToList (n: _: map (p: "${p.c}:${p.a}:${n} unix:${config.services.phpfpm.pools."${n}-${ifThen (p.c == "default") p.a p.c}".socket};") fcgiPairs) enabled))}
            }
            map $cookie_backend $sentry_sample_rate { default ""; excimer "1.0"; }
          '';
          virtualHosts = mkMerge (mapAttrsToList (n: o: {
              "${head o.domains}" =
                o.virtualHost
                // {
                  serverName = head o.domains;
                  serverAliases = drop 1 o.domains;
                  listen = mkDefault [
                    {
                      addr = config.project.address;
                      port = ifThen useDirectSsl nginx.defaultSSLListenPort nginx.defaultHTTPListenPort;
                      ssl = useDirectSsl;
                    }
                  ];
                  root = o.publicDir;
                  extraConfig = mkDefault "charset UTF-8;\nindex index.php index.html;\n${timeouts o.devTimeouts}";
                  locations = {
                    "/".extraConfig = mkDefault "try_files $uri /index.php?$query_string;";
                    "/coverage/".extraConfig = mkDefault "alias ${o.dataDir}/pcov/html/;\ntry_files $uri /index.html;";
                    "~ \\.php$".extraConfig = mkDefault ''
                      set $instance "${n}"; include ${nginx.package}/conf/fastcgi.conf; include ${nginx.package}/conf/fastcgi_params;
                      fastcgi_buffering off; fastcgi_index index.php; fastcgi_split_path_info ^(.+\.php)(/.+)$;
                      fastcgi_param SERVER_NAME $http_host; fastcgi_param SCRIPT_FILENAME $request_filename; fastcgi_param PATH_INFO $fastcgi_path_info;
                      ${optionalString o.devCors "fastcgi_hide_header 'Access-Control-Allow-Origin'; fastcgi_hide_header 'Access-Control-Allow-Credentials'; fastcgi_hide_header 'Access-Control-Allow-Headers'; add_header 'Access-Control-Allow-Origin' $http_origin always; add_header 'Access-Control-Allow-Headers' $http_access_control_request_headers always; add_header 'Access-Control-Allow-Credentials' 'true' always; add_header 'Vary' 'Origin' always;"}
                      fastcgi_param NIX_CHIPS_DIR_DATA ${o.dataDir}; fastcgi_param INSTANCE ${n}; fastcgi_param FASTCGI_BACKEND $fastcgi_backend;
                      fastcgi_param LOG_LEVEL $log_level; fastcgi_param LOG_STACK_TRACE_ENABLED $log_stack_trace_enabled;
                      fastcgi_param SENTRY_TRACES_SAMPLE_RATE $sentry_sample_rate; fastcgi_param SENTRY_PROFILES_SAMPLE_RATE $sentry_sample_rate;
                      fastcgi_pass $fastcgi_backend;
                    '';
                  };
                }
                // optionalAttrs useDirectSsl {
                  onlySSL = true;
                  sslCertificate = config.programs.lego.certFile;
                  sslCertificateKey = config.programs.lego.keyFile;
                };
            })
            enabled);
        };
        project.directories = mkMerge (mapAttrsToList (_: o: {${o.runDir}.mode = "0775";} // genAttrs [o.dataDir "${o.dataDir}/cache" "${o.dataDir}/spx" "${o.dataDir}/pcov/html"] (_: {mode = "0750";})) enabled);
        devShell.contents = flatten (mapAttrsToList mkCli enabled);
      }
      (mkIf (config.project.proxy == "haproxy") {
        services.haproxy = {
          backends.nginx.servers = [
            {
              name = "nginx";
              address = "${config.project.address}:${toString nginx.defaultHTTPListenPort}";
            }
          ];
          virtualHosts = mkMerge (flatten (mapAttrsToList (n: o:
            imap0 (i: d: {
              "php-${n}-${toString i}" = {
                host = d;
                backend = "nginx";
              };
            })
            o.domains)
          enabled));
        };
      })
      (mkIf (config.project.proxy == "traefik") {
        services.traefik = {
          routers = mkMerge (mapAttrsToList (n: o: {
              "php-${n}" = {
                service = "nginx";
                priority = 1;
                rule = concatStringsSep " || " (map (d: "Host(`${d}`)") o.domains);
              };
            })
            enabled);
          services.nginx.loadBalancer.servers = [{url = "http://${config.project.address}:${toString nginx.defaultHTTPListenPort}";}];
        };
      })
      (mkIf useDirectSsl {
        ports.allocations.nginx-ssl = {
          host = config.project.address;
          port = nginx.defaultSSLListenPort;
          owner = "nginx";
        };
      })
    ]))
  ];
}
