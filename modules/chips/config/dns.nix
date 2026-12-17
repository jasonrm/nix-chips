{
  lib,
  pkgs,
  config,
  options,
  ...
}: let
  cfg = config.project;
  isDarwin = pkgs.stdenv.hostPlatform.isDarwin;

  hasSupervisord = options ? programs && options.programs ? supervisord;
  hasTaskfile = options ? programs && options.programs ? taskfile;

  resolverFile = "/etc/resolver/${cfg.domainSuffix}";
  resolverContent = "nameserver ${cfg.address}\nport ${toString config.ports.dns}";

  dns-setup = pkgs.writeShellScriptBin "dns-setup" (
    if isDarwin
    then ''
      set -euo pipefail

      expected=$(printf '%s\n' "${resolverContent}")

      if [ -f "${resolverFile}" ] && [ "$(cat "${resolverFile}")" = "$expected" ]; then
        if [ "''${NIX_CHIPS_VERBOSE:-0}" = 1 ]; then
          echo "Resolver file ${resolverFile} already up to date"
        fi
      else
        echo "Creating ${resolverFile}..."
        [ -d /etc/resolver ] || sudo mkdir -p /etc/resolver
        printf '%s\n' "$expected" | sudo tee "${resolverFile}" > /dev/null
        echo "Done."
      fi
    ''
    else ''
      set -euo pipefail

      echo "DNS resolver setup is manual on Linux."
      echo "Configure your local resolver (e.g. systemd-resolved or NetworkManager dnsmasq) to forward *.${cfg.domainSuffix} to ${cfg.address}:${toString config.ports.dns}."
    ''
  );

  check-dns = pkgs.writeShellScriptBin "check-dns" ''
    set -euo pipefail

    expected="${cfg.address}"
    domain="${cfg.domainSuffix}"
    failed=""

    resolve_host() {
      local target="$1"
      ${
      if isDarwin
      then ''
        /usr/bin/dscacheutil -q host -a name "$target" 2>/dev/null \
          | ${pkgs.gawk}/bin/awk '/^ip_address:/ { if (!found) { print $2; found = 1 } }'
      ''
      else ''
        ${pkgs.getent}/bin/getent ahostsv4 "$target" 2>/dev/null \
          | ${pkgs.gawk}/bin/awk 'NR == 1 { print $1 }'
      ''
    }
    }

    echo "Checking DNS resolution for project domain: $domain"
    echo "Expected address: $expected"
    echo ""

    root_result=$(resolve_host "$domain") || root_result=""
    if [ "$root_result" = "$expected" ]; then
      echo "OK: $domain -> $root_result"
    else
      echo "FAIL: $domain -> ''${root_result:-<no result>} (expected $expected)"
      failed=1
    fi

    probe="nix-chips-dns-check-$$-$RANDOM"
    wildcard_domain="$probe.$domain"
    wildcard_result=$(resolve_host "$wildcard_domain") || wildcard_result=""
    if [ "$wildcard_result" = "$expected" ]; then
      echo "OK: *.$domain -> $wildcard_result (tested $wildcard_domain)"
    else
      echo "FAIL: *.$domain -> ''${wildcard_result:-<no result>} (expected $expected, tested $wildcard_domain)"
      failed=1
    fi

    if [ -n "$failed" ]; then
      exit 1
    fi
  '';
in {
  options.project.dns = {
    enable = lib.mkEnableOption "local DNS resolution via dnsmasq";
  };

  config = lib.mkMerge [
    {
      devShell.contents = [check-dns];
    }
    (lib.mkIf cfg.dns.enable (lib.mkMerge [
      {
        devShell.contents = [dns-setup];

        ports.allocations.dns = {
          port = config.ports.dns;
          host = cfg.address;
          owner = "dns";
        };
      }
      (lib.optionalAttrs hasSupervisord {
        programs.supervisord.programs.dnsmasq = {
          command = "${pkgs.dnsmasq}/bin/dnsmasq --no-daemon --no-resolv --no-hosts --bind-interfaces --address=/${cfg.domainSuffix}/${cfg.address} --listen-address=${cfg.address} --port=${toString config.ports.dns}";
        };
      })
      (lib.optionalAttrs hasTaskfile {
        programs.taskfile.config.tasks = lib.mkMerge [
          {
            dns-setup = {
              desc = "Configure the project DNS resolver";
              cmds = ["${dns-setup}/bin/dns-setup"];
            };
          }
          (lib.mkIf isDarwin {
            dev.deps = ["dns-setup"];
          })
        ];
      })
    ]))
  ];
}
