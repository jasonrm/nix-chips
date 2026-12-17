chipsInputs @ {nixpkgs, ...}: args:
import ./flakeOutputs.nix chipsInputs
(nixpkgs.lib.evalModules {
  modules =
    [./flakeOptions.nix]
    ++ (
      if builtins.isList args
      then args
      else [args]
    );
}).config
