{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (lib) mapAttrs mkOption optionalAttrs types;
  inherit (pkgs) dockerTools;

  cfg = config.dockerImages;

  preEntry = image:
    pkgs.writeShellScriptBin "pre-entry" ''
      echo preEntry: entryCommands
      ${lib.concatStringsSep "\n" image.entryCommands}

      echo preEntry: tmp
      ${pkgs.coreutils}/bin/mkdir -p /tmp/ && ${pkgs.coreutils}/bin/chmod 1777 /tmp/

      echo preEntry: done
      exec ${pkgs.dumb-init}/bin/dumb-init -- "$@"
    '';

  dockerImageOption = with types; {
    options = {
      config = mkOption {
        type = attrs;
        default = {};
      };
      contents = mkOption {
        type = listOf package;
        default = [];
      };
      entryCommands = mkOption {
        type = listOf str;
        default = [];
      };
      command = mkOption {
        type = listOf str;
        default = [];
      };
      extraCommands = mkOption {
        type = listOf str;
        default = [];
      };
      environment = mkOption {
        type = listOf str;
        default = ["SSL_CERT_FILE=${pkgs.cacert.out}/etc/ssl/certs/ca-bundle.crt"];
      };
    };
  };
in {
  imports = [];

  options = with types; {
    dockerImages = {
      baseContents = mkOption {
        type = listOf package;
        default = [];
      };
      images = mkOption {
        default = {};
        type = attrsOf (submodule dockerImageOption);
      };

      output = mkOption {
        type = attrsOf package;
        readOnly = true;
      };
    };
  };

  config = {
    dockerImages.output =
      mapAttrs (
        k: image: (dockerTools.buildLayeredImage {
          name = k;
          extraCommands = lib.concatStringsSep "\n" image.extraCommands;
          contents = cfg.baseContents ++ image.contents;
          config =
            image.config
            // optionalAttrs (image.command != []) {
              Cmd = image.command;
            }
            // {
              Entrypoint = ["${preEntry image}/bin/pre-entry"];
              Env = image.environment ++ (image.config.Env or []) ++ ["IS_DOCKER=1"];
            };
        })
      )
      config.dockerImages.images;
  };
}
