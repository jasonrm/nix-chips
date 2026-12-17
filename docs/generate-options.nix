{
  pkgs,
  lib,
  self,
}: let
  inherit (lib.filesystem) listFilesRecursive;

  onlyNix = baseName: (lib.hasSuffix ".nix" baseName);
  nixFilesIn = directory:
    if builtins.pathExists directory
    then builtins.filter onlyNix (listFilesRecursive directory)
    else [];

  nixChipModules = nixFilesIn ../modules/chips;
  nixosShimModules = nixFilesIn ../modules/nixos-shims;
  sharedChipModules = nixFilesIn ../modules/shared;
  nixosModules = nixFilesIn ../modules/nixos;
  nixDarwinModules = nixFilesIn ../modules/nix-darwin;
  homeManagerModules = nixFilesIn ../modules/home-manager;
  publicModules =
    nixChipModules
    ++ sharedChipModules
    ++ nixosModules
    ++ nixDarwinModules
    ++ homeManagerModules;

  repoRoot = toString ../.;

  compatLib = lib // {mdDoc = lib.id;};

  evaluated = lib.evalModules {
    modules =
      nixChipModules
      ++ nixosShimModules
      ++ sharedChipModules
      ++ [
        ({...}: {_module.check = false;})
      ];
    specialArgs = {
      inherit pkgs;
      lib = compatLib;
      system = pkgs.stdenv.hostPlatform.system;
      chips = self;
      modulesPath = pkgs.path + "/nixos/modules";
    };
  };

  transformDecl = decl: let
    declStr = toString decl;
  in
    if lib.hasPrefix repoRoot declStr
    then lib.removePrefix (repoRoot + "/") declStr
    else declStr;

  # Do not read service option defaults here. Some service defaults depend on
  # config values that are intentionally absent from this documentation eval.
  safeGetDefault = name: opt:
    if lib.hasPrefix "services." name
    then {ok = false;}
    else let
      tried = builtins.tryEval (
        if !(opt ? default)
        then {ok = false;}
        else let
          v = builtins.tryEval opt.default;
        in
          if !v.success
          then {
            ok = true;
            value = "«error»";
          }
          else if builtins.isFunction v.value
          then {
            ok = true;
            value = "«function»";
          }
          else let
            j = builtins.tryEval (builtins.toJSON v.value);
          in
            if j.success
            then {
              ok = true;
              value = v.value;
            }
            else {
              ok = true;
              value = "«complex»";
            }
      );
    in
      if tried.success
      then tried.value
      else {ok = false;};

  safeGetType = opt: let
    tried = builtins.tryEval (opt.type.description or "unknown");
  in
    if tried.success
    then tried.value
    else "unknown";

  safeGetDesc = opt: let
    tried = builtins.tryEval (
      if opt ? description && builtins.isString opt.description
      then opt.description
      else ""
    );
  in
    if tried.success
    then tried.value
    else "";

  safeGetReadOnly = opt: let
    tried = builtins.tryEval (opt.readOnly or false);
  in
    if tried.success
    then tried.value
    else false;

  safeGetLoc = name: opt: let
    tried = builtins.tryEval (opt.loc or (lib.splitString "." name));
  in
    if tried.success
    then tried.value
    else lib.splitString "." name;

  safeGetDecls = opt: let
    tried = builtins.tryEval (map transformDecl (opt.declarations or []));
  in
    if tried.success
    then tried.value
    else [];

  isChipsDecl = d:
    lib.hasPrefix "modules/chips/" d
    || lib.hasPrefix "modules/shared/" d
    || lib.hasPrefix "modules/nixos/" d
    || lib.hasPrefix "modules/nix-darwin/" d
    || lib.hasPrefix "modules/home-manager/" d
    || d == "lib/flakeOptions.nix";

  # Walk options tree (limited depth, limited scope)
  walkOptions = depth: prefix: tree:
    if depth > 6
    then {}
    else let
      namesTried = builtins.tryEval (builtins.attrNames tree);
      names =
        if namesTried.success
        then namesTried.value
        else [];
    in
      builtins.foldl' (
        acc: name: let
          valTried = builtins.tryEval tree.${name};
        in
          if !valTried.success
          then acc
          else let
            val = valTried.value;
            fullName =
              if prefix == ""
              then name
              else "${prefix}.${name}";
            isOptTried = builtins.tryEval (val ? _type && val._type == "option");
            isOpt = isOptTried.success && isOptTried.value;
          in
            if isOpt
            then let
              decls = safeGetDecls val;
              hasChips = builtins.any isChipsDecl decls;
              subOptionsTried = builtins.tryEval (
                if val ? type && val.type ? getSubOptions
                then val.type.getSubOptions (safeGetLoc fullName val)
                else {}
              );
              subOptions =
                if subOptionsTried.success
                then let
                  subTried = builtins.tryEval (walkOptions (depth + 1) fullName subOptionsTried.value);
                in
                  if subTried.success
                  then subTried.value
                  else {}
                else {};
              currentOption =
                if hasChips
                then let
                  def = safeGetDefault fullName val;
                in {
                  ${fullName} =
                    {
                      declarations = decls;
                      type = safeGetType val;
                      description = safeGetDesc val;
                      readOnly = safeGetReadOnly val;
                    }
                    // lib.optionalAttrs def.ok {
                      default = def.value;
                    };
                }
                else {};
            in
              acc // currentOption // subOptions
            else let
              isAttrsTried = builtins.tryEval (builtins.isAttrs val && !(val ? _type));
            in
              if isAttrsTried.success && isAttrsTried.value
              then let
                subTried = builtins.tryEval (walkOptions (depth + 1) fullName val);
              in
                if subTried.success
                then acc // subTried.value
                else acc
              else acc
      ) {}
      names;

  # Only walk trees with chips-declared options
  relevantOpts = lib.filterAttrs (n: _:
    builtins.elem n [
      "arcanum"
      "devShell"
      "dir"
      "dockerImages"
      "nomadJobs"
      "ports"
      "programs"
      "project"
      "services"
    ])
  evaluated.options;

  allOptions = walkOptions 0 "" relevantOpts;

  # Filter out internal options
  documentableOptions =
    lib.filterAttrs (
      name: _:
        !(lib.hasPrefix "_" name)
    )
    allOptions;

  mkFlakeEvaluated = lib.evalModules {
    modules = [
      ../lib/flakeOptions.nix
    ];
  };

  mkFlakeOptions =
    lib.mapAttrs (
      name: info: let
        default =
          if !(info ? default)
          then null
          else if builtins.isString info.default
          then info.default
          else builtins.toJSON info.default;
      in
        removeAttrs info ["default"]
        // {
          hasDefault = info ? default;
        }
        // lib.optionalAttrs (info ? default) {
          inherit default;
        }
    )
    (walkOptions 0 "" (removeAttrs mkFlakeEvaluated.options ["_module"]));

  optionsJsonFile = pkgs.writeText "options.json" (builtins.toJSON documentableOptions);
  mkFlakeOptionsJsonFile = pkgs.writeText "mk-flake-options.json" (builtins.toJSON mkFlakeOptions);
  moduleInventoryJsonFile =
    pkgs.writeText "module-inventory.json"
    (builtins.toJSON (
      map (
        moduleFile:
          lib.removeSuffix ".nix" (
            lib.removePrefix "modules/" (
              transformDecl moduleFile
            )
          )
      )
      publicModules
    ));

  splitScript = ./split-options.ts;
in
  pkgs.runCommand "docs-data" {
    nativeBuildInputs = [pkgs.bun];
  } ''
    mkdir -p $out

    cp ${optionsJsonFile} $out/options.json
    cp ${moduleInventoryJsonFile} $out/module-inventory.json

    mkdir -p $out/lib
    cp ${mkFlakeOptionsJsonFile} $out/lib/mkFlake.json

    cd $out
    ${pkgs.bun}/bin/bun run ${splitScript} $out/options.json $out $out/module-inventory.json
  ''
