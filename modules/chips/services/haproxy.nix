{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (import ./_helpers.nix lib) ifThen opt ro;
  inherit (lib) concatMap concatMapStringsSep concatStringsSep escape escapeShellArg filterAttrs imap0 mapAttrsToList mkEnableOption mkIf mkOption mkPackageOption optional optionalAttrs optionals optionalString removePrefix replaceStrings sort types unique;

  cfg = config.services.haproxy;
  legoCfg = config.programs.lego;
  pemFile = "${config.dir.data}/haproxy.pem";
  pemDirectory = "${config.dir.data}/haproxy-certs";
  tlsCertPath = ifThen legoCfg.enable cfg.pemDirectory cfg.pemFile;

  fallbackDomains = unique (optional (legoCfg.domains != []) (removePrefix "*." (builtins.head legoCfg.domains)) ++ [config.project.domainSuffix]);
  fallbackApex = builtins.head fallbackDomains;
  fallbackSans = concatMapStringsSep "," (d: "DNS:${d},DNS:*.${d}") fallbackDomains;
  sAcl = replaceStrings ["-" "." "/" ":" " "] ["_" "_" "_" "_" "_"];
  indent = s: "  ${replaceStrings ["\n"] ["\n  "] s}";

  renderRoute = name: r: let
    p = "rt_${sAcl name}";
    hdrs = mapAttrsToList (k: v: {inherit k v;}) r.match.header;
    cooks = mapAttrsToList (k: v: {inherit k v;}) r.match.cookie;
    acls =
      optional (r.extraAcls != "") (indent r.extraAcls)
      ++ optional (r.host != null) "  acl ${p}_host hdr(host),field(1,:) -i ${r.host}"
      ++ optional (r.match.pathPrefix != null) "  acl ${p}_pp path_beg ${r.match.pathPrefix}"
      ++ imap0 (i: x: "  acl ${p}_pe${toString i} path ${x}") r.pathExact
      ++ imap0 (i: x: "  acl ${p}_pb${toString i} path_beg ${x}") r.pathBeg
      ++ imap0 (i: h: "  acl ${p}_h${toString i} hdr(${h.k}) -i ${h.v}") hdrs
      ++ imap0 (i: c: "  acl ${p}_c${toString i} cook(${c.k}) -i ${c.v}") cooks
      ++ optionals (r.allowedOrigins != []) ["  acl ${p}_ho hdr(origin) -m found" "  acl ${p}_vo hdr(origin) -i ${concatStringsSep " " r.allowedOrigins}"];
    andC = optional (r.host != null) "${p}_host" ++ optional (r.match.pathPrefix != null) "${p}_pp" ++ imap0 (i: _: "${p}_h${toString i}") hdrs ++ imap0 (i: _: "${p}_c${toString i}") cooks ++ r.extraConditions;
    orP = imap0 (i: _: "${p}_pe${toString i}") r.pathExact ++ imap0 (i: _: "${p}_pb${toString i}") r.pathBeg;
    emit = cs: let
      c = concatStringsSep " " cs;
      ifC = optionalString (c != "") " if ${c}";
    in
      optional (r.allowedOrigins != []) "  http-request deny status 403 if ${concatStringsSep " " (cs ++ ["${p}_ho" "!${p}_vo"])}"
      ++ optional (r.responseHeaders != {}) "  http-request set-var(txn.chips_route) str(${name})${ifC}"
      ++ ["  use_backend ${r.backend}${ifC}"];
  in
    concatStringsSep "\n" (
      acls
      ++ ifThen (orP == []) (emit andC) (concatMap (pc: emit (andC ++ [pc])) orP)
      ++ mapAttrsToList (k: v: ''http-response set-header ${k} "${escape ["\"" "\\"] v}" if { var(txn.chips_route) -m str ${name} }'') r.responseHeaders
    );

  renderFe = fe: let
    rs = sort (a: b: ifThen (a.value.priority != b.value.priority) (a.value.priority < b.value.priority) (a.name < b.name)) (mapAttrsToList (name: value: {inherit name value;}) (filterAttrs (_: r: r.frontend == fe) cfg.routes));
    vhs = filterAttrs (_: vh: vh.frontend == fe) cfg.virtualHosts;
  in
    concatStringsSep "\n" (map (e: renderRoute e.name e.value) rs ++ mapAttrsToList (n: vh: "  acl host_${sAcl n} hdr(host),field(1,:) -i ${vh.host}") vhs ++ mapAttrsToList (n: vh: "  use_backend ${vh.backend} if host_${sAcl n}") vhs);

  renderBe = n: be: ''
    backend ${n}
      mode ${be.mode}
    ${concatMapStringsSep "\n" (s: "  server ${s.name} ${s.address}${optionalString s.ssl " ssl verify none"}") be.servers}
    ${concatStringsSep "\n" (mapAttrsToList (k: v: ''http-response set-header ${k} "${escape ["\"" "\\"] v}"'') be.responseHeaders)}
    ${optionalString (be.extraConfig != "") (indent be.extraConfig)}
  '';

  hasStructured = cfg.virtualHosts != {} || cfg.routes != {} || cfg.backends != {} || cfg.defaultBackend != null;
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
      timeout client 1h
      timeout server 1h
    ${optionalString (hasStructured || cfg.stats.enable) ''
      ${optionalString cfg.frontends.http.enable ''
        frontend http-in
          bind ${config.project.address}:${toString config.ports.http}
        ${renderFe "http"}
        ${optionalString cfg.frontends.https.enable "  http-request redirect scheme https code 301"}
      ''}
      ${optionalString cfg.frontends.https.enable ''
        frontend https-in
          bind ${config.project.address}:${toString config.ports.https} ssl crt ${tlsCertPath}${optionalString (cfg.frontends.https.alpn != []) " alpn ${concatStringsSep "," cfg.frontends.https.alpn}"}
          http-request set-header X-Forwarded-Proto https
          http-request set-header X-Forwarded-Host %[req.hdr(host),field(1,:)]
        ${renderFe "https"}
        ${optionalString (cfg.frontends.https.extraConfig != "") (indent cfg.frontends.https.extraConfig)}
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
      ${concatStringsSep "\n" (mapAttrsToList renderBe cfg.backends)}
    ''}
    ${optionalString (cfg.config != null) cfg.config}
  '';

  buildHaproxyPem = pkgs.writeShellScriptBin "build-haproxy-pem" ''
    set -euo pipefail
    pem=${escapeShellArg legoCfg.pemFile} pem_dir=${escapeShellArg legoCfg.pemDirectory} out=${escapeShellArg cfg.pemFile} out_dir=${escapeShellArg cfg.pemDirectory} lego=${ifThen legoCfg.enable "1" "0"}
    tmp="" k="" c=""
    trap '${pkgs.coreutils}/bin/rm -rf "$tmp" "$k" "$c"' EXIT
    umask 077; mkdir -p "$(dirname "$out")"
    exec {fd}>>"''${out}.lock"; ${pkgs.flock}/bin/flock -x "$fd"
    sync_dir() {
      mkdir -p "$out_dir" && chmod 700 "$out_dir"
      rm -f "$out_dir"/*.pem
      for f in "$1"/*.pem; do [ -s "$f" ] && install -m 600 "$f" "$out_dir/$(basename "$f")"; done
    }
    if [ "$lego" -eq 1 ] && [ -s "$pem" ]; then
      tmp="$(${pkgs.coreutils}/bin/mktemp -d "''${out_dir}.tmp.XXXXXX")"
      for f in "$pem_dir"/*.pem; do [ -s "$f" ] && cp "$f" "$tmp/$(basename "$f")"; done
      ls "$tmp"/*.pem >/dev/null 2>&1 || cp "$pem" "$tmp/default.pem"
      sync_dir "$tmp"; install -m 600 "$pem" "$out.tmp.$$" && mv -f "$out.tmp.$$" "$out"
    elif [ "$lego" -eq 1 ] && [ -s "$out" ] && ! ls "$out_dir"/*.pem >/dev/null 2>&1; then
      mkdir -p "$out_dir" && chmod 700 "$out_dir" && install -m 600 "$out" "$out_dir/default.pem"
    elif [ ! -s "$out" ]; then
      k="$(${pkgs.coreutils}/bin/mktemp)" c="$(${pkgs.coreutils}/bin/mktemp)" tmp="$(${pkgs.coreutils}/bin/mktemp "$out.tmp.XXXXXX")"
      ${pkgs.openssl}/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=${fallbackApex}" -addext "subjectAltName=${fallbackSans}" -keyout "$k" -out "$c" 2>/dev/null
      cat "$c" "$k" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$out"
      if [ "$lego" -eq 1 ]; then mkdir -p "$out_dir" && chmod 700 "$out_dir" && install -m 600 "$out" "$out_dir/default.pem"; fi
    fi
  '';

  haproxyExec = pkgs.writeShellScriptBin "haproxy-exec" ''
    set -euo pipefail
    ${optionalString cfg.frontends.https.enable ''
      if [ "$(id -u)" -ne 0 ]; then ${buildHaproxyPem}/bin/build-haproxy-pem; fi
      [ -e ${escapeShellArg tlsCertPath} ] || { echo "haproxy: missing TLS cert at ${tlsCertPath}" >&2; exit 1; }
    ''}
    exec ${cfg.package}/sbin/haproxy -W -f ${haproxyCfg}
  '';
  alloc = cond: n: port:
    optionalAttrs cond {
      ${n} = {
        inherit port;
        host = config.project.address;
        owner = "services.haproxy";
      };
    };
  sub = opts: types.submodule {options = opts;};
in {
  options.services.haproxy = with types; {
    enable = mkEnableOption "HAProxy";
    package = mkPackageOption pkgs "haproxy" {};
    config = opt (nullOr lines) "";
    pemFile = ro str pemFile;
    pemDirectory = ro str pemDirectory;
    stats = {
      enable = mkEnableOption "HAProxy stats web interface";
      port = opt port 8404;
    };
    frontends = {
      http.enable = opt bool true;
      https = {
        enable = opt bool true;
        alpn = opt (listOf str) ["h2" "http/1.1"];
        extraConfig = opt lines "";
      };
    };
    defaultBackend = opt (nullOr str) null;
    routes = opt (attrsOf (sub {
      host = opt (nullOr str) null;
      backend = mkOption {type = str;};
      frontend = opt (enum ["https" "http"]) "https";
      priority = opt int 500;
      match = {
        header = opt (attrsOf str) {};
        cookie = opt (attrsOf str) {};
        pathPrefix = opt (nullOr str) null;
      };
      pathExact = opt (listOf str) [];
      pathBeg = opt (listOf str) [];
      extraAcls = opt lines "";
      extraConditions = opt (listOf str) [];
      responseHeaders = opt (attrsOf str) {};
      allowedOrigins = opt (listOf str) [];
    })) {};
    virtualHosts = opt (attrsOf (submodule ({name, ...}: {
      options = {
        host = opt str name;
        backend = mkOption {type = str;};
        frontend = opt (enum ["https" "http"]) "https";
      };
    }))) {};
    backends = opt (attrsOf (sub {
      mode = opt (enum ["http" "tcp"]) "http";
      servers = opt (listOf (sub {
        name = opt str "srv";
        address = mkOption {type = str;};
        ssl = opt bool false;
      })) [];
      responseHeaders = opt (attrsOf str) {};
      extraConfig = opt lines "";
    })) {};
  };

  config = mkIf cfg.enable (lib.mkMerge [
    {
      ports.allocations = alloc cfg.frontends.http.enable "haproxy-http" config.ports.http // alloc cfg.frontends.https.enable "haproxy-https" config.ports.https // alloc cfg.stats.enable "haproxy-stats" cfg.stats.port;
      programs.supervisord.programs.haproxy.command = "${optionalString pkgs.stdenv.hostPlatform.isDarwin "sudo -E "}${haproxyExec}/bin/haproxy-exec";
      devShell.contents = [(pkgs.writeShellScriptBin "haproxy-debug" "cat ${haproxyCfg}")] ++ optional cfg.frontends.https.enable buildHaproxyPem;
    }
    (mkIf cfg.frontends.https.enable {
      devShell.hooks.haproxy-pem = {
        phase = "setup";
        when = "always";
        script = "${buildHaproxyPem}/bin/build-haproxy-pem";
      };
    })
    (mkIf (cfg.frontends.https.enable && legoCfg.enable) {programs.lego.runHooks = "${buildHaproxyPem}/bin/build-haproxy-pem\n";})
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
