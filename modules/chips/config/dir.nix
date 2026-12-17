{
  lib,
  pkgs,
  config,
  chips,
  ...
}: let
  cfg = config.dir;
in
  with lib; {
    imports = [];

    options = with types; {
      dir = {
        project = mkOption {
          type = nullOr str;
          default = "/dev/null";
        };

        data = mkOption {
          type = str;
          default =
            if cfg.project != null
            then cfg.project + "/.chips"
            else ".chips";
        };

        log = mkOption {
          type = str;
          default = "${cfg.data}/logs";
        };

        ensureExists = mkOption {
          type = listOf str;
          default = [];
        };
      };

      workspace = {
        root = mkOption {
          type = nullOr str;
          default = cfg.project;
        };

        repositories = mkOption {
          type = attrsOf str;
          default = {};
        };

        allowJjWorkspaces = mkOption {
          type = bool;
          default = false;
        };
      };
    };

    config = mkIf (cfg.project != null && cfg.project != "/dev/null") {
      devShell.environment = [
        "NIX_CHIPS_DIR_PROJECT=${cfg.project}"
        "NIX_CHIPS_DIR_DATA=${cfg.data}"
      ];
      dir.ensureExists = [cfg.data];
      devShell.shellHooks = mkBefore ''
        mkdir -p ${lib.concatStringsSep " " (map lib.escapeShellArg cfg.ensureExists)}
        echo '*' > ${lib.escapeShellArg "${cfg.data}/.gitignore"}
      '';
    };
  }
