{
  pkgs,
  lib,
  self,
}: let
  repoRoot = toString ../.;
  nixpkgsRoot = toString pkgs.path;
  moduleDirs = ["chips" "shared" "nixos" "nix-darwin" "home-manager"];
  unsafeDefPrefixes = ["services.php.instances." "services.vite.instances." "services.sql-tap.instances."];
  topAttrs = ["devShell" "dir" "dockerImages" "nomadJobs" "ports" "programs" "project" "secrets" "services" "toolchains" "workspace"];

  tryOr = fallback: val: let
    t = builtins.tryEval val;
  in
    if t.success
    then t.value
    else fallback;

  nixFilesIn = dir:
    lib.optionals (builtins.pathExists dir) (
      builtins.filter (
        p:
          lib.hasSuffix ".nix" (builtins.baseNameOf p)
          && !(builtins.any (lib.hasPrefix "_") (lib.splitString "/" (lib.removePrefix "${repoRoot}/" (toString p))))
      ) (lib.filesystem.listFilesRecursive dir)
    );

  transformDecl = decl: let
    s = builtins.unsafeDiscardStringContext (toString decl);
  in
    if lib.hasPrefix "${repoRoot}/" s
    then lib.removePrefix "${repoRoot}/" s
    else if lib.hasPrefix "${nixpkgsRoot}/" s
    then "nixpkgs/${lib.removePrefix "${nixpkgsRoot}/" s}"
    else s;

  special = kind: {
    _type = "special";
    inherit kind;
  };

  sanitize = depth: v:
    if builtins.isFunction v || (builtins.isAttrs v && v ? __functor)
    then special "function"
    else if lib.isDerivation v
    then special "derivation" // {name = v.name or (builtins.baseNameOf (builtins.unsafeDiscardStringContext (toString v)));}
    else if builtins.isAttrs v && ((v._type or null) == "pkgs" || (v ? stdenv && v ? callPackage) || v ? legacyPackages)
    then special "complex"
    else if depth > 8 && (builtins.isList v || builtins.isAttrs v)
    then special "complex"
    else if builtins.isPath v
    then builtins.unsafeDiscardStringContext (toString v)
    else if builtins.isList v
    then map (sanitize (depth + 1)) v
    else if builtins.isAttrs v
    then lib.mapAttrs (_: x: tryOr (special "error") (sanitize (depth + 1) x)) v
    else if builtins.isString v
    then builtins.unsafeDiscardStringContext v
    else v;

  serialize = v: tryOr (special "error") (builtins.fromJSON (builtins.unsafeDiscardStringContext (builtins.toJSON (sanitize 0 v))));
  isChipsDecl = d: d == "lib/flakeOptions.nix" || builtins.any (p: lib.hasPrefix "modules/${p}/" d) moduleDirs;

  walkOptions = visited: prefix: tree: let
    walkChild = sig: p: x:
      if builtins.elem sig visited
      then {}
      else tryOr {} (walkOptions (visited ++ [sig]) p x);
  in
    builtins.foldl' (
      acc: name: let
        t = builtins.tryEval tree.${name};
        val = t.value;
        fullName =
          if prefix == ""
          then name
          else "${prefix}.${name}";
      in
        if !t.success
        then acc
        else if tryOr false (val._type or null == "option")
        then let
          decls = tryOr [] (map transformDecl (val.declarations or []));
          typeDesc = tryOr "unknown" (val.type.description or "unknown");
          subTree = tryOr {} (
            if val ? type && val.type ? getSubOptions
            then val.type.getSubOptions (val.loc or (lib.splitString "." fullName))
            else {}
          );
          subNames = tryOr [] (
            if builtins.isAttrs subTree
            then builtins.attrNames subTree
            else []
          );
          dt = tryOr {} (lib.optionalAttrs (val ? defaultText) {defaultText = serialize val.defaultText;});
          skipDef =
            builtins.elem (dt.defaultText._type or null) ["literalExpression" "literalMD"]
            || builtins.any (p: lib.hasPrefix p fullName) unsafeDefPrefixes;
          def =
            if skipDef
            then lib.optionalAttrs (dt ? defaultText) {default = dt.defaultText;}
            else tryOr {default = special "error";} (lib.optionalAttrs (val ? default) {default = serialize val.default;});
          exVal =
            if val ? example
            then serialize val.example
            else special "none";
          cur = lib.optionalAttrs (builtins.any isChipsDecl decls) {
            ${fullName} =
              {
                declarations = decls;
                type = typeDesc;
                description = tryOr "" (lib.optionalString (val ? description && builtins.isString val.description) val.description);
                readOnly = tryOr false (val.readOnly or false);
              }
              // def
              // dt
              // lib.optionalAttrs ((exVal._type or null) != "special") {example = exVal;};
          };
        in
          acc // cur // lib.optionalAttrs (subNames != []) (walkChild ["opt" decls typeDesc subNames] fullName subTree)
        else if tryOr false (builtins.isAttrs val && !(val ? _type) && !(lib.isDerivation val))
        then let
          attrNames = tryOr [] (builtins.attrNames val);
        in
          acc // lib.optionalAttrs (attrNames != []) (walkChild ["attr" name attrNames] fullName val)
        else acc
    ) {} (tryOr [] (builtins.attrNames tree));

  evaluated = lib.evalModules {
    modules =
      [(pkgs.path + "/lib/modules/generic/assertions.nix") (pkgs.path + "/lib/modules/generic/meta-maintainers.nix")]
      ++ lib.concatMap (d: nixFilesIn (../modules + "/${d}")) ["chips" "nixos-shims" "shared"]
      ++ [{_module.check = false;}];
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
      lib = lib // {mdDoc = lib.id;};
      system = pkgs.stdenv.hostPlatform.system;
      chips = self;
      modulesPath = pkgs.path + "/nixos/modules";
    };
  };

  traefikDocs = {
    withDomains = ["list of string -> list of string -> list of string" "Generate a list of Traefik v3 `HostRegexp` matcher strings for every combination of subdomain prefixes and domains." ''chips.lib.traefik.withDomains [ "api" "app" ] [ "bitnix.dev" ]''];
    hostRegexp = ["list of string -> list of string -> string" "Join `lib.traefik.withDomains prefixes domains` with `||` into a single Traefik router rule expression." ''chips.lib.traefik.hostRegexp [ "api" "app" ] [ "bitnix.dev" ]''];
  };
  appDocs = {
    deploy = ["Deploy Nix-built Nomad jobs and sync encrypted secrets via the chips-deploy CLI." "nix run github:jasonrm/nix-chips#deploy -- --env preview" "nix run github:jasonrm/nix-chips#deploy -- --help"];
    init-dev-shell = ["Scaffold a developer-specific devShell file under nix/devShells/<github-username>/default.nix." "nix run github:jasonrm/nix-chips#init-dev-shell -- <github-username>" "nix run github:jasonrm/nix-chips#init-dev-shell -- <github-username>"];
  };
  mkDoc = modulePath: category: name: sourceLabel: intro: options: {
    inherit modulePath category name sourceLabel intro options;
    title = builtins.replaceStrings ["/"] ["."] modulePath;
  };
  mkEntry = name: type: decl: description: ex: sn:
    {
      inherit name type description;
      readOnly = true;
      declarations = [decl];
    }
    // lib.optionalAttrs (ex != null) {
      example = ex;
      snippet = sn;
    };

  docsInput = pkgs.writeText "docs-input.json" (builtins.toJSON {
    options = lib.filterAttrs (n: _: !(lib.hasPrefix "_" n)) (walkOptions [] "" (lib.filterAttrs (n: _: builtins.elem n topAttrs) evaluated.options));
    moduleInventory = map (f: lib.removeSuffix ".nix" (lib.removePrefix "modules/" (transformDecl f))) (lib.concatMap (d: nixFilesIn (../modules + "/${d}")) moduleDirs);
    mkFlake = lib.mapAttrs (_: info: info // {hasDefault = info ? default;}) (walkOptions [] "" (removeAttrs (lib.evalModules {modules = [../lib/flakeOptions.nix];}).options ["_module"]));
    specialDocs = [
      (mkDoc "lib/traefik" "lib" "traefik" "lib/traefik.nix" "Traefik routing helper functions exported on `chips.lib.traefik`."
        (map (fn: let
          d = traefikDocs.${fn} or ["function" "Helper exported on `chips.lib.traefik`." null];
        in
          mkEntry "lib.traefik.${fn}" (builtins.elemAt d 0) "lib/traefik.nix" (builtins.elemAt d 1) (builtins.elemAt d 2) (builtins.elemAt d 2)) (builtins.attrNames (import ../lib/traefik.nix {inherit lib;}))))
      (mkDoc "apps" "apps" "apps" "apps/*.nix" "Runnable flake apps provided by nix-chips via `nix run github:jasonrm/nix-chips#<app>`."
        (map (p: let
          rel = transformDecl p;
          n = lib.removeSuffix ".nix" (builtins.baseNameOf p);
          d = appDocs.${n} or ["Flake app defined in ${rel}." "nix run github:jasonrm/nix-chips#${n}" "nix run github:jasonrm/nix-chips#${n}"];
        in
          mkEntry "apps.${n}" "flake app" rel (builtins.elemAt d 0) (builtins.elemAt d 1) (builtins.elemAt d 2)) (nixFilesIn ../apps)))
    ];
  });
in
  pkgs.runCommand "docs-data" {nativeBuildInputs = [pkgs.bun];} ''
    mkdir -p $out/lib
    ${pkgs.bun}/bin/bun run ${./split-options.ts} ${docsInput} $out
  ''
