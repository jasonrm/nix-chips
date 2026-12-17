{
  config,
  lib,
  ...
}: let
  inherit
    (lib)
    attrValues
    concatLists
    concatStringsSep
    filter
    filterAttrs
    head
    imap0
    length
    mapAttrs
    mapAttrs'
    mapAttrsToList
    mkDefault
    mkEnableOption
    mkIf
    mkMerge
    mkOption
    nameValuePair
    optional
    optionalAttrs
    splitString
    types
    zipAttrs
    ;

  topConfig = config;
  cfg = config.services.managed;
  enabledServices = filterAttrs (_: svc: svc.enable) cfg;
  supervisedServices = filterAttrs (_: svc: svc.command != null) enabledServices;
  profileServices = filterAttrs (_: svc: svc.profiles != []) enabledServices;

  resolveHost = name: route:
    if route.host != null
    then route.host
    else if route.subdomain != null
    then "${route.subdomain}.${config.project.domainSuffix}"
    else "${name}.${config.project.domainSuffix}";

  resolvePort = svc: route:
    if builtins.isInt route.port
    then route.port
    else svc.ports.${route.port} or 0;

  routeBackendName = name: routes: idx:
    if length routes == 1
    then name
    else "${name}-${toString idx}";

  proxyScheme =
    if config.project.proxy == "haproxy"
    then
      if config.services.haproxy.frontends.https.enable
      then "https"
      else "http"
    else if config.project.proxy == "traefik"
    then
      if config.services.traefik.enableHttps
      then "https"
      else "http"
    else null;

  routeUrl = name: svc: route: let
    host = resolveHost name route;
    port = resolvePort svc route;
    path =
      if builtins.isAttrs route.adminLink
      then route.adminLink.path
      else "/";
  in
    if config.project.proxy == "none"
    then "${
      if route.protocol == "https"
      then "https"
      else "http"
    }://${config.project.address}:${toString port}${path}"
    else "${proxyScheme}://${host}${path}";

  routeHasMatchers = route:
    route.match.header
    != {}
    || route.match.cookie != {}
    || route.match.pathPrefix != null;

  commandBin = cmd:
    if cmd == null
    then null
    else if builtins.isList cmd
    then
      if cmd == []
      then null
      else builtins.head cmd
    else let
      parts = filter (p: p != "") (splitString " " cmd);
    in
      if parts == []
      then null
      else head parts;

  haproxyRouteEntries = concatLists (
    mapAttrsToList (
      name: svc:
        imap0 (
          idx: route: {
            inherit name svc idx route;
            backendName = routeBackendName name svc.routes idx;
            host = resolveHost name route;
            port = resolvePort svc route;
          }
        )
        svc.routes
    )
    enabledServices
  );

  traefikRuleFor = host: route: let
    headerTerms = mapAttrsToList (k: v: "Header(`${k}`, `${v}`)") route.match.header;
    cookieTerms = mapAttrsToList (k: v: "HeadersRegexp(`Cookie`, `(?:^|;\\s*)${k}=${v}(?:;|$)`)") route.match.cookie;
    pathTerm = optional (route.match.pathPrefix != null) "PathPrefix(`${route.match.pathPrefix}`)";
  in
    concatStringsSep " && " (["Host(`${host}`)"] ++ pathTerm ++ headerTerms ++ cookieTerms);

  profileAssertions =
    mapAttrsToList (name: svc: {
      assertion = svc.profiles == [] || svc.command != null;
      message = "services.managed.${name}.profiles cannot be set when command is null.";
    })
    enabledServices;

  portAssertions = concatLists (
    mapAttrsToList (
      name: svc:
        map (route: {
          assertion = builtins.isInt route.port || (svc.ports ? ${route.port});
          message = "services.managed.${name}.routes references unknown named port '${toString route.port}'.";
        })
        svc.routes
    )
    enabledServices
  );
in {
  options.services.managed = mkOption {
    type = types.attrsOf (types.submodule ({
      name,
      config,
      ...
    }: {
      options = with types; {
        enable = mkEnableOption "managed service ${name}";
        command = mkOption {
          type = nullOr (either str (listOf str));
          default = null;
        };
        workingDirectory = mkOption {
          type = nullOr str;
          default = null;
        };
        env = mkOption {
          type = attrsOf str;
          default = {};
        };
        envFiles = mkOption {
          type = listOf (either path str);
          default = [];
        };
        dirs = mkOption {
          type = attrsOf (submodule {
            options.mode = mkOption {
              type = str;
              default = "0755";
            };
          });
          default = {};
        };
        ports = mkOption {
          type = attrsOf port;
          default = {};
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
        dependsOn = mkOption {
          type = listOf str;
          default = [];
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
        profiles = mkOption {
          type = listOf str;
          default = [];
        };
        autostart = mkOption {
          type = bool;
          default =
            !(builtins.any (members: builtins.elem name members) (attrValues topConfig.project.profiles))
            && config.profiles == [];
        };
        routes = mkOption {
          type = listOf (submodule {
            options = {
              subdomain = mkOption {
                type = nullOr str;
                default = null;
              };
              host = mkOption {
                type = nullOr str;
                default = null;
              };
              port = mkOption {
                type = either str types.port;
              };
              protocol = mkOption {
                type = enum ["http" "https" "tcp"];
                default = "http";
              };
              match = {
                header = mkOption {
                  type = attrsOf str;
                  default = {};
                };
                cookie = mkOption {
                  type = attrsOf str;
                  default = {};
                };
                pathPrefix = mkOption {
                  type = nullOr str;
                  default = null;
                };
              };
              responseHeaders = mkOption {
                type = attrsOf str;
                default = {};
              };
              backendExtraConfig = mkOption {
                type = lines;
                default = "";
              };
              adminLink = mkOption {
                type = nullOr (either bool (submodule {
                  options = {
                    name = mkOption {type = str;};
                    path = mkOption {
                      type = str;
                      default = "/";
                    };
                  };
                }));
                default = null;
              };
            };
          });
          default = [];
        };
        runtimeEnv = mkOption {
          type = attrsOf str;
          default = {};
        };
        supervisord = mkOption {
          type = attrs;
          default = {};
        };
      };
    }));
    default = {};
  };

  config = mkIf (enabledServices != {}) (mkMerge [
    {
      assertions = profileAssertions ++ portAssertions;

      project.directories = mkMerge (mapAttrsToList (_: svc: svc.dirs) enabledServices);

      ports.allocations = mkMerge (
        concatLists (
          mapAttrsToList (
            name: svc:
              mapAttrsToList (portName: portVal: {
                "managed-${name}-${portName}" = {
                  port = portVal;
                  host = config.project.address;
                  owner = "services.managed.${name}.${portName}";
                };
              })
              svc.ports
          )
          enabledServices
        )
      );

      programs.supervisord.programs =
        mapAttrs (
          _: svc:
            mkMerge [
              {
                autostart = mkDefault svc.autostart;
                command = svc.command;
              }
              (optionalAttrs (svc.env != {}) {environment = svc.env;})
              (optionalAttrs (svc.envFiles != []) {envFiles = svc.envFiles;})
              (optionalAttrs (svc.workingDirectory != null) {directory = svc.workingDirectory;})
              (optionalAttrs (svc.dependsOn != []) {depends_on = svc.dependsOn;})
              (optionalAttrs (svc.readiness != null) {readiness = svc.readiness;})
              (optionalAttrs (svc.restartPolicy != null) {restartPolicy = svc.restartPolicy;})
              svc.supervisord
            ]
        )
        supervisedServices;

      project.profiles = zipAttrs (
        concatLists (
          mapAttrsToList (
            name: svc: map (profile: {${profile} = name;}) svc.profiles
          )
          profileServices
        )
      );

      project.admin.links = concatLists (
        mapAttrsToList (
          name: svc:
            concatLists (
              map (
                route:
                  if route.adminLink == null || route.adminLink == false || route.protocol == "tcp"
                  then []
                  else [
                    {
                      name =
                        if builtins.isBool route.adminLink
                        then name
                        else route.adminLink.name;
                      url = routeUrl name svc route;
                    }
                  ]
              )
              svc.routes
            )
        )
        enabledServices
      );

      devShell.env = mkMerge (
        mapAttrsToList (_: svc: mapAttrs (_: mkDefault) svc.runtimeEnv) enabledServices
      );

      services.phpfpm.extraPhpEnv = mkMerge (
        mapAttrsToList (_: svc: svc.runtimeEnv) enabledServices
      );

      programs.supervisord.serviceMetadata =
        mapAttrs (
          name: svc: let
            urls = map (route: routeUrl name svc route) (filter (r: r.protocol != "tcp") svc.routes);
            portVals = attrValues svc.ports;
          in {
            bin = mkDefault (commandBin svc.command);
            endpoint = mkDefault (
              if urls != []
              then head urls
              else if portVals != []
              then "${config.project.address}:${toString (head portVals)}"
              else null
            );
            ports = svc.ports;
            inherit urls;
          }
        )
        enabledServices;
    }

    (mkIf (config.project.proxy == "haproxy") {
      services.haproxy = {
        backends = mkMerge (
          map (entry: {
            ${entry.backendName} = {
              mode =
                if entry.route.protocol == "tcp"
                then "tcp"
                else "http";
              servers = [
                {
                  name = entry.backendName;
                  address = "${config.project.address}:${toString entry.port}";
                  ssl = entry.route.protocol == "https";
                }
              ];
              responseHeaders = entry.route.responseHeaders;
              extraConfig = entry.route.backendExtraConfig;
            };
          })
          haproxyRouteEntries
        );

        virtualHosts = mkMerge (
          map (entry: {
            ${entry.backendName} = {
              host = entry.host;
              backend = entry.backendName;
            };
          }) (filter (e: e.route.protocol != "tcp" && !(routeHasMatchers e.route)) haproxyRouteEntries)
        );

        routes = mkMerge (
          map (entry: {
            ${entry.backendName} = {
              host = entry.host;
              backend = entry.backendName;
              priority = 100;
              match = {
                inherit (entry.route.match) header cookie pathPrefix;
              };
            };
          }) (filter (e: e.route.protocol != "tcp" && routeHasMatchers e.route) haproxyRouteEntries)
        );
      };
    })

    (mkIf (config.project.proxy == "traefik") {
      services.traefik = {
        services = mkMerge (
          map (entry: {
            ${entry.backendName}.loadBalancer.servers = [
              {
                url = "${
                  if entry.route.protocol == "https"
                  then "https"
                  else "http"
                }://${config.project.address}:${toString entry.port}";
              }
            ];
          }) (filter (e: e.route.protocol != "tcp") haproxyRouteEntries)
        );

        middlewares = mkMerge (
          map (entry: {
            "${entry.backendName}-headers".headers.customResponseHeaders = entry.route.responseHeaders;
          }) (filter (e: e.route.protocol != "tcp" && e.route.responseHeaders != {}) haproxyRouteEntries)
        );

        routers = mkMerge (
          map (entry: {
            ${entry.backendName} =
              {
                service = entry.backendName;
                rule = traefikRuleFor entry.host entry.route;
              }
              // optionalAttrs (entry.route.responseHeaders != {}) {
                middlewares = ["${entry.backendName}-headers"];
              }
              // optionalAttrs (routeHasMatchers entry.route) {
                priority = 100;
              };
          }) (filter (e: e.route.protocol != "tcp") haproxyRouteEntries)
        );
      };
    })
  ]);
}
