{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mapAttrsToList mkIf mkOption types;

  cfg = config.project.directories;
  chipsSync = pkgs.chips-sync or (pkgs.callPackage ../../../sync {});

  projectRoot =
    if config.dir.project == null || config.dir.project == "/dev/null"
    then null
    else config.dir.project;

  manifest = pkgs.writeText "chips-dirs-manifest.json" (builtins.toJSON {
    root = projectRoot;
    directories =
      mapAttrsToList (path: dirCfg: {
        inherit path;
        inherit (dirCfg) mode;
      })
      cfg;
  });
in {
  options.project.directories = mkOption {
    type = types.attrsOf (types.submodule {
      options.mode = mkOption {
        type = types.str;
        default = "0755";
        description = "Octal directory permissions mode.";
      };
    });
    default = {};
    description = "Directories to create and chmod during devShell initialization.";
  };

  config = mkIf (cfg != {}) {
    assertions =
      mapAttrsToList (path: dirCfg: {
        assertion = path != "" && builtins.match "0?[0-7]{3,4}" dirCfg.mode != null;
        message = "project.directories.${path}: path must be non-empty and mode must be a 3-4 digit octal string (got '${dirCfg.mode}')";
      })
      cfg;

    devShell.hooks.chips-dirs = {
      phase = "dirs";
      script = ''
        ${chipsSync}/bin/chips-sync dirs --manifest ${manifest}
      '';
    };
  };
}
