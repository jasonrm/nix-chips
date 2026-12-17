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

    out_parent="$(dirname "$out_dir")"
    out_file_parent="$(dirname "$out")"

    tmp_out=""
    tmp_dir=""
    tmp_key=""
    tmp_crt=""
    tmp_pem=""
    trap '${pkgs.coreutils}/bin/rm -rf "$tmp_out" "$tmp_dir" "$tmp_key" "$tmp_crt" "$tmp_pem"' EXIT

    assert_no_symlink() {
      local p="$1"
      local label="$2"
      if [ -L "$p" ]; then
        echo "haproxy: refusing symlink $label: $p" >&2
        exit 1
      fi
    }

    lock_file="''${out}.lock"
    assert_no_symlink "$out_file_parent" "pemFile parent"
    mkdir -p "$out_file_parent"

    assert_no_symlink "$lock_file" "pem lockfile"
    if [ -e "$lock_file" ] && [ ! -f "$lock_file" ]; then
      echo "haproxy: pem lockfile exists and is not a regular file: $lock_file" >&2
      exit 1
    fi
    umask 077
    exec {lock_fd}>>"$lock_file"
    ${pkgs.flock}/bin/flock -x "$lock_fd"

    assert_no_symlink "$out" "pemFile"
    if [ -e "$out" ] && [ ! -f "$out" ]; then
      echo "haproxy: pemFile exists and is not a regular file: $out" >&2
      exit 1
    fi

    if [ "$lego_enabled" -eq 1 ]; then
      assert_no_symlink "$pem" "lego PEM"
      assert_no_symlink "$pem_dir" "lego PEM directory"
      if [ -e "$pem_dir" ] && [ ! -d "$pem_dir" ]; then
        echo "haproxy: lego PEM directory exists and is not a directory: $pem_dir" >&2
        exit 1
      fi

      assert_no_symlink "$out_dir" "pemDirectory"
      assert_no_symlink "$out_parent" "pemDirectory parent"
      if [ -e "$out_dir" ] && [ ! -d "$out_dir" ]; then
        echo "haproxy: pemDirectory exists and is not a directory: $out_dir" >&2
        exit 1
      fi

      mkdir -p "$out_parent"
      umask 077
      mkdir -p "$out_dir"
      assert_no_symlink "$out_dir" "pemDirectory"
      chmod 700 "$out_dir"
      for cert in "$out_dir"/*.pem; do
        if [ -L "$cert" ] && [ -e "$cert" ]; then
          echo "haproxy: refusing symlink PEM entry: $cert" >&2
          exit 1
        fi
        if [ -e "$cert" ] && [ ! -L "$cert" ] && [ ! -f "$cert" ]; then
          echo "haproxy: refusing non-regular PEM entry: $cert" >&2
          exit 1
        fi
        if [ ! -L "$cert" ] && [ -f "$cert" ] && [ -s "$cert" ]; then
          existing_pem=1
        fi
      done
    fi

    sync_pem_dir() {
      local staged_dir="$1"
      local -A staged_set=()
      for staged in "$staged_dir"/*.pem; do
        [ -e "$staged" ] || break
        local base
        base="$(basename "$staged")"
        staged_set["$base"]=1
        if [ -L "$out_dir/$base" ] || { [ -e "$out_dir/$base" ] && [ ! -f "$out_dir/$base" ]; }; then
          echo "haproxy: refusing symlink or non-regular PEM destination: $out_dir/$base" >&2
          exit 1
        fi
      done
      for existing in "$out_dir"/*.pem; do
        [ -e "$existing" ] || [ -L "$existing" ] || continue
        local base
        base="$(basename "$existing")"
        if [[ -z "''${staged_set[$base]+set}" ]] && [ -e "$existing" ] && [ ! -L "$existing" ] && [ ! -f "$existing" ]; then
          echo "haproxy: refusing non-regular PEM entry in pemDirectory: $existing" >&2
          exit 1
        fi
      done
      for staged in "$staged_dir"/*.pem; do
        [ -e "$staged" ] || break
        local base
        base="$(basename "$staged")"
        chmod 600 "$staged"
        ${pkgs.coreutils}/bin/mv -fT "$staged" "$out_dir/$base"
      done
      for existing in "$out_dir"/*.pem; do
        [ -e "$existing" ] || [ -L "$existing" ] || continue
        local base
        base="$(basename "$existing")"
        if [[ -z "''${staged_set[$base]+set}" ]]; then
          rm -f "$existing"
        fi
      done
    }

    if [ "$lego_enabled" -eq 1 ] && [ -s "$pem" ]; then
      if [ -L "$pem" ] || [ ! -f "$pem" ]; then
        echo "haproxy: refusing symlink or non-regular lego PEM: $pem" >&2
        exit 1
      fi
      tmp_out="$(${pkgs.coreutils}/bin/mktemp "$out.tmp.XXXXXX")"
      tmp_dir="$(${pkgs.coreutils}/bin/mktemp -d "''${out_dir}.tmp.XXXXXX")"
      cp "$pem" "$tmp_out"
      chmod 600 "$tmp_out"
      copied=0
      for cert in "$pem_dir"/*.pem; do
        [ -e "$cert" ] || [ -L "$cert" ] || continue
        if [ -L "$cert" ] || [ ! -f "$cert" ]; then
          echo "haproxy: refusing symlink or non-regular lego PEM: $cert" >&2
          exit 1
        fi
        if [ ! -s "$cert" ]; then
          continue
        fi
        dest="$tmp_dir/$(basename "$cert")"
        cp "$cert" "$dest"
        chmod 600 "$dest"
        copied=1
      done
      if [ "$copied" -eq 0 ]; then
        cp "$tmp_out" "$tmp_dir/default.pem"
        chmod 600 "$tmp_dir/default.pem"
      fi
      sync_pem_dir "$tmp_dir"
      ${pkgs.coreutils}/bin/mv -fT "$tmp_out" "$out"
      echo "haproxy: lego PEM written to $out"
    elif [ "$lego_enabled" -eq 1 ] && [ "$existing_pem" -eq 0 ] && [ ! -L "$out" ] && [ -f "$out" ] && [ -s "$out" ]; then
      echo "haproxy: populating $out_dir/default.pem from existing $out" >&2
      tmp_dir="$(${pkgs.coreutils}/bin/mktemp -d "''${out_dir}.tmp.XXXXXX")"
      cp "$out" "$tmp_dir/default.pem"
      chmod 600 "$tmp_dir/default.pem"
      sync_pem_dir "$tmp_dir"
    elif { [ "$lego_enabled" -eq 0 ] && { [ ! -f "$out" ] || [ ! -s "$out" ]; }; } || { [ "$lego_enabled" -eq 1 ] && [ ! -s "$out" ] && [ "$existing_pem" -eq 0 ]; }; then
      if [ "$lego_enabled" -eq 1 ]; then
        echo "haproxy: generating self-signed fallback cert at $out and $out_dir/default.pem" >&2
      else
        echo "haproxy: generating self-signed fallback cert at $out" >&2
      fi
      tmp_key="$(${pkgs.coreutils}/bin/mktemp)"
      tmp_crt="$(${pkgs.coreutils}/bin/mktemp)"
      tmp_pem="$(${pkgs.coreutils}/bin/mktemp "$out.tmp.XXXXXX")"
      ${pkgs.openssl}/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 30 \
        -subj "/CN=${fallbackApex}" \
        -addext "subjectAltName=${fallbackSans}" \
        -keyout "$tmp_key" \
        -out "$tmp_crt" 2>/dev/null
      cat "$tmp_crt" "$tmp_key" > "$tmp_pem"
      chmod 600 "$tmp_pem"
      if [ "$lego_enabled" -eq 1 ]; then
        tmp_dir="$(${pkgs.coreutils}/bin/mktemp -d "''${out_dir}.tmp.XXXXXX")"
        cp "$tmp_pem" "$tmp_dir/default.pem"
        chmod 600 "$tmp_dir/default.pem"
        sync_pem_dir "$tmp_dir"
      fi
      ${pkgs.coreutils}/bin/mv -fT "$tmp_pem" "$out"
    fi
  '';

  validateHaproxyPem = pkgs.writeShellScriptBin "validate-haproxy-pem" ''
    set -euo pipefail

    out=${lib.escapeShellArg cfg.pemFile}
    out_dir=${lib.escapeShellArg cfg.pemDirectory}
    tls_path=${lib.escapeShellArg tlsCertPath}

    out_parent="$(dirname "$out_dir")"
    out_file_parent="$(dirname "$out")"

    assert_no_symlink() {
      local p="$1"
      local label="$2"
      if [ -L "$p" ]; then
        echo "haproxy: refusing symlink $label: $p" >&2
        exit 1
      fi
    }

    assert_no_symlink "$tls_path" "TLS path"

    lock_file="''${out}.lock"
    if [ -f "$lock_file" ] && [ ! -L "$lock_file" ]; then
      exec {lock_fd}<"$lock_file"
      ${pkgs.flock}/bin/flock -s "$lock_fd"
    fi

    if [ "$tls_path" = "$out_dir" ]; then
      assert_no_symlink "$out_dir" "pemDirectory"
      assert_no_symlink "$out_parent" "pemDirectory parent"

      if [ -e "$out_dir" ] && [ ! -d "$out_dir" ]; then
        echo "haproxy: pemDirectory exists and is not a directory: $out_dir" >&2
        exit 1
      fi

      if [ ! -d "$out_dir" ]; then
        echo "haproxy: TLS certificate path missing at $tls_path; run build-haproxy-pem before starting haproxy" >&2
        exit 1
      fi

      found_usable=0
      for cert in "$out_dir"/*.pem; do
        [ -e "$cert" ] || [ -L "$cert" ] || continue
        if [ -L "$cert" ]; then
          echo "haproxy: refusing symlink PEM entry: $cert" >&2
          exit 1
        fi
        if [ ! -f "$cert" ]; then
          echo "haproxy: refusing non-regular PEM entry: $cert" >&2
          exit 1
        fi
        if [ ! -s "$cert" ]; then
          echo "haproxy: refusing empty PEM entry: $cert" >&2
          exit 1
        fi
        found_usable=1
      done
      if [ "$found_usable" -eq 0 ]; then
        echo "haproxy: no usable PEM files in $out_dir; run build-haproxy-pem before starting haproxy" >&2
        exit 1
      fi
    else
      assert_no_symlink "$out" "pemFile"
      assert_no_symlink "$out_file_parent" "pemFile parent"
      if [ -L "$tls_path" ] || [ ! -f "$tls_path" ] || [ ! -s "$tls_path" ]; then
        echo "haproxy: TLS certificate file missing, symlinked, or empty at $tls_path; run build-haproxy-pem before starting haproxy" >&2
        exit 1
      fi
    fi
  '';

  haproxyExec = pkgs.writeShellScriptBin "haproxy-exec" ''
    set -euo pipefail
    ${optionalString cfg.frontends.https.enable ''
      if [ "$(id -u)" -ne 0 ]; then
        ${buildHaproxyPem}/bin/build-haproxy-pem
      fi
      ${validateHaproxyPem}/bin/validate-haproxy-pem
    ''}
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
