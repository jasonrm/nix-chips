{
  lib,
  pkgs,
  config,
  options,
  ...
}: let
  cfg = config.project;
  isDarwin = pkgs.stdenv.hostPlatform.isDarwin;
  hasLo0 = ''/sbin/ifconfig lo0 2>/dev/null | ${pkgs.gnugrep}/bin/grep -Fq "inet ${cfg.address} "'';
  mkBin = name: darwinBody:
    pkgs.writeShellScriptBin name (
      if isDarwin
      then "set -euo pipefail\n${darwinBody}"
      else "exit 0"
    );
  loopback-setup = mkBin "loopback-setup" "${hasLo0} || sudo /sbin/ifconfig lo0 alias ${cfg.address}";
  loopback-check = mkBin "loopback-check" ''${hasLo0} || { echo "WARNING: Loopback ${cfg.address} not configured on lo0. Run: loopback-setup" >&2; exit 1; }'';
in {
  config = lib.mkIf (cfg.address != "127.0.0.1") (
    {
      devShell =
        {contents = [loopback-setup loopback-check];}
        // lib.optionalAttrs isDarwin {
          hooks.loopback-check = {
            phase = "setup";
            when = "always";
            onError = "warn";
            script = "${loopback-check}/bin/loopback-check";
          };
        };
    }
    // lib.optionalAttrs (options ? programs && options.programs ? taskfile) {
      programs.taskfile.config.tasks = {
        loopback-setup = {
          desc = "Configure the project loopback address";
          cmds = ["${loopback-setup}/bin/loopback-setup"];
        };
        dev.deps = ["loopback-setup"];
      };
    }
  );
}
