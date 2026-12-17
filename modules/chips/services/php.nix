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
    concatStringsSep
    drop
    escapeShellArg
    filterAttrs
    flatten
    foldl
    head
    imap0
    mapAttrs
    mapAttrsToList
    mkBefore
    mkDefault
    mkEnableOption
    mkIf
    mkMerge
    mkOption
    optional
    optionalAttrs
    optionalString
    replaceStrings
    types
    ;
  inherit (pkgs) writeText;
  inherit (pkgs.writers) writeBashBin;

  cfg = config.services.php;
  enabledInstances = filterAttrs (_: instance: instance.enable) cfg.instances;
  isAnyInstanceEnabled = foldl (x: y: x || y) false (mapAttrsToList (_: instance: instance.enable) cfg.instances);

  nginx = config.services.nginx;
  projectDirOrDot =
    if config.dir.project != null
    then config.dir.project
    else ".";

  escapePhpSingle = s: replaceStrings ["\\" "'"] ["\\\\" "\\'"] s;

  sharedEnvPrepend = writeText "chips-php-shared-env.php" ''
    <?php
    ${concatStringsSep "\n" (
      mapAttrsToList (k: v: let
        ek = escapePhpSingle k;
        ev = escapePhpSingle v;
      in ''
        if (!isset($_ENV['${ek}']) || $_ENV['${ek}'] === ''') {
            $_ENV['${ek}'] = '${ev}';
        }
        if (!isset($_SERVER['${ek}']) || $_SERVER['${ek}'] === ''') {
            $_SERVER['${ek}'] = '${ev}';
        }
        if (getenv('${ek}') === false || getenv('${ek}') === ''') {
            putenv('${ek}=${ev}');
        }
      '')
      cfg.sharedEnv
    )}
  '';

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
        type = listOf path;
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
    (mkIf (cfg.sharedEnv != {}) {
      services.phpfpm.extraPhpEnv = cfg.sharedEnv;
      devShell.env = mapAttrs (_: mkDefault) cfg.sharedEnv;
      programs.php.extraConfig = mkIf config.programs.php.enable (
        mkBefore ''
          auto_prepend_file=${sharedEnvPrepend}
        ''
      );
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

              mkPool = variant: {
                extraConfig,
                extensions ? null,
                extraSettings ? {},
                ondemand ? true,
              }: {
                user = cfg.user;
                group = cfg.group;
                phpPackage = opts.php.pkg.buildEnv {
                  extraConfig =
                    optionalString (cfg.sharedEnv != {}) ''
                      auto_prepend_file=${sharedEnvPrepend}
                    ''
                    + extraConfig;
                  extensions =
                    if extensions == null
                    then opts.php.extensions
                    else extensions;
                };
                inherit phpEnv;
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
                          port = config.services.nginx.defaultHTTPListenPort;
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
                    // optionalAttrs (config.project.proxy == "none" && config.programs.lego.enable) {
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

      {
        devShell.contents = flatten (
          mapAttrsToList (
            name: opts: let
              mkPcovScripts =
                if config.services.phpfpm.pools ? "${name}-pcov"
                then [
                  (writeBashBin "php-pcov-${name}" ''
                    exec ${config.services.phpfpm.pools."${name}-pcov".phpPackage}/bin/php "$@"
                  '')
                  (writeBashBin "pcov-report-${name}" ''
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
