chipsInputs @ {nixpkgs, ...}: argsOrList: let
  userModules =
    if builtins.isList argsOrList
    then argsOrList
    else [argsOrList];
  evaluated = nixpkgs.lib.evalModules {
    modules =
      [
        ./flakeOptions.nix
      ]
      ++ userModules;
  };
in
  import ./flakeOutputs.nix chipsInputs evaluated.config
