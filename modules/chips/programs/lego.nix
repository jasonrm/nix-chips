{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (lib) all concatLists concatMap concatStringsSep escapeShellArg escapeShellArgs filter hasInfix length mapAttrsToList mkDefault mkEnableOption mkIf mkMerge mkOption optionalString optionals pipe sort types unique;
  cfg = config.programs.lego;
  cu = "${pkgs.coreutils}/bin";
  mkOpt = type: default: mkOption {inherit type default;};
  mkRO = default:
    mkOption {
      type = types.str;
      inherit default;
      readOnly = true;
    };

  isValidDomain = d: !(hasInfix "/" d) && !(hasInfix ".." d) && builtins.match "^(\\*\\.)?[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$" d != null;
  managedDomains = concatLists (mapAttrsToList (_: svc:
    optionals svc.enable (map (r:
      if r.host != null
      then r.host
      else if r.subdomain != null
      then "${r.subdomain}.${config.project.domainSuffix}"
      else config.project.domainSuffix) (filter (r: r.protocol == "http" || r.protocol == "https") svc.routes))) (config.services.managed or {}));
  domains = pipe (cfg.domains ++ optionals cfg.autoDomains (managedDomains ++ mapAttrsToList (_: vh: vh.host) (config.services.haproxy.virtualHosts or {}))) [(filter (d: d != "")) (sort builtins.lessThan) unique];

  outDir = "${config.dir.data}/lego";
  certStoreDir = "${outDir}/per-domain";
  domainPlan = concatStringsSep "\n" (map (d: "${d}\t${builtins.replaceStrings ["*"] ["_"] d}") domains);
  commonOpts = escapeShellArgs (["--email" cfg.email "--path" certStoreDir] ++ concatMap (r: ["--dns.resolvers" r]) cfg.dnsResolvers ++ optionals cfg.acceptTermsOfService ["--accept-tos"] ++ cfg.additionalArgs);

  legoEnsureCerts = pkgs.writeShellScriptBin "lego-ensure-certs" ''
    set -euo pipefail
    tmp_crt=""; tmp_key=""; tmp_pem=""; tmp_pem_dir=""
    trap '${cu}/rm -rf "''${tmp_crt:-}" "''${tmp_key:-}" "''${tmp_pem:-}" "''${tmp_pem_dir:-}"' EXIT INT TERM
    ${optionalString (cfg.envFile != null) ''[ -f ${escapeShellArg cfg.envFile} ] || { echo "lego: envFile not found: ${cfg.envFile}" >&2; exit 1; }; set -a; source ${escapeShellArg cfg.envFile}; set +a''}
    ${cu}/mkdir -p ${escapeShellArg outDir} ${escapeShellArg certStoreDir}
    exec 9>${escapeShellArg "${outDir}/.lego.lock"}; ${pkgs.flock}/bin/flock -x 9
    [ "${toString (length domains)}" -gt 0 ] || exit 0

    ensure_one() {
      local domain="$1" kn="$2" crt="${certStoreDir}/certificates/$2.crt" key="${certStoreDir}/certificates/$2.key" rd="${toString cfg.renewDays}" action=run
      if [ "${toString cfg.renewStaggerDays}" -gt 0 ]; then
        rd=$(( ${toString cfg.renewDays} + ($(${cu}/printf '%s\n' "$domain" | ${cu}/cksum | ${cu}/cut -d' ' -f1) % (${toString cfg.renewStaggerDays} + 1)) ))
      fi
      if [ -s "$crt" ] && [ -s "$key" ] && ${pkgs.openssl}/bin/openssl x509 -in "$crt" -noout -ext subjectAltName 2>/dev/null | ${cu}/tr ',' '\n' | ${pkgs.gnused}/bin/sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | ${pkgs.gnugrep}/bin/grep -Fxq "DNS:$domain"; then
        if ${pkgs.openssl}/bin/openssl x509 -checkend $((rd * 86400)) -noout -in "$crt" >/dev/null 2>&1; then return 0; fi
        action=renew
      fi
      local -a args=(${commonOpts} --domains "$domain" "$action"); [ "$action" != renew ] || args+=(--days "$rd")
      ${cfg.pkg}/bin/lego "''${args[@]}" || { echo "lego: $action failed for $domain" >&2; return 1; }
    }
    merge_certs() {
      local cf=${escapeShellArg cfg.certFile} kf=${escapeShellArg cfg.keyFile} pf=${escapeShellArg cfg.pemFile} pd=${escapeShellArg cfg.pemDirectory} missing=0 changed=0
      ${cu}/mkdir -p "$(${cu}/dirname "$cf")" "$(${cu}/dirname "$kf")" "$(${cu}/dirname "$pf")"
      tmp_crt="$(${cu}/mktemp ${escapeShellArg "${outDir}/.lego.crt.XXXXXX"})"; tmp_key="$(${cu}/mktemp ${escapeShellArg "${outDir}/.lego.key.XXXXXX"})"
      tmp_pem="$(${cu}/mktemp ${escapeShellArg "${outDir}/.lego.pem.XXXXXX"})"; tmp_pem_dir="$(${cu}/mktemp -d ${escapeShellArg "${outDir}/.lego.pemdir.XXXXXX"})"; ${cu}/chmod 0700 "$tmp_pem_dir"
      while IFS=$'\t' read -r domain kn; do
        local crt="${certStoreDir}/certificates/$kn.crt" key="${certStoreDir}/certificates/$kn.key" dp="$tmp_pem_dir/$kn.pem"
        if [ -s "$crt" ] && [ -s "$key" ]; then
          { ${cu}/cat "$crt"; printf '\n'; } >> "$tmp_crt"; { ${cu}/cat "$key"; printf '\n'; } >> "$tmp_key"
          { ${cu}/cat "$crt"; printf '\n'; ${cu}/cat "$key"; printf '\n'; } | ${cu}/tee "$dp" >> "$tmp_pem"; ${cu}/chmod 0600 "$dp"
        else echo "lego: missing cert/key for $domain" >&2; missing=1; fi
      done <<'LEGO_DOMAINS'
    ${domainPlan}
    LEGO_DOMAINS
      [ "$missing" -eq 0 ] || return 1
      ${pkgs.diffutils}/bin/cmp -s "$tmp_crt" "$cf" 2>/dev/null || { ${cu}/install -m 0644 "$tmp_crt" "$cf"; changed=1; }
      ${pkgs.diffutils}/bin/cmp -s "$tmp_key" "$kf" 2>/dev/null || { ${cu}/install -m 0600 "$tmp_key" "$kf"; changed=1; }
      ${pkgs.diffutils}/bin/cmp -s "$tmp_pem" "$pf" 2>/dev/null || { ${cu}/install -m 0600 "$tmp_pem" "$pf"; changed=1; }
      if [ ! -d "$pd" ] || ! ${pkgs.diffutils}/bin/diff -qr "$tmp_pem_dir" "$pd" >/dev/null 2>&1; then
        local old="${outDir}/.lego.pemdir.old.$$"; ${cu}/rm -rf "$old"; [ ! -d "$pd" ] || ${cu}/mv "$pd" "$old"
        ${cu}/mv "$tmp_pem_dir" "$pd"; tmp_pem_dir=""; ${cu}/rm -rf "$old"; changed=1
      fi
      [ "$changed" -eq 0 ] || ${pkgs.bash}/bin/bash -euo pipefail -c ${escapeShellArg cfg.runHooks}
    }

    fail=0
    while IFS=$'\t' read -r domain kn; do ensure_one "$domain" "$kn" || fail=1; done <<'LEGO_DOMAINS'
    ${domainPlan}
    LEGO_DOMAINS
    merge_certs || fail=1; [ "$fail" -eq 0 ]
  '';
in {
  options.programs.lego = with types; {
    enable = mkEnableOption "Let's Encrypt client";
    acceptTermsOfService = mkEnableOption "accept Let's Encrypt terms of service";
    pkg = mkOpt package pkgs.lego;
    email = mkOption {type = str;};
    domains = mkOpt (listOf str) ["*.${config.project.domainSuffix}"];
    autoDomains = mkOpt bool true;
    dnsResolvers = mkOpt (listOf str) ["1.1.1.1:53" "8.8.8.8:53"];
    additionalArgs = mkOpt (listOf str) [];
    renewDays = mkOpt ints.positive 30;
    renewStaggerDays = mkOpt ints.unsigned 14;
    envFile = mkOpt (nullOr str) null;
    runHooks = mkOpt lines "";
    keyFile = mkRO "${config.dir.data}/lego.key";
    certFile = mkRO "${config.dir.data}/lego.crt";
    pemFile = mkRO "${config.dir.data}/lego.pem";
    pemDirectory = mkRO "${outDir}/pem";
  };

  config = mkMerge [
    {
      assertions = [
        {
          assertion = !(cfg.enable && cfg.envFile != null && hasInfix "/nix/store/" cfg.envFile);
          message = "programs.lego.envFile must not be in /nix/store: ${toString cfg.envFile}";
        }
        {
          assertion = !cfg.enable || all isValidDomain domains;
          message = "programs.lego: invalid domain(s): ${concatStringsSep ", " (filter (d: !isValidDomain d) domains)}";
        }
      ];
    }
    (mkIf cfg.enable {devShell.contents = [legoEnsureCerts];})
    (mkIf (cfg.enable && domains != []) {
      programs.taskfile = {
        enable = mkDefault true;
        config.tasks = {
          lego-renew = {
            desc = "Renew Lego Certificates";
            cmds = ["${legoEnsureCerts}/bin/lego-ensure-certs"];
          };
          dev.deps = ["lego-renew"];
        };
      };
    })
  ];
}
