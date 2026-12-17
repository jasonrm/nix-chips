{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit
    (lib)
    concatMapStringsSep
    concatStringsSep
    escape
    filterAttrs
    imap0
    mapAttrsToList
    mkDefault
    mkEnableOption
    mkIf
    mkMerge
    mkOption
    mkPackageOption
    optional
    optionalAttrs
    optionalString
    removePrefix
    replaceStrings
    sort
    types
    unique
    ;

  cfg = config.services.haproxy;
  legoCfg = config.programs.lego;
  pemFile = "${config.dir.data}/haproxy.pem";
  pemDirectory = "${config.dir.data}/haproxy-certs";
  tlsCertPath =
    if legoCfg.enable
    then cfg.pemDirectory
    else cfg.pemFile;

  fallbackCandidates = unique (
    (
      if legoCfg.domains != []
      then [(removePrefix "*." (builtins.head legoCfg.domains))]
      else []
    )
    ++ [config.project.domainSuffix]
  );
  fallbackApex = builtins.head fallbackCandidates;
  fallbackSans = concatMapStringsSep "," (d: "DNS:${d},DNS:*.${d}") fallbackCandidates;

  sanitizeAcl = name: replaceStrings ["-" "." "/" ":" " "] ["_" "_" "_" "_" "_"] name;

  hasStructured =
    cfg.virtualHosts
    != {}
    || cfg.routes != {}
    || cfg.backends != {}
    || cfg.defaultBackend != null;

  renderRoute = frontendName: name: route: let
    prefix = "rt_${sanitizeAcl name}";
    headerList = mapAttrsToList (k: v: {inherit k v;}) route.match.header;
    cookieList = mapAttrsToList (k: v: {inherit k v;}) route.match.cookie;

    hostAcl = optional (route.host != null) "  acl ${prefix}_host hdr(host),field(1,:) -i ${route.host}";
    pathPrefixAcl = optional (route.match.pathPrefix != null) "  acl ${prefix}_pathprefix path_beg ${route.match.pathPrefix}";
    pathExactAcls = imap0 (i: p: "  acl ${prefix}_pathex_${toString i} path ${p}") route.pathExact;
    pathBegAcls = imap0 (i: p: "  acl ${prefix}_pathbeg_${toString i} path_beg ${p}") route.pathBeg;
    headerAcls = imap0 (i: h: "  acl ${prefix}_hdr_${toString i} hdr(${h.k}) -i ${h.v}") headerList;
    cookieAcls = imap0 (i: c: "  acl ${prefix}_cook_${toString i} cook(${c.k}) -i ${c.v}") cookieList;

    pathExactConds = imap0 (i: _: "${prefix}_pathex_${toString i}") route.pathExact;
    pathBegConds = imap0 (i: _: "${prefix}_pathbeg_${toString i}") route.pathBeg;

    andConditions =
      (optional (route.host != null) "${prefix}_host")
      ++ (optional (route.match.pathPrefix != null) "${prefix}_pathprefix")
      ++ (imap0 (i: _: "${prefix}_hdr_${toString i}") headerList)
      ++ (imap0 (i: _: "${prefix}_cook_${toString i}") cookieList)
      ++ route.extraConditions;

    orPathConditions = pathExactConds ++ pathBegConds;

    aclLines =
      (optional (route.extraAcls != "") "  ${replaceStrings ["\n"] ["\n  "] route.extraAcls}")
      ++ hostAcl
      ++ pathPrefixAcl
      ++ pathExactAcls
      ++ pathBegAcls
      ++ headerAcls
      ++ cookieAcls;

    ruleStatements =
      if orPathConditions == []
      then let
        condStr = concatStringsSep " " andConditions;
        ifClause = optionalString (condStr != "") " if ${condStr}";
        originGuard =
          if route.allowedOrigins == []
          then []
          else [
            "  acl ${prefix}_has_origin hdr(origin) -m found"
            "  acl ${prefix}_valid_origin hdr(origin) -i ${concatStringsSep " " route.allowedOrigins}"
            "  http-request deny status 403 if ${concatStringsSep " " (andConditions ++ ["${prefix}_has_origin" "!${prefix}_valid_origin"])}"
          ];
      in
        originGuard
        ++ optional (route.responseHeaders != {}) "  http-request set-var(txn.chips_route) str(${name})${ifClause}"
        ++ ["  use_backend ${route.backend}${ifClause}"]
      else let
        originAcls =
          if route.allowedOrigins == []
          then []
          else [
            "  acl ${prefix}_has_origin hdr(origin) -m found"
            "  acl ${prefix}_valid_origin hdr(origin) -i ${concatStringsSep " " route.allowedOrigins}"
          ];
        perPathRules =
          concatMapStringsSep "\n" (
            pathCond: let
              condStr = concatStringsSep " " (andConditions ++ [pathCond]);
              denyLine = optionalString (route.allowedOrigins != []) "  http-request deny status 403 if ${condStr} ${prefix}_has_origin !${prefix}_valid_origin\n";
              varLine = optionalString (route.responseHeaders != {}) "  http-request set-var(txn.chips_route) str(${name}) if ${condStr}\n";
            in "${denyLine}${varLine}  use_backend ${route.backend} if ${condStr}"
          )
          orPathConditions;
      in
        originAcls ++ [perPathRules];

    responseHeaderLines =
      if route.responseHeaders == {}
      then []
      else
        mapAttrsToList (
          k: v: ''http-response set-header ${k} "${escape ["\"" "\\"] v}" if { var(txn.chips_route) -m str ${name} }''
        )
        route.responseHeaders;
  in {
    inherit frontendName;
    lines =
      aclLines
      ++ (
        if builtins.isList ruleStatements
        then ruleStatements
        else [ruleStatements]
      )
      ++ responseHeaderLines;
  };

  sortedRouteEntries = frontendName:
    sort (
      a: b:
        if a.value.priority != b.value.priority
        then a.value.priority < b.value.priority
        else a.name < b.name
    ) (
      mapAttrsToList (name: value: {inherit name value;}) (
        filterAttrs (_: r: r.frontend == frontendName) cfg.routes
      )
    );

  renderRoutesFor = frontendName:
    concatMapStringsSep "\n" (
      entry: concatStringsSep "\n" (renderRoute frontendName entry.name entry.value).lines
    ) (sortedRouteEntries frontendName);

  vhostsFor = frontendName: filterAttrs (_: vh: vh.frontend == frontendName) cfg.virtualHosts;

  aclsFor = frontendName:
    mapAttrsToList (
      name: vh: "  acl host_${sanitizeAcl name} hdr(host),field(1,:) -i ${vh.host}"
    ) (vhostsFor frontendName);

  useBackendsFor = frontendName:
    mapAttrsToList (
      name: vh: "  use_backend ${vh.backend} if host_${sanitizeAcl name}"
    ) (vhostsFor frontendName);

  renderServer = s:
    "  server ${s.name} ${s.address}"
    + optionalString s.ssl " ssl verify none";

  renderBackend = name: be: let
    respHeaders = mapAttrsToList (k: v: ''http-response set-header ${k} "${escape ["\"" "\\"] v}"'') be.responseHeaders;
  in ''
    backend ${name}
      mode ${be.mode}
    ${concatMapStringsSep "\n" renderServer be.servers}
    ${concatStringsSep "\n" respHeaders}
    ${optionalString (be.extraConfig != "") "  ${replaceStrings ["\n"] ["\n  "] be.extraConfig}"}
  '';

  renderedBackends = concatStringsSep "\n" (mapAttrsToList renderBackend cfg.backends);

  httpRoutesRendered = renderRoutesFor "http";
  httpAcls = aclsFor "http";
  httpUseBackends = useBackendsFor "http";
  hasHttpRules = httpRoutesRendered != "" || httpAcls != [];

  httpsRoutesRendered = renderRoutesFor "https";
  httpsAcls = aclsFor "https";
  httpsUseBackends = useBackendsFor "https";

  generatedConfig = ''
    ${optionalString cfg.frontends.http.enable ''
      frontend http-in
        bind ${config.project.address}:${toString config.ports.http}
      ${optionalString hasHttpRules ''
        ${httpRoutesRendered}
        ${concatStringsSep "\n" httpAcls}
        ${concatStringsSep "\n" httpUseBackends}
      ''}
      ${optionalString cfg.frontends.https.enable "  http-request redirect scheme https code 301"}
    ''}

    ${optionalString cfg.frontends.https.enable ''
      frontend https-in
        bind ${config.project.address}:${toString config.ports.https} ssl crt ${tlsCertPath}${optionalString (cfg.frontends.https.alpn != []) " alpn ${concatStringsSep "," cfg.frontends.https.alpn}"}
        http-request set-header X-Forwarded-Proto https
        http-request set-header X-Forwarded-Host %[req.hdr(host),field(1,:)]
      ${httpsRoutesRendered}
      ${concatStringsSep "\n" httpsAcls}
      ${concatStringsSep "\n" httpsUseBackends}
      ${optionalString (cfg.frontends.https.extraConfig != "") "  ${replaceStrings ["\n"] ["\n  "] cfg.frontends.https.extraConfig}"}
      ${optionalString (cfg.defaultBackend != null) "  default_backend ${cfg.defaultBackend}"}
    ''}

    ${optionalString cfg.stats.enable ''
      frontend stats
        mode http
        bind ${config.project.address}:${toString cfg.stats.port}
        stats enable
        stats uri /
        stats refresh 10s
    ''}

    ${renderedBackends}
  '';

  haproxyCfg = pkgs.writeText "haproxy.conf" ''
    global
      log stdout format raw local0 notice

    defaults
      mode http
      log global
      option httplog
      option dontlognull
      option forwardfor
      timeout connect 5s
      timeout client  1h
      timeout server  1h

    ${optionalString (hasStructured || cfg.stats.enable) generatedConfig}

    ${
      if cfg.config == null
      then ""
      else cfg.config
    }
  '';

  buildHaproxyPem = pkgs.writeShellScriptBin "build-haproxy-pem" ''
    set -euo pipefail

    pem=${lib.escapeShellArg legoCfg.pemFile}
    pem_dir=${lib.escapeShellArg legoCfg.pemDirectory}
    out=${lib.escapeShellArg cfg.pemFile}
    out_dir=${lib.escapeShellArg cfg.pemDirectory}
    lego_enabled=${
      if legoCfg.enable
      then "1"
      else "0"
    }
    existing_pem=0

    mkdir -p "$(dirname "$out")" "$out_dir"
    for cert in "$out_dir"/*.pem; do
      [ -e "$cert" ] || break
      existing_pem=1
      break
    done

    if [ "$lego_enabled" -eq 1 ] && [ -s "$pem" ]; then
      umask 077
      tmp_out="$(${pkgs.coreutils}/bin/mktemp "$out.tmp.XXXXXX")"
      trap 'rm -f "$tmp_out"' EXIT
      cp "$pem" "$tmp_out"
      mv -f "$tmp_out" "$out"
      rm -f "$out_dir"/*.pem
      copied=0
      for cert in "$pem_dir"/*.pem; do
        [ -e "$cert" ] || break
        cp "$cert" "$out_dir"/
        copied=1
      done
      if [ "$copied" -eq 0 ]; then
        cp "$out" "$out_dir/default.pem"
      fi
      echo "haproxy: lego PEM written to $out"
    elif [ ! -s "$out" ] && [ "$existing_pem" -eq 0 ]; then
      echo "haproxy: generating self-signed fallback cert at $out and $out_dir/default.pem" >&2
      umask 077
      tmp_key="$(${pkgs.coreutils}/bin/mktemp)"
      tmp_crt="$(${pkgs.coreutils}/bin/mktemp)"
      tmp_pem="$(${pkgs.coreutils}/bin/mktemp "$out.tmp.XXXXXX")"
      trap 'rm -f "$tmp_crt" "$tmp_key" "$tmp_pem"' EXIT
      ${pkgs.openssl}/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 30 \
        -subj "/CN=${fallbackApex}" \
        -addext "subjectAltName=${fallbackSans}" \
        -keyout "$tmp_key" \
        -out "$tmp_crt" 2>/dev/null
      cat "$tmp_crt" "$tmp_key" > "$tmp_pem"
      mv -f "$tmp_pem" "$out"
      cp "$out" "$out_dir/default.pem"
    fi
  '';

  haproxyExec = pkgs.writeShellScriptBin "haproxy-exec" ''
    if [ "$(id -u)" -ne 0 ]; then
      ${optionalString cfg.frontends.https.enable "${buildHaproxyPem}/bin/build-haproxy-pem"}
    elif [ ! -e ${lib.escapeShellArg tlsCertPath} ]; then
      echo "haproxy: TLS certificate path missing at ${tlsCertPath}; run build-haproxy-pem before starting haproxy" >&2
      exit 1
    fi
    exec ${cfg.package}/sbin/haproxy -W -f ${haproxyCfg}
  '';

  haproxy-debug = pkgs.writeShellScriptBin "haproxy-debug" ''
    cat ${haproxyCfg}
  '';
in {
  imports = [];

  options = {
    services.haproxy = {
      enable = mkEnableOption "HAProxy, the reliable, high performance TCP/HTTP load balancer";

      package = mkPackageOption pkgs "haproxy" {};

      config = mkOption {
        type = types.nullOr types.lines;
        default = "";
        description = "Raw HAProxy configuration lines appended to the generated haproxy.conf.";
      };

      pemFile = mkOption {
        type = types.str;
        default = pemFile;
        readOnly = true;
        description = "Combined certificate and key PEM file for HAProxy TLS binds.";
      };

      pemDirectory = mkOption {
        type = types.str;
        default = pemDirectory;
        readOnly = true;
        description = "Directory containing certificate and key PEM files for HAProxy TLS binds.";
      };

      stats = {
        enable = mkEnableOption "HAProxy stats web interface";
        port = mkOption {
          type = types.port;
          default = 8404;
          description = "Port for the HAProxy stats HTTP frontend.";
        };
      };

      frontends.http.enable = mkOption {
        type = types.bool;
        default = true;
        description = "Generate http-in frontend redirecting plain HTTP to HTTPS.";
      };

      frontends.https.enable = mkOption {
        type = types.bool;
        default = true;
        description = "Generate the shared https-in frontend with TLS termination and host-based routing.";
      };

      frontends.https.alpn = mkOption {
        type = types.listOf types.str;
        default = ["h2" "http/1.1"];
        description = "ALPN protocols advertised by the generated HTTPS frontend.";
      };

      frontends.https.extraConfig = mkOption {
        type = types.lines;
        default = "";
        description = "Raw lines appended to the generated HTTPS frontend (emitted before default_backend).";
      };

      defaultBackend = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Backend used by https-in when no virtual host or route matches.";
      };

      routes = mkOption {
        default = {};
        description = "Structured HAProxy dispatch rules supporting host, header, cookie, and path matching.";
        type = types.attrsOf (types.submodule {
          options = {
            host = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "Hostname to match against the Host header (port-stripped, case-insensitive).";
            };
            backend = mkOption {
              type = types.str;
              description = "Target backend name.";
            };
            frontend = mkOption {
              type = types.enum ["https" "http"];
              default = "https";
            };
            priority = mkOption {
              type = types.int;
              default = 500;
              description = "Rule evaluation order (lower numbers emit first).";
            };
            match = {
              header = mkOption {
                type = types.attrsOf types.str;
                default = {};
              };
              cookie = mkOption {
                type = types.attrsOf types.str;
                default = {};
              };
              pathPrefix = mkOption {
                type = types.nullOr types.str;
                default = null;
              };
            };
            pathExact = mkOption {
              type = types.listOf types.str;
              default = [];
            };
            pathBeg = mkOption {
              type = types.listOf types.str;
              default = [];
            };
            extraAcls = mkOption {
              type = types.lines;
              default = "";
            };
            extraConditions = mkOption {
              type = types.listOf types.str;
              default = [];
            };
            responseHeaders = mkOption {
              type = types.attrsOf types.str;
              default = {};
            };
            allowedOrigins = mkOption {
              type = types.listOf types.str;
              default = [];
              description = "When non-empty, reject requests with an Origin header not in this list.";
            };
          };
        });
      };

      virtualHosts = mkOption {
        default = {};
        description = "Host-based routing rules attached to the shared frontend.";
        type = types.attrsOf (types.submodule ({name, ...}: {
          options = {
            host = mkOption {
              type = types.str;
              default = name;
              description = "Value to match against the Host header (case-insensitive).";
            };
            backend = mkOption {
              type = types.str;
              description = "Name of the backend to route to.";
            };
            frontend = mkOption {
              type = types.enum ["https" "http"];
              default = "https";
            };
          };
        }));
      };

      backends = mkOption {
        default = {};
        description = "Named backends referenced by virtualHosts, routes, or defaultBackend.";
        type = types.attrsOf (types.submodule {
          options = {
            mode = mkOption {
              type = types.enum ["http" "tcp"];
              default = "http";
            };
            servers = mkOption {
              default = [];
              type = types.listOf (types.submodule {
                options = {
                  name = mkOption {
                    type = types.str;
                    default = "srv";
                  };
                  address = mkOption {
                    type = types.str;
                    description = "host:port the backend forwards traffic to.";
                  };
                  ssl = mkOption {
                    type = types.bool;
                    default = false;
                    description = "Connect to the backend server over TLS.";
                  };
                };
              });
            };
            responseHeaders = mkOption {
              type = types.attrsOf types.str;
              default = {};
              description = "Response headers set on responses from this backend.";
            };
            extraConfig = mkOption {
              type = types.lines;
              default = "";
              description = "Raw lines appended to the backend block.";
            };
          };
        });
      };
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      ports.allocations = mkMerge [
        (mkIf cfg.frontends.http.enable {
          haproxy-http = {
            port = config.ports.http;
            host = config.project.address;
            owner = "services.haproxy";
          };
        })
        (mkIf cfg.frontends.https.enable {
          haproxy-https = {
            port = config.ports.https;
            host = config.project.address;
            owner = "services.haproxy";
          };
        })
        (mkIf cfg.stats.enable {
          haproxy-stats = {
            port = cfg.stats.port;
            host = config.project.address;
            owner = "services.haproxy";
          };
        })
      ];

      programs.supervisord.programs.haproxy = {
        command =
          if pkgs.stdenv.hostPlatform.isDarwin
          then "sudo -E ${haproxyExec}/bin/haproxy-exec"
          else "${haproxyExec}/bin/haproxy-exec";
      };

      devShell = {
        contents = [haproxy-debug] ++ optional cfg.frontends.https.enable buildHaproxyPem;
      };
    }
    (mkIf cfg.frontends.https.enable {
      devShell.hooks.haproxy-pem = {
        phase = "setup";
        when = "always";
        script = ''
          ${buildHaproxyPem}/bin/build-haproxy-pem
        '';
      };
    })
    (mkIf (cfg.frontends.https.enable && legoCfg.enable) {
      programs.lego.runHooks = ''
        ${buildHaproxyPem}/bin/build-haproxy-pem
      '';
    })
    (mkIf cfg.stats.enable {
      project.admin.links = [
        {
          name = "HAProxy";
          url = "http://${config.project.address}:${toString cfg.stats.port}";
        }
      ];
    })
  ]);
}
