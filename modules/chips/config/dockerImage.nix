{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (lib) mapAttrs mkOption optionalAttrs types;
  cfg = config.dockerImages;
  mkOpt = type: default: mkOption {inherit type default;};
  preEntry = image:
    pkgs.writeShellScriptBin "pre-entry" ''
      ${lib.concatStringsSep "\n" image.entryCommands}
      ${pkgs.coreutils}/bin/mkdir -p /tmp/ && ${pkgs.coreutils}/bin/chmod 1777 /tmp/
      exec ${pkgs.dumb-init}/bin/dumb-init -- "$@"
    '';
in {
  options.dockerImages = with types; {
    baseContents = mkOpt (listOf package) [];
    images = mkOpt (attrsOf (submodule {
      options = {
        config = mkOpt attrs {};
        contents = mkOpt (listOf package) [];
        entryCommands = mkOpt (listOf str) [];
        command = mkOpt (listOf str) [];
        extraCommands = mkOpt (listOf str) [];
        environment = mkOpt (listOf str) ["SSL_CERT_FILE=${pkgs.cacert.out}/etc/ssl/certs/ca-bundle.crt"];
      };
    })) {};
    output = mkOption {
      type = attrsOf package;
      readOnly = true;
    };
  };
  config.dockerImages.output = mapAttrs (name: image:
    pkgs.dockerTools.buildLayeredImage {
      inherit name;
      extraCommands = lib.concatStringsSep "\n" image.extraCommands;
      contents = cfg.baseContents ++ image.contents;
      config =
        image.config
        // optionalAttrs (image.command != []) {Cmd = image.command;}
        // {
          Entrypoint = ["${preEntry image}/bin/pre-entry"];
          Env = image.environment ++ (image.config.Env or []) ++ ["IS_DOCKER=1"];
        };
    })
  cfg.images;
}
