{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (lib) all concatMap concatStringsSep escapeShellArg escapeShellArgs filter hasInfix hasPrefix length mapAttrsToList mkDefault mkEnableOption mkIf mkMerge mkOption optional optionalString optionals pipe sort types unique;
  cfg = config.programs.lego;

  isValidDomain = d:
    !(hasInfix "/" d)
    && !(hasInfix ".." d)
    && builtins.match "^(\\*\\.)?[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$" d != null;

  managedDomains = concatLists:
    concatLists (
      mapAttrsToList (_: svc:
        if svc.enable
        then
          map (route:
            if route.host != null
            then route.host
            else if route.subdomain != null
            then "${route.subdomain}.${config.project.domainSuffix}"
            else config.project.domainSuffix)
          (filter (r: r.protocol == "http" || r.protocol == "https") svc.routes)
        else [])
      (config.services.managed or {})
    );

  haproxyDomains = mapAttrsToList (_: vh: vh.host) (config.services.haproxy.virtualHosts or {});

  domains = pipe (cfg.domains ++ optionals cfg.autoDomains ((managedDomains lib.concatLists) ++ haproxyDomains)) [
    (filter (d: d != ""))
    (sort builtins.lessThan)
    unique
  ];

  outDir = "${config.dir.data}/lego";
  certStoreDir = "${outDir}/per-domain";
  pemDir = "${outDir}/pem";
  keyName = domain: builtins.replaceStrings ["*"] ["_"] domain;
  domainPlan = concatStringsSep "\n" (map (domain: "${domain}\t${keyName domain}") domains);

  commonOpts = escapeShellArgs (
    [
      "--email"
      cfg.email
      "--path"
      certStoreDir
    ]
    ++ concatMap (r: ["--dns.resolvers" r]) cfg.dnsResolvers
    ++ optionals cfg.acceptTermsOfService ["--accept-tos"]
    ++ cfg.additionalArgs
  );

  legoEnsureCerts = pkgs.writeShellScriptBin "lego-ensure-certs" ''
        set -o errexit -o nounset -o pipefail

        tmp_crt=""
        tmp_key=""
        tmp_pem=""
        tmp_pem_dir=""
        cleanup() {
          ${pkgs.coreutils}/bin/rm -rf "''${tmp_crt:-}" "''${tmp_key:-}" "''${tmp_pem:-}" "''${tmp_pem_dir:-}"
        }
        trap cleanup EXIT INT TERM

        ${optionalString (cfg.envFile != null) ''
      if [ ! -f ${escapeShellArg cfg.envFile} ]; then
        echo "lego: environment file not found: ${cfg.envFile}" >&2
        exit 1
      fi

      set -o allexport
      source ${escapeShellArg cfg.envFile}
      set +o allexport
    ''}

        ${pkgs.coreutils}/bin/mkdir -p ${escapeShellArg outDir} ${escapeShellArg certStoreDir}

        # Serialize concurrent invocations (e.g. parallel task runs) so we
        # don't race ACME challenges and trip "authorization must be pending".
        exec 9>${escapeShellArg "${outDir}/.lego.lock"}
        ${pkgs.flock}/bin/flock -x 9

        if [ "${toString (length domains)}" -eq 0 ]; then
          exit 0
        fi

        renew_days_for_domain() {
          local domain="$1"
          local hash

          if [ "${toString cfg.renewStaggerDays}" -eq 0 ]; then
            echo "${toString cfg.renewDays}"
            return 0
          fi

          hash="$(${pkgs.coreutils}/bin/printf '%s\n' "$domain" | ${pkgs.coreutils}/bin/cksum | ${pkgs.coreutils}/bin/cut -d' ' -f1)"
          echo $(( ${toString cfg.renewDays} + (hash % (${toString cfg.renewStaggerDays} + 1)) ))
        }

        cert_covers_domain() {
          local crt="$1"
          local domain="$2"
          ${pkgs.openssl}/bin/openssl x509 -in "$crt" -noout -ext subjectAltName 2>/dev/null \
            | ${pkgs.coreutils}/bin/tr ',' '\n' \
            | ${pkgs.gnused}/bin/sed 's/^[[:space:]]*//;s/[[:space:]]*$//' \
            | ${pkgs.gnugrep}/bin/grep -Fxq "DNS:$domain"
        }

        ensure_domain_cert() {
          local domain="$1"
          local key_name="$2"
          local crt="${certStoreDir}/certificates/$key_name.crt"
          local key="${certStoreDir}/certificates/$key_name.key"
          local renew_days
          local renew_seconds
          local action=run
          local -a lego_args

          renew_days="$(renew_days_for_domain "$domain")"

          if [ -s "$crt" ] && [ -s "$key" ] && cert_covers_domain "$crt" "$domain"; then
            renew_seconds=$((renew_days * 86400))

            if ${pkgs.openssl}/bin/openssl x509 -checkend "$renew_seconds" -noout -in "$crt" >/dev/null 2>&1; then
              echo "lego: certificate for $domain is not due for renewal"
              return 0
            fi

            action=renew
          fi

          lego_args=(${commonOpts} --domains "$domain" "$action")
          if [ "$action" = renew ]; then
            lego_args+=(--days "$renew_days")
          fi

          if ! ${cfg.pkg}/bin/lego "''${lego_args[@]}"; then
            echo "lego: certificate $action failed for $domain" >&2
            return 1
          fi
        }

        merge_certs() {
          local cert_file=${escapeShellArg cfg.certFile}
          local key_file=${escapeShellArg cfg.keyFile}
          local pem_file=${escapeShellArg cfg.pemFile}
          local pem_dir=${escapeShellArg cfg.pemDirectory}
          local old_pem_dir
          local missing=0
          local changed=0

          ${pkgs.coreutils}/bin/mkdir -p \
            "$(${pkgs.coreutils}/bin/dirname "$cert_file")" \
            "$(${pkgs.coreutils}/bin/dirname "$key_file")" \
            "$(${pkgs.coreutils}/bin/dirname "$pem_file")"

          tmp_crt="$(${pkgs.coreutils}/bin/mktemp ${escapeShellArg "${outDir}/.lego.crt.XXXXXX"})"
          tmp_key="$(${pkgs.coreutils}/bin/mktemp ${escapeShellArg "${outDir}/.lego.key.XXXXXX"})"
          tmp_pem="$(${pkgs.coreutils}/bin/mktemp ${escapeShellArg "${outDir}/.lego.pem.XXXXXX"})"
          tmp_pem_dir="$(${pkgs.coreutils}/bin/mktemp -d ${escapeShellArg "${outDir}/.lego.pemdir.XXXXXX"})"
          ${pkgs.coreutils}/bin/chmod 0700 "$tmp_pem_dir"

          while IFS=$'\t' read -r domain key_name; do
            local crt="${certStoreDir}/certificates/$key_name.crt"
            local key="${certStoreDir}/certificates/$key_name.key"
            local domain_pem="$tmp_pem_dir/$key_name.pem"

            if [ -s "$crt" ] && [ -s "$key" ]; then
              ${pkgs.coreutils}/bin/cat "$crt" >> "$tmp_crt"
              ${pkgs.coreutils}/bin/printf '\n' >> "$tmp_crt"
              ${pkgs.coreutils}/bin/cat "$key" >> "$tmp_key"
              ${pkgs.coreutils}/bin/printf '\n' >> "$tmp_key"
              {
                ${pkgs.coreutils}/bin/cat "$crt"
                ${pkgs.coreutils}/bin/printf '\n'
                ${pkgs.coreutils}/bin/cat "$key"
                ${pkgs.coreutils}/bin/printf '\n'
              } >> "$tmp_pem"
              {
                ${pkgs.coreutils}/bin/cat "$crt"
                ${pkgs.coreutils}/bin/printf '\n'
                ${pkgs.coreutils}/bin/cat "$key"
                ${pkgs.coreutils}/bin/printf '\n'
              } > "$domain_pem"
              ${pkgs.coreutils}/bin/chmod 0600 "$domain_pem"
            else
              echo "lego: missing certificate or key for $domain; leaving merged certificate unchanged" >&2
              missing=1
            fi
          done <<'LEGO_DOMAINS'
    ${domainPlan}
    LEGO_DOMAINS

          if [ "$missing" -ne 0 ]; then
            return 1
          fi

          if ! ${pkgs.diffutils}/bin/cmp -s "$tmp_crt" "$cert_file" 2>/dev/null; then
            ${pkgs.coreutils}/bin/install -m 0644 "$tmp_crt" "$cert_file"
            changed=1
          fi

          if ! ${pkgs.diffutils}/bin/cmp -s "$tmp_key" "$key_file" 2>/dev/null; then
            ${pkgs.coreutils}/bin/install -m 0600 "$tmp_key" "$key_file"
            changed=1
          fi

          if ! ${pkgs.diffutils}/bin/cmp -s "$tmp_pem" "$pem_file" 2>/dev/null; then
            ${pkgs.coreutils}/bin/install -m 0600 "$tmp_pem" "$pem_file"
            changed=1
          fi

          if [ ! -d "$pem_dir" ] || ! ${pkgs.diffutils}/bin/diff -qr "$tmp_pem_dir" "$pem_dir" >/dev/null 2>&1; then
            if [ -d "$pem_dir" ]; then
              old_pem_dir="${outDir}/.lego.pemdir.old.$$"
              ${pkgs.coreutils}/bin/rm -rf "$old_pem_dir"
              ${pkgs.coreutils}/bin/mv "$pem_dir" "$old_pem_dir"
              ${pkgs.coreutils}/bin/mv "$tmp_pem_dir" "$pem_dir"
              tmp_pem_dir=""
              ${pkgs.coreutils}/bin/rm -rf "$old_pem_dir"
            else
              ${pkgs.coreutils}/bin/mv "$tmp_pem_dir" "$pem_dir"
              tmp_pem_dir=""
            fi
            changed=1
          fi

          if [ "$changed" -ne 0 ]; then
            ${pkgs.bash}/bin/bash -euo pipefail -c ${escapeShellArg cfg.runHooks} || return $?
          fi
        }

        ensure_failed=0
        while IFS=$'\t' read -r domain key_name; do
          if ! ensure_domain_cert "$domain" "$key_name"; then
            ensure_failed=1
          fi
        done <<'LEGO_DOMAINS'
    ${domainPlan}
    LEGO_DOMAINS

        merge_failed=0
        if ! merge_certs; then
          merge_failed=1
        fi

        if [ "$ensure_failed" -ne 0 ] || [ "$merge_failed" -ne 0 ]; then
          exit 1
        fi
  '';
in {
  options.programs.lego = with types; {
    enable = mkEnableOption "Enable Let's Encrypt client.";

    acceptTermsOfService = mkEnableOption "By setting this flag to true you indicate that you accept the current Let's Encrypt terms of service.";

    pkg = mkOption {
      type = package;
      default = pkgs.lego;
    };

    email = mkOption {type = str;};

    domains = mkOption {
      type = listOf str;
      default = ["*.${config.project.domainSuffix}"];
    };

    autoDomains = mkOption {
      type = bool;
      default = true;
      description = "Automatically collect certificate domains from services.managed routes and services.haproxy.virtualHosts.";
    };

    dnsResolvers = mkOption {
      type = listOf str;
      default = ["1.1.1.1:53" "8.8.8.8:53"];
      description = "DNS resolvers passed to lego via --dns.resolvers.";
    };

    additionalArgs = mkOption {
      type = listOf str;
      default = [];
    };

    renewDays = mkOption {
      type = ints.positive;
      default = 30;
      description = "Start renewing certificates this many days before expiry.";
    };

    renewStaggerDays = mkOption {
      type = ints.unsigned;
      default = 14;
      description = "Add a deterministic per-domain renewal offset of up to this many days.";
    };

    envFile = mkOption {
      type = nullOr str;
      default = null;
      description = "Runtime path to environment file containing ACME/DNS credentials. Must not reside in /nix/store/.";
    };

    runHooks = mkOption {
      type = lines;
      default = "";
    };

    keyFile = mkOption {
      type = str;
      default = config.dir.data + "/lego.key";
      readOnly = true;
    };

    certFile = mkOption {
      type = str;
      default = config.dir.data + "/lego.crt";
      readOnly = true;
    };

    pemFile = mkOption {
      type = str;
      default = config.dir.data + "/lego.pem";
      readOnly = true;
    };

    pemDirectory = mkOption {
      type = str;
      default = pemDir;
      readOnly = true;
      description = "Directory containing one combined certificate and key PEM per configured domain.";
    };
  };

  config = mkMerge [
    {
      assertions = [
        {
          assertion = !(cfg.enable && cfg.envFile != null && (hasPrefix "/nix/store/" cfg.envFile || hasInfix "/nix/store/" cfg.envFile));
          message = "programs.lego.envFile must be a runtime path string, not a /nix/store path: ${toString cfg.envFile}";
        }
        {
          assertion = !cfg.enable || all isValidDomain domains;
          message = "programs.lego: invalid domain entry (must be valid DNS/wildcard-DNS name without '/' or '..'): ${concatStringsSep ", " (filter (d: !(isValidDomain d)) domains)}";
        }
      ];
    }

    (mkIf cfg.enable {
      devShell.contents = [legoEnsureCerts];
    })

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
