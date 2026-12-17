{
  pkgs,
  lib,
  config,
  chips,
  ...
}: let
  inherit
    (lib)
    concatMap
    concatMapStringsSep
    concatStringsSep
    drop
    escapeShellArg
    filter
    filterAttrs
    flatten
    foldl
    hasInfix
    hasPrefix
    head
    imap0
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
    removePrefix
    replaceStrings
    splitString
    toLower
    types
    unique
    ;
  inherit (pkgs) writeText;
  inherit (pkgs.writers) writeBashBin;

  cfg = config.services.php;
  enabledInstances = filterAttrs (_: instance: instance.enable) cfg.instances;
  isAnyInstanceEnabled = foldl (x: y: x || y) false (mapAttrsToList (_: instance: instance.enable) cfg.instances);

  nginx = config.services.nginx;
  hasProjectDir = config.dir.project != null && config.dir.project != "/dev/null";
  projectDirOrDot =
    if config.dir.project != null
    then config.dir.project
    else ".";

  escapePhpSingle = s: replaceStrings ["\\" "'"] ["\\\\" "\\'"] s;

  trimStr = s: let
    m = builtins.match "^[[:space:]]*(.*[^[:space:]])[[:space:]]*$" s;
  in
    if m == null
    then ""
    else head m;

  parseSectionHeader = line: let
    trimmed = trimStr line;
    parts = splitString "]" (removePrefix "[" trimmed);
    secName = trimStr (head parts);
    after = trimStr (concatStringsSep "]" (drop 1 parts));
  in
    if hasPrefix "[" trimmed && builtins.length parts >= 2 && (after == "" || hasPrefix ";" after)
    then secName
    else null;

  extractIniEnvRefs = s:
    unique (map head (filter builtins.isList (builtins.split "\\$\\{([A-Za-z_][A-Za-z0-9_]*)\\}" s)));

  parseAutoPrependValue = line: rawRhs:
    if hasPrefix "\"" rawRhs
    then let
      m = builtins.match "^\"([^\"]*)\"[[:space:]]*(;.*)?$" rawRhs;
    in
      if m == null
      then throw "Invalid quoted auto_prepend_file directive in php.ini: ${line}"
      else {
        value = head m;
        expandEnv = true;
      }
    else if hasPrefix "'" rawRhs
    then let
      m = builtins.match "^'([^']*)'[[:space:]]*(;.*)?$" rawRhs;
    in
      if m == null
      then throw "Invalid quoted auto_prepend_file directive in php.ini: ${line}"
      else {
        value = head m;
        expandEnv = false;
      }
    else let
      beforeComment = head (builtins.match "^([^;]*)(;.*)?$" rawRhs);
      trimmedMatch = builtins.match "^[[:space:]]*(.*[^[:space:]])[[:space:]]*$" beforeComment;
      val =
        if trimmedMatch == null
        then ""
        else head trimmedMatch;
    in
      if hasInfix "\"" val || hasInfix "'" val
      then throw "Invalid auto_prepend_file directive in php.ini: ${line}"
      else {
        value = val;
        expandEnv = true;
      };

  extractAutoPrepend = iniText: let
    iniLines = splitString "\n" iniText;
    step = state: line: let
      sec = parseSectionHeader line;
    in
      if sec != null
      then {
        inGlobal = builtins.match "^(path|host)[[:space:]]*=.*$" (toLower sec) == null;
        classified =
          state.classified
          ++ [
            {
              isPrepend = false;
              inherit line;
            }
          ];
      }
      else let
        m =
          if state.inGlobal
          then builtins.match "^[[:space:]]*auto_prepend_file[[:space:]]*=[[:space:]]*(.*)$" line
          else null;
      in {
        inherit (state) inGlobal;
        classified =
          state.classified
          ++ [
            (
              if m == null
              then {
                isPrepend = false;
                inherit line;
              }
              else let
                parsedVal = parseAutoPrependValue line (head m);
              in {
                isPrepend = true;
                inherit (parsedVal) value expandEnv;
              }
            )
          ];
      };
    finalState =
      foldl step {
        inGlobal = true;
        classified = [];
      }
      iniLines;
    inherit (finalState) classified;
    prependDirectives = filter (c: c.isPrepend) classified;
    prependFiles =
      foldl (
        acc: c:
          if !c.isPrepend
          then acc
          else if c.value == "" || toLower c.value == "none"
          then []
          else [{inherit (c) value expandEnv;}]
      ) []
      classified;
    strippedLines = map (c: c.line) (filter (c: !c.isPrepend) classified);
  in {
    inherit prependFiles;
    hasSingleNativePrepend = builtins.length prependDirectives == 1 && prependFiles != [];
    strippedConfig = concatStringsSep "\n" strippedLines;
  };

  renderPhpPrependRequire = entry:
    if entry.expandEnv
    then ''
      require_once ((static function (): string {
          return preg_replace_callback('/\$\{([A-Za-z_][A-Za-z0-9_]*)\}/', static function (array $m): string {
              if ($m[1] === 'CHIPS_PHP_UNSET_KEYS' || $m[1] === 'CHIPS_CLI_PHP_UNSET_KEYS') {
                  return $m[0];
              }
              $v = getenv($m[1], true);
              return $v === false ? $m[0] : $v;
          }, '${escapePhpSingle entry.value}');
      })());
    ''
    else ''
      require_once '${escapePhpSingle entry.value}';
    '';

  mkCombinedPrepend = tag: prependFiles:
    writeText "chips-php-prepend-${tag}.php" ''
      <?php
      ${optionalString (cfg.sharedEnv != {}) "require_once '${escapePhpSingle "${sharedEnvPrepend}"}';"}
      ${concatMapStringsSep "\n" renderPhpPrependRequire prependFiles}
    '';

  isValidEnvKey = k: builtins.match "[A-Za-z_][A-Za-z0-9_]*" k != null;
  reservedEnvKeys = ["CHIPS_PHP_UNSET_KEYS" "CHIPS_CLI_PHP_UNSET_KEYS"];
  invalidKeysOf = attrs: filter (k: !(isValidEnvKey k)) (builtins.attrNames attrs);
  reservedKeysOf = attrs: filter (k: builtins.elem k reservedEnvKeys) (builtins.attrNames attrs);
  invalidSharedEnvKeys = invalidKeysOf cfg.sharedEnv;
  invalidGlobalPhpEnvKeys = invalidKeysOf cfg.phpEnv;
  invalidInstancePhpEnvEntries = flatten (
    mapAttrsToList (
      name: opts:
        map (k: "services.php.instances.${name}.phpEnv.${builtins.toJSON k}") (invalidKeysOf opts.phpEnv)
    )
    cfg.instances
  );
  reservedSharedEnvKeys = reservedKeysOf cfg.sharedEnv;
  reservedGlobalPhpEnvKeys = reservedKeysOf cfg.phpEnv;
  reservedInstancePhpEnvEntries = flatten (
    mapAttrsToList (
      name: opts:
        map (k: "services.php.instances.${name}.phpEnv.${builtins.toJSON k}") (reservedKeysOf opts.phpEnv)
    )
    cfg.instances
  );

  useDirectSsl = config.project.proxy == "none" && config.programs.lego.enable;

  sharedEnvPrepend = writeText "chips-php-shared-env.php" ''
    <?php
    (function () {
    $unsetRaw = getenv('CHIPS_PHP_UNSET_KEYS', true);
    if ($unsetRaw === false || $unsetRaw === ''') {
        $unsetRaw = $_ENV['CHIPS_PHP_UNSET_KEYS'] ?? ''';
    }
    $unsetKeys = [];
    if ($unsetRaw !== ''') {
        foreach (explode(',', $unsetRaw) as $__chips_uk) {
            if ($__chips_uk !== ''' && preg_match('/^[A-Za-z_][A-Za-z0-9_]*$/', $__chips_uk)) {
                $unsetKeys[$__chips_uk] = true;
                putenv($__chips_uk);
                unset($_ENV[$__chips_uk], $_SERVER[$__chips_uk]);
            }
        }
    }
    ${concatStringsSep "\n" (
      mapAttrsToList (k: v: let
        ek = escapePhpSingle k;
        ev = escapePhpSingle v;
      in ''
        if (!isset($unsetKeys['${ek}'])) {
            $val = getenv('${ek}', true);
            $resolved = ($val !== false) ? $val : '${ev}';
            if (!isset($_ENV['${ek}']) || $_ENV['${ek}'] === ''') {
                $_ENV['${ek}'] = $resolved;
            }
            if (!isset($_SERVER['${ek}']) || $_SERVER['${ek}'] === ''') {
                $_SERVER['${ek}'] = $resolved;
            }
            if ($val === false) {
                putenv('${ek}=${ev}');
            }
        }
      '')
      cfg.sharedEnv
    )}
    })();
  '';

  envValueToStr = value:
    if true == value
    then "yes"
    else if false == value
    then "no"
    else toString value;

  resolveEnvFilePath = f: let
    s = toString f;
  in
    if hasPrefix "/" s
    then s
    else if hasProjectDir
    then "${config.dir.project}/${removePrefix "./" s}"
    else if hasInfix "/" s
    then s
    else "./${s}";

  defaultExtensions = {
    enabled,
    all,
    ...
  }:
    with all;
      enabled
      ++ [
        memcached
        imagick
        redis
      ]
      ++ optional (!(igbinary.meta.broken or false)) igbinary;

  effectiveGlobalPkg =
    if config.toolchains.php.enable
    then config.toolchains.php.package
    else if config.programs.php.enable
    then config.programs.php.pkg
    else pkgs.php;

  effectiveGlobalExtensions =
    if config.toolchains.php.enable
    then config.toolchains.php.extensions
    else if config.programs.php.enable
    then config.programs.php.extensions
    else defaultExtensions;

  effectiveGlobalExtraConfig =
    if config.toolchains.php.enable
    then config.toolchains.php.extraConfig
    else if config.programs.php.enable
    then config.programs.php.extraConfig
    else "";

  moduleOptions = {name, ...}: let
    opts = cfg.instances.${name};
  in {
    options = with types; {
      enable = mkEnableOption "Enable this PHP app instance";

      domains = mkOption {
        type = listOf str;
        default = ["${name}.${config.project.domainSuffix}"];
        description = "List of domains for this instance.";
      };

      serverName = mkOption {
        type = str;
        default = head opts.domains;
        description = "Server name for the virtual host.";
      };

      serverAliases = mkOption {
        type = listOf str;
        default = drop 1 opts.domains;
        description = "Server aliases for the virtual host.";
      };

      publicDir = mkOption {
        type = str;
        default =
          if config.dir.project != null
          then "${config.dir.project}/${name}/public"
          else "${name}/public";
        description = "Public directory for the app.";
      };

      dataDir = mkOption {
        type = str;
        default = "${config.dir.data}/php/${name}";
        description = "Data directory for the instance.";
      };

      runDir = mkOption {
        type = str;
        default = "${config.dir.data}/run/php/${name}";
        description = "Run directory for the instance.";
      };

      envFiles = mkOption {
        type = listOf (either path str);
        default = [];
        description = "List of environment files.";
      };

      php = {
        pkg = mkOption {
          type = package;
          default = cfg.php.pkg;
          description = "PHP package to use.";
        };
        extensions = mkOption {
          type = functionTo (listOf package);
          default = cfg.php.extensions;
          description = "PHP extensions to enable.";
        };
        extraConfig = mkOption {
          type = lines;
          default = cfg.php.extraConfig;
          description = "Extra PHP configuration.";
        };
      };

      poolConfig = mkOption {
        type = attrsOf (oneOf [str int bool]);
        default = cfg.poolConfig;
        description = "Options for the PHP-FPM pool.";
      };

      phpEnv = mkOption {
        type = attrsOf (oneOf [str int bool]);
        default = cfg.phpEnv;
        description = "PHP environment variables.";
      };

      xdebug = {
        clientHost = mkOption {
          type = nullOr str;
          default = cfg.xdebug.clientHost;
          description = "xdebug.client_host setting for the xdebug profiler pool.";
        };
      };

      spx = {
        httpKey = mkOption {
          type = str;
          default = cfg.spx.httpKey;
          description = "spx.http_key setting for the SPX profiler pool.";
        };
      };

      devCors = mkOption {
        type = bool;
        default = cfg.devCors;
        description = "Echo Origin/CORS headers in Nginx responses for local development.";
      };

      devTimeouts = mkOption {
        type = str;
        default = cfg.devTimeouts;
        description = "Nginx proxy/fastcgi/keepalive timeout used in development.";
      };

      virtualHost = mkOption {
        type = submodule (import "${pkgs.path}/nixos/modules/services/web-servers/nginx/vhost-options.nix");
        default = {};
        description = "Nginx virtual host configuration.";
      };
    };
  };
in {
  options = with types; {
    services.php = {
      user = mkOption {
        type = str;
        default = "";
      };

      group = mkOption {
        type = str;
        default = "";
      };

      poolSocketUser = mkOption {
        type = str;
        default = cfg.user;
      };

      poolSocketGroup = mkOption {
        type = str;
        default = cfg.group;
      };

      php = mkOption {
        type = submodule {
          options = {
            pkg = mkOption {
              type = package;
              default = effectiveGlobalPkg;
              description = "PHP package to use.";
            };
            extensions = mkOption {
              type = functionTo (listOf package);
              default = effectiveGlobalExtensions;
              description = "PHP extensions.";
            };
            extraConfig = mkOption {
              type = lines;
              default = effectiveGlobalExtraConfig;
              description = "Extra PHP configuration.";
            };
          };
        };
        default = {};
        description = "Global PHP options.";
      };

      poolConfig = mkOption {
        type = attrsOf (oneOf [str int bool]);
        default = {
          "pm" = "static";
          "pm.max_children" = 4;
        };
        description = "Global options for PHP-FPM pools.";
      };

      phpEnv = mkOption {
        type = attrsOf (oneOf [str int bool]);
        default = {};
        description = "Global PHP environment variables.";
      };

      sharedEnv = mkOption {
        type = attrsOf str;
        default = {};
        description = "Environment variables shared across both php-fpm pools and CLI PHP wrappers.";
      };

      sharedEnvPrependFile = mkOption {
        type = path;
        readOnly = true;
        default = sharedEnvPrepend;
        description = "Generated PHP prepend script exporting services.php.sharedEnv.";
      };

      xdebug.clientHost = mkOption {
        type = nullOr str;
        default = null;
        description = "Default xdebug.client_host for xdebug profiler pools.";
      };

      spx.httpKey = mkOption {
        type = str;
        default = "A3F6E538";
        description = "Default spx.http_key for SPX profiler pools.";
      };

      devCors = mkOption {
        type = bool;
        default = false;
        description = "Enable permissive local-dev CORS headers on Nginx PHP locations.";
      };

      devTimeouts = mkOption {
        type = str;
        default = "1d";
        description = "Nginx development timeout for PHP virtual hosts.";
      };

      instances = mkOption {
        type = attrsOf (submodule moduleOptions);
        default = {};
        description = "PHP app instances.";
      };
    };
  };

  config = mkMerge [
    {
      assertions = [
        {
          assertion = invalidSharedEnvKeys == [];
          message = "services.php.sharedEnv contains invalid environment variable name(s): ${concatStringsSep ", " invalidSharedEnvKeys}";
        }
        {
          assertion = invalidGlobalPhpEnvKeys == [];
          message = "services.php.phpEnv contains invalid environment variable name(s): ${concatStringsSep ", " invalidGlobalPhpEnvKeys}";
        }
        {
          assertion = invalidInstancePhpEnvEntries == [];
          message = "services.php instance phpEnv contains invalid environment variable name(s): ${concatStringsSep ", " invalidInstancePhpEnvEntries}";
        }
        {
          assertion = reservedSharedEnvKeys == [];
          message = "services.php.sharedEnv must not set reserved internal key(s): ${concatStringsSep ", " reservedSharedEnvKeys}";
        }
        {
          assertion = reservedGlobalPhpEnvKeys == [];
          message = "services.php.phpEnv must not set reserved internal key(s): ${concatStringsSep ", " reservedGlobalPhpEnvKeys}";
        }
        {
          assertion = reservedInstancePhpEnvEntries == [];
          message = "services.php instance phpEnv must not set reserved internal key(s): ${concatStringsSep ", " reservedInstancePhpEnvEntries}";
        }
      ];
    }

    (mkIf (cfg.sharedEnv != {}) {
      services.phpfpm.extraPhpEnv = cfg.sharedEnv;
      devShell.env = mapAttrs (_: mkDefault) cfg.sharedEnv;
    })

    (mkIf isAnyInstanceEnabled (mkMerge [
      {
        services.phpfpm.pools = mkMerge (
          mapAttrsToList (
            name: opts: let
              baseListenSettings =
                optionalAttrs (cfg.poolSocketUser != "") {"listen.owner" = cfg.poolSocketUser;}
                // optionalAttrs (cfg.poolSocketGroup != "") {"listen.group" = cfg.poolSocketGroup;};

              baseSettings = cfg.poolConfig // baseListenSettings // opts.poolConfig;
              phpEnv = cfg.phpEnv // opts.phpEnv;
              resolvedEnvFiles = map resolveEnvFilePath opts.envFiles;

              mkPool = variant: {
                extraConfig,
                extensions ? null,
                extraSettings ? {},
                ondemand ? true,
              }: let
                parsedIni = extractAutoPrepend extraConfig;
                rawPrependEnvRefs = unique (
                  concatMap (
                    entry:
                      if entry.expandEnv
                      then extractIniEnvRefs entry.value
                      else []
                  )
                  parsedIni.prependFiles
                );
                prependEnvRefs = filter (k: !(builtins.elem k reservedEnvKeys)) rawPrependEnvRefs;
                hasReservedPrependEnvRef = builtins.any (k: builtins.elem k reservedEnvKeys) rawPrependEnvRefs;
                useNativePrepend =
                  cfg.sharedEnv
                  == {}
                  && parsedIni.hasSingleNativePrepend
                  && !hasReservedPrependEnvRef
                  && (prependEnvRefs == [] || (phpEnv == {} && resolvedEnvFiles == []));
                hasPrepend = !useNativePrepend && (cfg.sharedEnv != {} || parsedIni.prependFiles != []);
                combinedPrepend = mkCombinedPrepend "${name}-${variant}" parsedIni.prependFiles;
              in {
                user = cfg.user;
                group = cfg.group;
                phpPackage = opts.php.pkg.buildEnv {
                  extraConfig =
                    if useNativePrepend
                    then extraConfig
                    else
                      optionalString hasPrepend ''
                        auto_prepend_file=${combinedPrepend}
                      ''
                      + parsedIni.strippedConfig;
                  extensions =
                    if extensions == null
                    then opts.php.extensions
                    else extensions;
                };
                inherit phpEnv;
                envFiles = resolvedEnvFiles;
                inheritEnv = prependEnvRefs;
                settings =
                  baseSettings
                  // optionalAttrs ondemand {"pm" = mkDefault "ondemand";}
                  // extraSettings;
                listen = "${opts.runDir}/${variant}.sock";
              };

              defaultPool = mkPool "default" {
                extraConfig = opts.php.extraConfig;
                ondemand = false;
                extraSettings = {
                  "php_admin_value[spx.data_dir]" = "${opts.dataDir}/spx";
                };
              };

              spxPool = mkPool "spx" {
                extraConfig = ''
                  ${opts.php.extraConfig}
                  [PHP]
                  spx.data_dir=${opts.dataDir}/spx
                  spx.http_enabled=1
                  spx.http_key=${opts.spx.httpKey}
                  spx.http_ip_whitelist=*
                '';
                extensions = f:
                  concatMap (exts: exts f) [
                    opts.php.extensions
                    ({all, ...}: optional (all ? spx) all.spx)
                  ];
              };

              xdebugPool = mkPool "xdebug" {
                extraConfig = ''
                  ${opts.php.extraConfig}
                  [PHP]
                  xdebug.mode=debug
                  xdebug.start_with_request=trigger
                  ${optionalString (opts.xdebug.clientHost != null) "xdebug.client_host=${opts.xdebug.clientHost}"}
                '';
                extensions = f:
                  concatMap (exts: exts f) [
                    opts.php.extensions
                    ({all, ...}: optional (all ? xdebug) all.xdebug)
                  ];
              };

              excimerPool = mkPool "excimer" {
                extraConfig = opts.php.extraConfig;
                extensions = f:
                  concatMap (exts: exts f) [
                    opts.php.extensions
                    ({all, ...}: optional (all ? excimer) all.excimer)
                  ];
              };

              pcovPool = mkPool "pcov" {
                extraConfig = ''
                  ${opts.php.extraConfig}
                  [PHP]
                  pcov.enabled=1
                  pcov.directory=${projectDirOrDot}
                  pcov.exclude="~(vendor|tests|node_modules)~"
                '';
                extensions = f:
                  concatMap (exts: exts f) [
                    opts.php.extensions
                    ({all, ...}: optional (all ? pcov) all.pcov)
                  ];
              };
            in {
              "${name}-default" = defaultPool;
              "${name}-spx" = spxPool;
              "${name}-xdebug" = xdebugPool;
              "${name}-excimer" = excimerPool;
              "${name}-pcov" = pcovPool;
            }
          )
          enabledInstances
        );
      }

      {
        services.nginx = mkMerge [
          {
            enable = true;
            appendHttpConfig = ''
              map $http_cookie $cookie_backend {
                  default               default;
                  "~*EXCIMER_ENABLED="  excimer;
                  "~*XDEBUG_PROFILE="   excimer;
                  "~*XDEBUG_SESSION="   xdebug;
                  "~*XDEBUG_TRACE="     pcov;
                  "~*SPX_"              spx;
              }

              map $http_cookie $log_level {
                  default               warning;
                  "~*XDEBUG_TRACE="     debug;
              }

              map $http_cookie $log_stack_trace_enabled {
                  default               "";
                  "~*XDEBUG_TRACE="     true;
              }

              map $arg_SPX_UI_URI $arg_backend {
                  default               default;
                  "~.+"                 spx;
              }

              map $cookie_backend:$arg_backend:$instance $fastcgi_backend {
                  ${concatStringsSep "\n" (
                flatten (
                  mapAttrsToList (
                    name: _: [
                      "default:default:${name} unix:${config.services.phpfpm.pools."${name}-default".socket};"
                      "default:spx:${name} unix:${config.services.phpfpm.pools."${name}-spx".socket};"
                      "excimer:default:${name} unix:${config.services.phpfpm.pools."${name}-excimer".socket};"
                      "excimer:spx:${name} unix:${config.services.phpfpm.pools."${name}-excimer".socket};"
                      "xdebug:default:${name} unix:${config.services.phpfpm.pools."${name}-xdebug".socket};"
                      "xdebug:spx:${name} unix:${config.services.phpfpm.pools."${name}-xdebug".socket};"
                      "pcov:default:${name} unix:${config.services.phpfpm.pools."${name}-pcov".socket};"
                      "pcov:spx:${name} unix:${config.services.phpfpm.pools."${name}-pcov".socket};"
                      "spx:default:${name} unix:${config.services.phpfpm.pools."${name}-spx".socket};"
                      "spx:spx:${name} unix:${config.services.phpfpm.pools."${name}-spx".socket};"
                    ]
                  )
                  enabledInstances
                )
              )}
              }

              map $cookie_backend $sentry_sample_rate {
                  default "";
                  excimer "1.0";
              }
            '';
          }
          {
            virtualHosts = mkMerge (
              mapAttrsToList (
                name: opts: {
                  "${head opts.domains}" =
                    opts.virtualHost
                    // {
                      serverName = head opts.domains;
                      serverAliases = drop 1 opts.domains;
                      listen = mkDefault [
                        {
                          addr = config.project.address;
                          port =
                            if useDirectSsl
                            then config.services.nginx.defaultSSLListenPort
                            else config.services.nginx.defaultHTTPListenPort;
                          ssl = useDirectSsl;
                        }
                      ];
                      root = opts.publicDir;
                      extraConfig = mkDefault ''
                        charset UTF-8;
                        index index.php index.html;
                        keepalive_timeout ${opts.devTimeouts};
                        send_timeout ${opts.devTimeouts};
                        client_body_timeout ${opts.devTimeouts};
                        client_header_timeout ${opts.devTimeouts};
                        proxy_connect_timeout ${opts.devTimeouts};
                        proxy_read_timeout ${opts.devTimeouts};
                        proxy_send_timeout ${opts.devTimeouts};
                        fastcgi_connect_timeout ${opts.devTimeouts};
                        fastcgi_read_timeout ${opts.devTimeouts};
                        fastcgi_send_timeout ${opts.devTimeouts};
                        memcached_connect_timeout ${opts.devTimeouts};
                        memcached_read_timeout ${opts.devTimeouts};
                        memcached_send_timeout ${opts.devTimeouts};
                      '';
                      locations = {
                        "/".extraConfig = mkDefault ''
                          try_files $uri /index.php?$query_string;
                        '';

                        "/coverage/".extraConfig = mkDefault ''
                          alias ${opts.dataDir}/pcov/html/;
                          try_files $uri /index.html;
                        '';

                        "~ \\.php$".extraConfig = mkDefault ''
                          set $instance "${name}";
                          include ${nginx.package}/conf/fastcgi.conf;
                          include ${nginx.package}/conf/fastcgi_params;

                          fastcgi_buffering off;
                          fastcgi_index index.php;
                          fastcgi_split_path_info ^(.+\.php)(/.+)$;
                          fastcgi_param SERVER_NAME $http_host;
                          fastcgi_param SCRIPT_FILENAME $request_filename;
                          fastcgi_param PATH_INFO $fastcgi_path_info;

                          ${optionalString opts.devCors ''
                            fastcgi_hide_header 'Access-Control-Allow-Origin';
                            fastcgi_hide_header 'Access-Control-Allow-Credentials';
                            fastcgi_hide_header 'Access-Control-Allow-Headers';
                            add_header 'Access-Control-Allow-Origin' $http_origin always;
                            add_header 'Access-Control-Allow-Headers' $http_access_control_request_headers always;
                            add_header 'Access-Control-Allow-Credentials' 'true' always;
                            add_header 'Vary' 'Origin' always;
                          ''}

                          # pcov shenanigans
                          fastcgi_param NIX_CHIPS_DIR_DATA ${opts.dataDir};

                          # Per-request configuration
                          fastcgi_param INSTANCE ${name};
                          fastcgi_param FASTCGI_BACKEND $fastcgi_backend;
                          fastcgi_param LOG_LEVEL $log_level;
                          fastcgi_param LOG_STACK_TRACE_ENABLED $log_stack_trace_enabled;
                          fastcgi_param SENTRY_TRACES_SAMPLE_RATE $sentry_sample_rate;
                          fastcgi_param SENTRY_PROFILES_SAMPLE_RATE $sentry_sample_rate;

                          fastcgi_pass $fastcgi_backend;
                        '';
                      };
                    }
                    // optionalAttrs useDirectSsl {
                      onlySSL = true;
                      sslCertificate = config.programs.lego.certFile;
                      sslCertificateKey = config.programs.lego.keyFile;
                    };
                }
              )
              enabledInstances
            );
          }
        ];
      }

      (mkIf (config.project.proxy == "haproxy") {
        services.haproxy = {
          backends.nginx.servers = [
            {
              name = "nginx";
              address = "${config.project.address}:${toString config.services.nginx.defaultHTTPListenPort}";
            }
          ];
          virtualHosts = mkMerge (
            flatten (
              mapAttrsToList (
                name: opts:
                  imap0 (idx: domain: {
                    "php-${name}-${toString idx}" = {
                      host = domain;
                      backend = "nginx";
                    };
                  })
                  opts.domains
              )
              enabledInstances
            )
          );
        };
      })

      (mkIf (config.project.proxy == "traefik") {
        services.traefik = {
          routers = mkMerge (
            mapAttrsToList (name: opts: {
              "php-${name}" = {
                service = "nginx";
                priority = 1;
                rule = concatStringsSep " || " (map (d: "Host(`${d}`)") opts.domains);
              };
            })
            enabledInstances
          );
          services.nginx.loadBalancer.servers = [
            {url = "http://${config.project.address}:${toString config.services.nginx.defaultHTTPListenPort}";}
          ];
        };
      })

      {
        project.directories = mkMerge (
          mapAttrsToList (
            _: opts: {
              "${opts.runDir}".mode = "0775";
              "${opts.dataDir}".mode = "0750";
              "${opts.dataDir}/cache".mode = "0750";
              "${opts.dataDir}/spx".mode = "0750";
              "${opts.dataDir}/pcov/html".mode = "0750";
            }
          )
          enabledInstances
        );
      }

      (mkIf useDirectSsl {
        ports.allocations.nginx-ssl = {
          host = config.project.address;
          port = config.services.nginx.defaultSSLListenPort;
          owner = "nginx";
        };
      })

      {
        devShell.contents = flatten (
          mapAttrsToList (
            name: opts: let
              cliPhpEnv = cfg.phpEnv // opts.phpEnv;
              sharedUnsetKeys = builtins.attrNames (filterAttrs (_: v: v == "") cfg.sharedEnv);
              cliUnsetKeys = builtins.attrNames (filterAttrs (_: v: v == "") (cfg.sharedEnv // cliPhpEnv));
              cliEnvFileArgs = concatMapStringsSep " " (f: escapeShellArg (resolveEnvFilePath f)) opts.envFiles;
              seedSharedUnsetEntries =
                concatMapStringsSep "\n" (
                  k: "__chips_cli_env_unset[${escapeShellArg k}]=1"
                )
                sharedUnsetKeys;
              cliEnvPrefix = concatStringsSep "\n" (
                ["unset CHIPS_PHP_UNSET_KEYS CHIPS_CLI_PHP_UNSET_KEYS"]
                ++ (mapAttrsToList (
                    k: v:
                      if v == ""
                      then "unset ${k}"
                      else "export ${k}=${escapeShellArg (envValueToStr v)}"
                  )
                  cfg.sharedEnv)
                ++ (optional (opts.envFiles != []) ''
                  declare -A __chips_cli_env_set=()
                  declare -A __chips_cli_env_unset=()
                  ${seedSharedUnsetEntries}
                  __chips_cli_env_tmp="$(${pkgs.coreutils}/bin/mktemp)"
                  trap '${pkgs.coreutils}/bin/rm -f "$__chips_cli_env_tmp"' EXIT
                  ${pkgs.coreutils}/bin/env -i ${pkgs.bash}/bin/bash -c '
                    set -e
                    unset PWD OLDPWD _ PATH
                    while [ "$#" -gt 0 ]; do
                      if [ -f "$1" ]; then
                        set -a
                        { source "$1"; } >&2
                        set +a
                      fi
                      shift
                    done
                    exec ${pkgs.coreutils}/bin/env -u SHLVL -0
                  ' _ ${cliEnvFileArgs} > "$__chips_cli_env_tmp" || exit $?

                  while IFS= read -r -d "" __chips_cli_env_entry; do
                    [[ "$__chips_cli_env_entry" == *=* ]] || continue
                    __chips_cli_env_k="''${__chips_cli_env_entry%%=*}"
                    __chips_cli_env_v="''${__chips_cli_env_entry#*=}"
                    [[ "$__chips_cli_env_k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
                    [[ "$__chips_cli_env_k" == CHIPS_PHP_UNSET_KEYS || "$__chips_cli_env_k" == CHIPS_CLI_PHP_UNSET_KEYS ]] && continue
                    if [ -z "$__chips_cli_env_v" ]; then
                      __chips_cli_env_unset["$__chips_cli_env_k"]=1
                      unset '__chips_cli_env_set[$__chips_cli_env_k]'
                    else
                      __chips_cli_env_set["$__chips_cli_env_k"]="$__chips_cli_env_v"
                      unset '__chips_cli_env_unset[$__chips_cli_env_k]'
                    fi
                  done < "$__chips_cli_env_tmp"
                  ${pkgs.coreutils}/bin/rm -f "$__chips_cli_env_tmp"
                  trap - EXIT

                  for __chips_cli_env_k in "''${!__chips_cli_env_set[@]}"; do
                    export "$__chips_cli_env_k=''${__chips_cli_env_set[$__chips_cli_env_k]}"
                  done
                '')
                ++ (mapAttrsToList (
                    k: v:
                      if v == ""
                      then
                        "unset ${k}"
                        + optionalString (opts.envFiles != []) "\n__chips_cli_env_unset[${escapeShellArg k}]=1"
                      else
                        "export ${k}=${escapeShellArg (envValueToStr v)}"
                        + optionalString (opts.envFiles != []) "\nunset '__chips_cli_env_unset[${escapeShellArg k}]'"
                  )
                  cliPhpEnv)
                ++ (
                  if opts.envFiles != []
                  then [
                    ''
                      if [ "''${#__chips_cli_env_unset[@]}" -gt 0 ]; then
                        for __chips_cli_env_uk in "''${!__chips_cli_env_unset[@]}"; do
                          unset "$__chips_cli_env_uk"
                        done
                        ${optionalString (!(cliPhpEnv ? CHIPS_PHP_UNSET_KEYS)) ''
                        __chips_cli_env_list=("''${!__chips_cli_env_unset[@]}")
                        export CHIPS_PHP_UNSET_KEYS="$(
                          IFS=,
                          printf '%s' "''${__chips_cli_env_list[*]}"
                        )"
                      ''}
                      fi
                      unset __chips_cli_env_tmp __chips_cli_env_set __chips_cli_env_unset __chips_cli_env_list __chips_cli_env_entry __chips_cli_env_k __chips_cli_env_v __chips_cli_env_uk
                    ''
                  ]
                  else
                    (optional (cliUnsetKeys != [] && !(cliPhpEnv ? CHIPS_PHP_UNSET_KEYS))
                      "export CHIPS_PHP_UNSET_KEYS=${escapeShellArg (concatStringsSep "," cliUnsetKeys)}")
                )
              );
              parsedIni = extractAutoPrepend opts.php.extraConfig;

              mkPcovScripts =
                if config.services.phpfpm.pools ? "${name}-pcov"
                then [
                  (writeBashBin "php-pcov-${name}" ''
                    ${cliEnvPrefix}
                    exec ${config.services.phpfpm.pools."${name}-pcov".phpPackage}/bin/php "$@"
                  '')
                  (writeBashBin "pcov-report-${name}" ''
                    ${cliEnvPrefix}
                    cd ${escapeShellArg projectDirOrDot}
                    exec ${config.services.phpfpm.pools."${name}-pcov".phpPackage}/bin/php -d pcov.enabled=1 vendor/bin/phpunit --coverage-html ${escapeShellArg "${opts.dataDir}/pcov/html"} "$@"
                  '')
                ]
                else [];

              mkExcimerScripts =
                if config.services.phpfpm.pools ? "${name}-excimer"
                then let
                  php-eximer-entry = writeText "php-eximer-entry-${name}.php" ''
                    <?php
                    ${optionalString (cfg.sharedEnv != {}) "require_once '${escapePhpSingle "${sharedEnvPrepend}"}';"}
                    ${concatMapStringsSep "\n" renderPhpPrependRequire parsedIni.prependFiles}
                    (function () {
                      if (isset($_ENV['SENTRY_DSN']) && $_ENV['SENTRY_DSN']) {
                        require_once './vendor/autoload.php';
                        \Sentry\init([
                            'dsn' => $_ENV['SENTRY_DSN'],
                            'traces_sample_rate' => (float) $_ENV['SENTRY_TRACES_SAMPLE_RATE'],
                            'profiles_sample_rate' => (float) $_ENV['SENTRY_PROFILES_SAMPLE_RATE'],
                            'environment' => $_ENV['SENTRY_ENVIRONMENT'],
                        ]);
                        $name = implode('.', array_slice($_SERVER['argv'] ?? ['unknown'], 0, 2));
                        $name = str_replace(':', '.', $name);
                        $tx = \Sentry\startTransaction(new \Sentry\Tracing\TransactionContext($name));
                        register_shutdown_function(fn () => $tx->finish());
                      }
                    })();
                  '';
                in [
                  (writeBashBin "php-excimer-${name}" ''
                    ${cliEnvPrefix}
                    exec ${config.services.phpfpm.pools."${name}-excimer".phpPackage}/bin/php -d auto_prepend_file=${php-eximer-entry} "$@"
                  '')
                ]
                else [];
            in
              mkPcovScripts ++ mkExcimerScripts
          )
          enabledInstances
        );
      }
    ]))
  ];
}
