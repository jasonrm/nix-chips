{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mapAttrsToList mkIf mkOption types;
  cfg = config.project.directories;
  chipsSync = pkgs.chips-sync or (pkgs.callPackage ../../../sync {});
  root =
    if config.dir.project == null || config.dir.project == "/dev/null"
    then null
    else config.dir.project;
  manifest = pkgs.writeText "chips-dirs-manifest.json" (builtins.toJSON {
    inherit root;
    directories =
      mapAttrsToList (path: d: {
        inherit path;
        inherit (d) mode;
      })
      cfg;
  });
in {
  options.project.directories = mkOption {
    type = types.attrsOf (types.submodule {
      options.mode = mkOption {
        type = types.str;
        default = "0755";
      };
    });
    default = {};
  };

  config = mkIf (cfg != {}) {
    assertions =
      mapAttrsToList (path: d: {
        assertion = path != "" && builtins.match "0?[0-7]{3,4}" d.mode != null;
        message = "project.directories.${path}: invalid path or octal mode '${d.mode}'";
      })
      cfg;
    devShell.hooks.chips-dirs = {
      phase = "dirs";
      script = "${chipsSync}/bin/chips-sync dirs --manifest ${manifest}";
    };
  };
}
