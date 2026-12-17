{
  lib,
  pkgs,
  config,
  options,
  ...
}: let
  cfg = config.project;
  isDarwin = pkgs.stdenv.hostPlatform.isDarwin;
  rf = "/etc/resolver/${cfg.domainSuffix}";
  dns-setup = pkgs.writeShellScriptBin "dns-setup" (
    if isDarwin
    then ''
      set -euo pipefail; exp=$(printf 'nameserver %s\nport %s\n' "${cfg.address}" "${toString config.ports.dns}")
      if [ ! -f "${rf}" ] || [ "$(cat "${rf}")" != "$exp" ]; then [ -d /etc/resolver ] || sudo mkdir -p /etc/resolver; printf '%s\n' "$exp" | sudo tee "${rf}" >/dev/null; fi
    ''
    else ''echo "Configure your Linux resolver to forward *.${cfg.domainSuffix} to ${cfg.address}:${toString config.ports.dns}."''
  );
  resCmd =
    if isDarwin
    then "/usr/bin/dscacheutil -q host -a name \"$h\" 2>/dev/null | ${pkgs.gawk}/bin/awk '/^ip_address:/ { print $2; exit }'"
    else "${pkgs.getent}/bin/getent ahostsv4 \"$h\" 2>/dev/null | ${pkgs.gawk}/bin/awk 'NR == 1 { print $1 }'";
  check-dns = pkgs.writeShellScriptBin "check-dns" ''
    set -euo pipefail; failed=""
    for h in "${cfg.domainSuffix}" "nix-chips-dns-check-$$-$RANDOM.${cfg.domainSuffix}"; do
      res=$(${resCmd}) || res=""
      if [ "$res" = "${cfg.address}" ]; then echo "OK: $h -> $res"; else echo "FAIL: $h -> ''${res:-<none>} (expected ${cfg.address})"; failed=1; fi
    done
    [ -z "$failed" ]
  '';
in {
  options.project.dns.enable = lib.mkEnableOption "local DNS resolution via dnsmasq";
  config = lib.mkMerge [
    {devShell.contents = [check-dns];}
    (lib.mkIf cfg.dns.enable {
      devShell.contents = [dns-setup];
      ports.allocations.dns = {
        port = config.ports.dns;
        host = cfg.address;
        owner = "dns";
      };
    })
    (lib.optionalAttrs (options ? programs && options.programs ? supervisord) (lib.mkIf cfg.dns.enable {
      programs.supervisord.programs.dnsmasq.command = "${pkgs.dnsmasq}/bin/dnsmasq --no-daemon --no-resolv --no-hosts --bind-interfaces --address=/${cfg.domainSuffix}/${cfg.address} --listen-address=${cfg.address} --port=${toString config.ports.dns}";
    }))
    (lib.optionalAttrs (options ? programs && options.programs ? taskfile) (lib.mkIf cfg.dns.enable {
      programs.taskfile.config.tasks =
        {
          dns-setup = {
            desc = "Configure the project DNS resolver";
            cmds = ["${dns-setup}/bin/dns-setup"];
          };
        }
        // lib.optionalAttrs isDarwin {dev.deps = ["dns-setup"];};
    }))
  ];
}
