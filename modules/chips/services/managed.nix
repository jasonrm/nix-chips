{
  config,
  lib,
  ...
}: let
  inherit (import ./_helpers.nix lib) ifThen opt urlScheme;
  inherit (lib) attrValues concatLists concatStringsSep filter filterAttrs head imap0 length mapAttrs mapAttrsToList mkDefault mkEnableOption mkIf mkMerge mkOption optional optionalAttrs splitString types zipAttrs;
  topConfig = config;
  cfg = config.services.managed;
  enabled = filterAttrs (_: s: s.enable) cfg;

  resolveHost = n: r: ifThen (r.host != null) r.host "${ifThen (r.subdomain != null) r.subdomain n}.${config.project.domainSuffix}";
  resolvePort = s: r: ifThen (builtins.isInt r.port) r.port (s.ports.${r.port} or 0);
  routeUrl = n: s: r: let
    path = ifThen (builtins.isAttrs r.adminLink) r.adminLink.path "/";
  in
    ifThen (config.project.proxy == "none")
    "${ifThen (r.protocol == "https") "https" "http"}://${config.project.address}:${toString (resolvePort s r)}${path}"
    "${urlScheme config}://${resolveHost n r}${path}";
  hasMatch = r: r.match.header != {} || r.match.cookie != {} || r.match.pathPrefix != null;
  cmdBin = c: let p = ifThen (builtins.isList c) c (filter (x: x != "") (splitString " " c)); in ifThen (c == null || p == []) null (head p);

  entries = concatLists (mapAttrsToList (n: s:
    imap0 (i: r: {
      name = n;
      svc = s;
      route = r;
      backend = ifThen (length s.routes == 1) n "${n}-${toString i}";
      host = resolveHost n r;
      port = resolvePort s r;
    })
    s.routes)
  enabled);
  httpEntries = filter (e: e.route.protocol != "tcp") entries;
  traefikRule = h: r: concatStringsSep " && " (["Host(`${h}`)"] ++ optional (r.match.pathPrefix != null) "PathPrefix(`${r.match.pathPrefix}`)" ++ mapAttrsToList (k: v: "Header(`${k}`, `${v}`)") r.match.header ++ mapAttrsToList (k: v: "HeadersRegexp(`Cookie`, `(?:^|;\\s*)${k}=${v}(?:;|$)`)") r.match.cookie);

  sub = opts: types.submodule {options = opts;};
  readinessT = with types;
    sub {
      tcp = opt (nullOr str) null;
      http = opt (nullOr str) null;
      cmd = opt (nullOr str) null;
      timeout = opt str "120s";
    };
  restartT = with types;
    sub {
      maxRestarts = opt ints.positive 3;
      windowSeconds = opt ints.positive 60;
      pauseSeconds = opt ints.unsigned 5;
    };
  routeT = with types;
    sub {
      subdomain = opt (nullOr str) null;
      host = opt (nullOr str) null;
      port = mkOption {type = either str types.port;};
      protocol = opt (enum ["http" "https" "tcp"]) "http";
      match = {
        header = opt (attrsOf str) {};
        cookie = opt (attrsOf str) {};
        pathPrefix = opt (nullOr str) null;
      };
      responseHeaders = opt (attrsOf str) {};
      backendExtraConfig = opt lines "";
      adminLink =
        opt (nullOr (either bool (sub {
          name = mkOption {type = str;};
          path = opt str "/";
        })))
        null;
    };
in {
  options.services.managed = opt (types.attrsOf (types.submodule ({
    name,
    config,
    ...
  }: {
    options = with types; {
      enable = mkEnableOption "managed service ${name}";
      command = opt (nullOr (either str (listOf str))) null;
      workingDirectory = opt (nullOr str) null;
      env = opt (attrsOf str) {};
      envFiles = opt (listOf (either path str)) [];
      dirs = opt (attrsOf (sub {mode = opt str "0755";})) {};
      ports = opt (attrsOf port) {};
      readiness = opt (nullOr readinessT) null;
      dependsOn = opt (listOf str) [];
      restartPolicy = opt (nullOr restartT) null;
      profiles = opt (listOf str) [];
      autostart = opt bool (!(builtins.any (ms: builtins.elem name ms) (attrValues topConfig.project.profiles)) && config.profiles == []);
      routes = opt (listOf routeT) [];
      runtimeEnv = opt (attrsOf str) {};
      supervisord = opt attrs {};
    };
  }))) {};

  config = mkIf (enabled != {}) (mkMerge [
    {
      assertions =
        mapAttrsToList (n: s: {
          assertion = s.profiles == [] || s.command != null;
          message = "services.managed.${n}.profiles cannot be set when command is null.";
        })
        enabled
        ++ concatLists (mapAttrsToList (n: s:
          map (r: {
            assertion = builtins.isInt r.port || (s.ports ? ${r.port});
            message = "services.managed.${n}.routes references unknown named port '${toString r.port}'.";
          })
          s.routes)
        enabled);
      project.directories = mkMerge (mapAttrsToList (_: s: s.dirs) enabled);
      ports.allocations = mkMerge (concatLists (mapAttrsToList (n: s:
        mapAttrsToList (pn: pv: {
          "managed-${n}-${pn}" = {
            port = pv;
            host = config.project.address;
            owner = "services.managed.${n}.${pn}";
          };
        })
        s.ports)
      enabled));
      programs.supervisord.programs = mapAttrs (_: s:
        mkMerge [
          {
            autostart = mkDefault s.autostart;
            inherit (s) command;
          }
          (optionalAttrs (s.env != {}) {environment = s.env;})
          (optionalAttrs (s.envFiles != []) {inherit (s) envFiles;})
          (optionalAttrs (s.workingDirectory != null) {directory = s.workingDirectory;})
          (optionalAttrs (s.dependsOn != []) {depends_on = s.dependsOn;})
          (optionalAttrs (s.readiness != null) {inherit (s) readiness;})
          (optionalAttrs (s.restartPolicy != null) {inherit (s) restartPolicy;})
          s.supervisord
        ]) (filterAttrs (_: s: s.command != null) enabled);
      project.profiles = zipAttrs (concatLists (mapAttrsToList (n: s: map (p: {${p} = n;}) s.profiles) (filterAttrs (_: s: s.profiles != []) enabled)));
      project.admin.links = concatLists (mapAttrsToList (n: s:
        concatLists (map (r:
          ifThen (r.adminLink == null || r.adminLink == false || r.protocol == "tcp") [] [
            {
              name = ifThen (builtins.isBool r.adminLink) n r.adminLink.name;
              url = routeUrl n s r;
            }
          ])
        s.routes))
      enabled);
      devShell.env = mkMerge (mapAttrsToList (_: s: mapAttrs (_: mkDefault) s.runtimeEnv) enabled);
      services.phpfpm.extraPhpEnv = mkMerge (mapAttrsToList (_: s: s.runtimeEnv) enabled);
      programs.supervisord.serviceMetadata =
        mapAttrs (n: s: let
          urls = map (r: routeUrl n s r) (filter (r: r.protocol != "tcp") s.routes);
          pv = attrValues s.ports;
        in {
          bin = mkDefault (cmdBin s.command);
          endpoint = mkDefault (ifThen (urls != []) (head urls) (ifThen (pv != []) "${config.project.address}:${toString (head pv)}" null));
          inherit (s) ports;
          inherit urls;
        })
        enabled;
    }
    (mkIf (config.project.proxy == "haproxy") {
      services.haproxy = {
        backends = mkMerge (map (e: {
            ${e.backend} = {
              mode = ifThen (e.route.protocol == "tcp") "tcp" "http";
              servers = [
                {
                  name = e.backend;
                  address = "${config.project.address}:${toString e.port}";
                  ssl = e.route.protocol == "https";
                }
              ];
              inherit (e.route) responseHeaders;
              extraConfig = e.route.backendExtraConfig;
            };
          })
          entries);
        virtualHosts = mkMerge (map (e: {${e.backend} = {inherit (e) host backend;};}) (filter (e: !(hasMatch e.route)) httpEntries));
        routes = mkMerge (map (e: {
          ${e.backend} = {
            inherit (e) host backend;
            priority = 100;
            match = {inherit (e.route.match) header cookie pathPrefix;};
          };
        }) (filter (e: hasMatch e.route) httpEntries));
      };
    })
    (mkIf (config.project.proxy == "traefik") {
      services.traefik = {
        services = mkMerge (map (e: {${e.backend}.loadBalancer.servers = [{url = "${ifThen (e.route.protocol == "https") "https" "http"}://${config.project.address}:${toString e.port}";}];}) httpEntries);
        middlewares = mkMerge (map (e: {"${e.backend}-headers".headers.customResponseHeaders = e.route.responseHeaders;}) (filter (e: e.route.responseHeaders != {}) httpEntries));
        routers = mkMerge (map (e: {
            ${e.backend} =
              {
                service = e.backend;
                rule = traefikRule e.host e.route;
              }
              // optionalAttrs (e.route.responseHeaders != {}) {middlewares = ["${e.backend}-headers"];} // optionalAttrs (hasMatch e.route) {priority = 100;};
          })
          httpEntries);
      };
    })
  ]);
}
