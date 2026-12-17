{
  pkgs,
  lib,
  self,
}: let
  inherit (lib.filesystem) listFilesRecursive;

  repoRoot = toString ../.;
  nixpkgsRoot = toString pkgs.path;

  isVisibleNix = path: let
    rel = lib.removePrefix (repoRoot + "/") (toString path);
    parts = lib.splitString "/" rel;
  in
    lib.hasSuffix ".nix" (builtins.baseNameOf path)
    && !(builtins.any (part: lib.hasPrefix "_" part) parts);

  nixFilesIn = directory:
    if builtins.pathExists directory
    then builtins.filter isVisibleNix (listFilesRecursive directory)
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

  compatLib = lib // {mdDoc = lib.id;};

  evaluated = lib.evalModules {
    modules =
      [
        (pkgs.path + "/lib/modules/generic/assertions.nix")
        (pkgs.path + "/lib/modules/generic/meta-maintainers.nix")
      ]
      ++ nixChipModules
      ++ nixosShimModules
      ++ sharedChipModules
      ++ [
        ({...}: {_module.check = false;})
      ];
    specialArgs = {
      inherit pkgs;
      targetPkgs = pkgs;
      deploy = {
        env = "default";
        namespace = "default";
        baseDomain = "preview.example.com";
        src = null;
        targetSystem = "x86_64-linux";
        rev = "";
      };
      inputs = {};
      lib = compatLib;
      system = pkgs.stdenv.hostPlatform.system;
      chips = self;
      modulesPath = pkgs.path + "/nixos/modules";
    };
  };

  transformDecl = decl: let
    declStr = builtins.unsafeDiscardStringContext (toString decl);
  in
    if lib.hasPrefix (repoRoot + "/") declStr
    then lib.removePrefix (repoRoot + "/") declStr
    else if lib.hasPrefix (nixpkgsRoot + "/") declStr
    then "nixpkgs/" + lib.removePrefix (nixpkgsRoot + "/") declStr
    else declStr;

  isFuncLike = v:
    builtins.isFunction v
    || (builtins.isAttrs v && v ? __functor);

  isPkgsLike = v:
    builtins.isAttrs v
    && (
      (v._type or null)
      == "pkgs"
      || (v ? stdenv && v ? callPackage)
      || v ? legacyPackages
    );

  sanitizeNixValue = depth: rawVal:
    if isFuncLike rawVal
    then {
      _type = "special";
      kind = "function";
    }
    else if lib.isDerivation rawVal
    then {
      _type = "special";
      kind = "derivation";
      name = rawVal.name or (builtins.baseNameOf (builtins.unsafeDiscardStringContext (toString rawVal)));
    }
    else if isPkgsLike rawVal
    then {
      _type = "special";
      kind = "complex";
    }
    else if builtins.isPath rawVal
    then builtins.unsafeDiscardStringContext (toString rawVal)
    else if builtins.isList rawVal
    then
      if depth > 8
      then {
        _type = "special";
        kind = "complex";
      }
      else map (sanitizeNixValue (depth + 1)) rawVal
    else if builtins.isAttrs rawVal
    then
      if depth > 8
      then {
        _type = "special";
        kind = "complex";
      }
      else
        lib.mapAttrs (
          _: v: let
            t = builtins.tryEval (sanitizeNixValue (depth + 1) v);
          in
            if t.success
            then t.value
            else {
              _type = "special";
              kind = "error";
            }
        )
        rawVal
    else if builtins.isString rawVal
    then builtins.unsafeDiscardStringContext rawVal
    else rawVal;

  serializeNixValue = rawVal: let
    tried = builtins.tryEval (
      if isFuncLike rawVal
      then {
        ok = true;
        special = true;
        value = {
          _type = "special";
          kind = "function";
        };
      }
      else if lib.isDerivation rawVal
      then {
        ok = true;
        special = true;
        value = {
          _type = "special";
          kind = "derivation";
          name = rawVal.name or (builtins.baseNameOf (builtins.unsafeDiscardStringContext (toString rawVal)));
        };
      }
      else if isPkgsLike rawVal
      then {
        ok = true;
        special = true;
        value = {
          _type = "special";
          kind = "complex";
        };
      }
      else let
        sanitized = sanitizeNixValue 0 rawVal;
        j = builtins.tryEval (builtins.toJSON sanitized);
      in
        if j.success
        then {
          ok = true;
          special = false;
          value = builtins.fromJSON (builtins.unsafeDiscardStringContext j.value);
        }
        else {
          ok = true;
          special = true;
          value = {
            _type = "special";
            kind = "complex";
          };
        }
    );
  in
    if tried.success
    then tried.value
    else {
      ok = true;
      special = true;
      value = {
        _type = "special";
        kind = "error";
      };
    };

  safeGetDefaultText = fullName: opt: let
    tried = builtins.tryEval (
      if opt ? defaultText
      then serializeNixValue opt.defaultText
      else {ok = false;}
    );
  in
    if tried.success
    then tried.value
    else {ok = false;};

  safeGetDefault = fullName: opt: let
    dt = safeGetDefaultText fullName opt;
    hasLiteralDefaultText =
      dt.ok
      && builtins.isAttrs dt.value
      && ((dt.value._type or null) == "literalExpression" || (dt.value._type or null) == "literalMD");
    # These instance submodules index outer config maps by placeholder `name` ("‹name›")
    # during getSubOptions, causing non-catchable missing-attribute errors in Nix.
    skipUnsafeDefault =
      hasLiteralDefaultText
      || lib.hasPrefix "services.php.instances." fullName
      || lib.hasPrefix "services.vite.instances." fullName
      || lib.hasPrefix "services.sql-tap.instances." fullName;
  in
    if skipUnsafeDefault
    then
      if dt.ok
      then {
        ok = true;
        inherit (dt) value;
      }
      else {ok = false;}
    else let
      tried = builtins.tryEval (
        if !(opt ? default)
        then {ok = false;}
        else serializeNixValue opt.default
      );
    in
      if tried.success
      then tried.value
      else {
        ok = true;
        value = {
          _type = "special";
          kind = "error";
        };
      };

  safeGetExample = opt: let
    tried = builtins.tryEval (
      if !(opt ? example)
      then {ok = false;}
      else let
        s = serializeNixValue opt.example;
      in
        if s.ok && !(s.special or false)
        then {
          ok = true;
          inherit (s) value;
        }
        else {ok = false;}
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

  # Walk options tree with ancestor cycle detection (no arbitrary depth cap)
  walkOptions = visited: prefix: tree: let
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
            typeDesc = safeGetType val;
            subOptionsTried = builtins.tryEval (
              if val ? type && val.type ? getSubOptions
              then val.type.getSubOptions (safeGetLoc fullName val)
              else {}
            );
            subTree =
              if subOptionsTried.success && builtins.isAttrs subOptionsTried.value
              then subOptionsTried.value
              else {};
            subNamesTried = builtins.tryEval (builtins.attrNames subTree);
            subNames =
              if subNamesTried.success
              then subNamesTried.value
              else [];
            sig = {
              kind = "opt";
              inherit decls typeDesc subNames;
            };
            subOptions =
              if subNames == [] || builtins.elem sig visited
              then {}
              else let
                subTried = builtins.tryEval (walkOptions (visited ++ [sig]) fullName subTree);
              in
                if subTried.success
                then subTried.value
                else {};
            currentOption =
              if hasChips
              then let
                def = safeGetDefault fullName val;
                dt = safeGetDefaultText fullName val;
                ex = safeGetExample val;
              in {
                ${fullName} =
                  {
                    declarations = decls;
                    type = typeDesc;
                    description = safeGetDesc val;
                    readOnly = safeGetReadOnly val;
                  }
                  // lib.optionalAttrs def.ok {
                    default = def.value;
                  }
                  // lib.optionalAttrs dt.ok {
                    defaultText = dt.value;
                  }
                  // lib.optionalAttrs ex.ok {
                    example = ex.value;
                  };
              }
              else {};
          in
            acc // currentOption // subOptions
          else let
            isAttrsTried = builtins.tryEval (builtins.isAttrs val && !(val ? _type) && !(lib.isDerivation val));
          in
            if isAttrsTried.success && isAttrsTried.value
            then let
              attrNamesTried = builtins.tryEval (builtins.attrNames val);
              attrNames =
                if attrNamesTried.success
                then attrNamesTried.value
                else [];
              sig = {
                kind = "attr";
                inherit name attrNames;
              };
            in
              if attrNames == [] || builtins.elem sig visited
              then acc
              else let
                subTried = builtins.tryEval (walkOptions (visited ++ [sig]) fullName val);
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
      "devShell"
      "dir"
      "dockerImages"
      "nomadJobs"
      "ports"
      "programs"
      "project"
      "secrets"
      "services"
      "toolchains"
      "workspace"
    ])
  evaluated.options;

  allOptions = walkOptions [] "" relevantOpts;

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
      _: info:
        info
        // {
          hasDefault = info ? default;
        }
    )
    (walkOptions [] "" (removeAttrs mkFlakeEvaluated.options ["_module"]));

  traefikLib = import ../lib/traefik.nix {inherit lib;};
  traefikDocs = {
    withDomains = {
      name = "lib.traefik.withDomains";
      type = "list of string -> list of string -> list of string";
      description = "Generate a list of Traefik v3 `HostRegexp` matcher strings for every combination of subdomain prefixes and domains.";
      example = ''chips.lib.traefik.withDomains [ "api" "app" ] [ "bitnix.dev" ]'';
      snippet = ''chips.lib.traefik.withDomains [ "api" "app" ] [ "bitnix.dev" ]'';
      readOnly = true;
      declarations = ["lib/traefik.nix"];
    };
    hostRegexp = {
      name = "lib.traefik.hostRegexp";
      type = "list of string -> list of string -> string";
      description = "Join `lib.traefik.withDomains prefixes domains` with `||` into a single Traefik router rule expression.";
      example = ''chips.lib.traefik.hostRegexp [ "api" "app" ] [ "bitnix.dev" ]'';
      snippet = ''chips.lib.traefik.hostRegexp [ "api" "app" ] [ "bitnix.dev" ]'';
      readOnly = true;
      declarations = ["lib/traefik.nix"];
    };
  };
  libTraefikEntries =
    map (
      fnName:
        traefikDocs.${
          fnName
        }
        or {
          name = "lib.traefik.${fnName}";
          type = "function";
          description = "Helper exported on `chips.lib.traefik`.";
          readOnly = true;
          declarations = ["lib/traefik.nix"];
        }
    )
    (builtins.attrNames traefikLib);

  appFiles = nixFilesIn ../apps;
  appDocs = {
    deploy = {
      type = "flake app";
      description = "Deploy Nix-built Nomad jobs and sync encrypted secrets via the chips-deploy CLI.";
      example = "nix run github:jasonrm/nix-chips#deploy -- --env preview";
      snippet = "nix run github:jasonrm/nix-chips#deploy -- --help";
    };
    init-dev-shell = {
      type = "flake app";
      description = "Scaffold a developer-specific devShell file under nix/devShells/<github-username>/default.nix.";
      example = "nix run github:jasonrm/nix-chips#init-dev-shell -- <github-username>";
      snippet = "nix run github:jasonrm/nix-chips#init-dev-shell -- <github-username>";
    };
  };
  appEntries =
    map (
      appPath: let
        rel = transformDecl appPath;
        appName = lib.removeSuffix ".nix" (builtins.baseNameOf appPath);
        meta = appDocs.${appName} or {};
      in {
        name = "apps.${appName}";
        type = meta.type or "flake app";
        description = meta.description or "Flake app defined in ${rel}.";
        example = meta.example or "nix run github:jasonrm/nix-chips#${appName}";
        snippet = meta.snippet or "nix run github:jasonrm/nix-chips#${appName}";
        readOnly = true;
        declarations = [rel];
      }
    )
    appFiles;

  optionsJsonFile = pkgs.writeText "options.json" (builtins.toJSON documentableOptions);
  mkFlakeOptionsJsonFile = pkgs.writeText "mk-flake-options.json" (builtins.toJSON mkFlakeOptions);
  libTraefikJsonFile = pkgs.writeText "lib-traefik.json" (builtins.toJSON libTraefikEntries);
  appsJsonFile = pkgs.writeText "apps.json" (builtins.toJSON appEntries);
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
    mkdir -p $out/lib

    cp ${optionsJsonFile} $out/options.json
    cp ${moduleInventoryJsonFile} $out/module-inventory.json

    cd $out
    ${pkgs.bun}/bin/bun run ${splitScript} \
      $out/options.json \
      $out \
      $out/module-inventory.json \
      ${mkFlakeOptionsJsonFile} \
      ${libTraefikJsonFile} \
      ${appsJsonFile}
  ''
