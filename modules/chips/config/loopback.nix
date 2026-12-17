{
  lib,
  pkgs,
  config,
  options,
  ...
}: let
  cfg = config.project;
  needsSetup = cfg.address != "127.0.0.1";
  isDarwin = pkgs.stdenv.hostPlatform.isDarwin;

  hasTaskfile = options ? programs && options.programs ? taskfile;

  loopback-setup = pkgs.writeShellScriptBin "loopback-setup" (
    if isDarwin
    then ''
      set -euo pipefail

      # Add loopback alias on macOS (requires sudo)
      if /sbin/ifconfig lo0 2>/dev/null | ${pkgs.gnugrep}/bin/grep -F "inet ${cfg.address} " >/dev/null; then
        if [ "''${NIX_CHIPS_VERBOSE:-0}" = 1 ]; then
          echo "Loopback alias ${cfg.address} already configured on lo0"
        fi
      else
        echo "Adding loopback alias ${cfg.address} to lo0..."
        sudo /sbin/ifconfig lo0 alias ${cfg.address}
        echo "Done."
      fi
    ''
    else ''
      set -euo pipefail

      # Linux routes all of 127.0.0.0/8 natively
      if [ "''${NIX_CHIPS_VERBOSE:-0}" = 1 ]; then
        echo "Loopback address ${cfg.address} is available (Linux handles 127.0.0.0/8 natively)"
      fi
    ''
  );

  loopback-check = pkgs.writeShellScriptBin "loopback-check" (
    if isDarwin
    then ''
      set -euo pipefail

      if ! /sbin/ifconfig lo0 2>/dev/null | ${pkgs.gnugrep}/bin/grep -F "inet ${cfg.address} " >/dev/null; then
        echo "" >&2
        echo "WARNING: Loopback address ${cfg.address} is not configured on lo0." >&2
        echo "Services will fail to bind. Run: loopback-setup (or task loopback-setup)" >&2
        echo "" >&2
        exit 1
      fi
    ''
    else ''
      set -euo pipefail

      # Linux routes all of 127.0.0.0/8 natively, nothing to check
    ''
  );
in {
  config = lib.mkIf needsSetup (lib.mkMerge [
    {
      devShell.contents = [loopback-setup loopback-check];
    }
    (lib.mkIf isDarwin {
      devShell.hooks.loopback-check = {
        phase = "setup";
        when = "always";
        onError = "warn";
        script = ''
          ${loopback-check}/bin/loopback-check
        '';
      };
    })
    (lib.optionalAttrs hasTaskfile {
      programs.taskfile.config.tasks = {
        loopback-setup = {
          desc = "Configure the project loopback address";
          cmds = ["${loopback-setup}/bin/loopback-setup"];
        };

        dev.deps = ["loopback-setup"];
      };
    })
  ]);
}
