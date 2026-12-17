{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) isDerivation mapAttrsToList mkIf mkOption types;

  cfg = config.project.shims;
  chipsSync = pkgs.chips-sync or (pkgs.callPackage ../../../sync {});

  resolveTarget = val:
    if isDerivation val && val ? meta.mainProgram && val.meta.mainProgram != null
    then "${val}/bin/${val.meta.mainProgram}"
    else "${val}";

  manifest = pkgs.writeText "chips-shims-manifest.json" (builtins.toJSON {
    binDir = "${config.dir.data}/bin";
    shims =
      mapAttrsToList (name: val: {
        inherit name;
        target = resolveTarget val;
      })
      cfg;
  });
in {
  options.project.shims = mkOption {
    type = types.attrsOf (types.either types.package types.path);
    default = {};
    description = "Named executable symlinks installed into \${dir.data}/bin.";
  };

  config = mkIf (cfg != {}) {
    assertions =
      mapAttrsToList (name: _: {
        assertion =
          name
          != ""
          && name != "."
          && name != ".."
          && !(lib.hasInfix "/" name);
        message = "project.shims.${name}: shim name must be a single path component";
      })
      cfg;

    devShell.hooks.chips-shims = {
      phase = "files";
      script = ''
        ${chipsSync}/bin/chips-sync shims --manifest ${manifest}
      '';
    };
  };
}
