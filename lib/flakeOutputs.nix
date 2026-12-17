{
  self,
  nixpkgs,
  nixpkgs-staging,
  ...
}: cfg:
with nixpkgs.lib; let
  inherit (import ./discovery.nix {lib = nixpkgs.lib;}) devShellName entryName listToUniqueAttrs nixFilesIn;

  ctxInputs = cfg.inputs;
  home-manager = ctxInputs.home-manager or (throw "nix-chips: add a `home-manager` input (and `inherit inputs;`) for homeConfigurations");
  pkgsFor = system:
    import nixpkgs {
      inherit system;
      config = cfg.nixpkgs.config;
      overlays = [overlay];
    };
  pkgsBySystem = genAttrs cfg.systems pkgsFor;
  forSystems = genAttrs cfg.systems;
  whenSrc = name: f: optionalAttrs (cfg.sources.${name} != null) (f cfg.sources.${name});
  optNix = dir: optionals (builtins.pathExists dir) (nixFilesIn dir);
  dirEntries = dir:
    map (path: {
      name = entryName dir path;
      inherit path;
    }) (nixFilesIn dir);
  callEntries = kind: xform: pkgs: entries:
    listToUniqueAttrs kind (map (e: {
        inherit (e) name;
        sourcePath = e.path;
        value = xform (pkgs.callPackage e.path {});
      })
      entries);

  sharedMods = optNix ../modules/shared;
  projNixosMods = optionals (cfg.sources.nixosModules != null) (nixFilesIn cfg.sources.nixosModules);
  mergedNixosMods = optNix ../modules/nixos ++ cfg.modules.nixos ++ sharedMods ++ projNixosMods;

  perSysKeys = ["apps" "checks" "devShells" "packages" "legacyPackages"];
  mergeOutputs = foldl' (acc: item:
    foldl' (a: k: let
      prev = a.${k} or null;
      next = item.${k};
    in
      a
      // {
        ${k} =
          if elem k perSysKeys
          then foldl' (m: s: m // {${s} = (m.${s} or {}) // (next.${s} or {});}) (a.${k} or {}) (attrNames next)
          else if isAttrs prev && isAttrs next && !isDerivation prev && !isDerivation next
          then prev // next
          else next;
      })
    acc (attrNames item)) {};

  getEnv = name: default: let
    v = builtins.getEnv name;
  in
    if v != ""
    then v
    else default;

  deployCtx = {
    env = getEnv "NIX_CHIPS_DEPLOY_ENV" "default";
    namespace = getEnv "NIX_CHIPS_DEPLOY_NAMESPACE" "default";
    baseDomain = getEnv "NIX_CHIPS_DEPLOY_BASE_DOMAIN" "preview.example.com";
    src = let
      p = builtins.getEnv "NIX_CHIPS_DEPLOY_SRC";
    in
      if p != ""
      then builtins.toPath p
      else null;
    targetSystem = getEnv "NIX_CHIPS_DEPLOY_TARGET_SYSTEM" "x86_64-linux";
    rev = getEnv "NIX_CHIPS_DEPLOY_REV" "";
  };

  evalChips = system: modules: let
    pkgs = pkgsBySystem.${system};
    raw = evalModules {
      modules = [(nixpkgs + "/lib/modules/generic/assertions.nix") (nixpkgs + "/lib/modules/generic/meta-maintainers.nix")] ++ modules;
      specialArgs = {
        inherit pkgs system;
        chips = ctxInputs.chips or self;
        inputs = ctxInputs;
        modulesPath = pkgs.path + "/nixos/modules";
        deploy = deployCtx;
        targetPkgs = pkgsBySystem.${deployCtx.targetSystem} or (pkgsFor deployCtx.targetSystem);
      };
    };
    failed = map (a: a.message) (filter (a: !a.assertion) raw.config.assertions);
  in
    if failed != []
    then throw "\nFailed assertions:\n${concatMapStringsSep "\n" (m: "- ${m}") failed}"
    else showWarnings raw.config.warnings raw.config;

  evalLegacy = attr: src: modules:
    whenSrc src (dir:
      forSystems (s:
        foldl recursiveUpdate {} (map (f: let
          ev = evalChips s (modules ++ [f]);
        in {${attr} = builtins.seq ev ev.${attr}.output;}) (nixFilesIn dir))));

  mkSysConfigs = kind: dir: builder: defSys: altInfix: altSys: modules: spArgs: let
    cfgs = map (p: {
      name = baseNameOf (dirOf p);
      system =
        if hasInfix altInfix (toString p)
        then altSys
        else defSys;
      inherit p;
    }) (filter (p: baseNameOf p == "default.nix") (nixFilesIn dir));
    res = listToUniqueAttrs kind (map (c: {
        inherit (c) name;
        sourcePath = c.p;
        value = builder {
          inherit (c) system;
          specialArgs =
            spArgs
            // {
              inherit home-manager;
              sharedChipModules = sharedMods;
              inherit (c) name;
              nodes = res;
            };
          modules =
            [
              {
                nixpkgs.overlays = [overlay];
                nixpkgs.config = mapAttrs (_: mkDefault) cfg.nixpkgs.config;
              }
            ]
            ++ modules ++ [c.p];
        };
      })
      cfgs);
  in
    res;

  overlay = composeManyExtensions (
    [
      (_: prev: whenSrc "packages" (d: callEntries "package" id prev (dirEntries d)))
      (_: prev: optionalAttrs (ctxInputs ? nixpkgs-unstable) {unstable = ctxInputs.nixpkgs-unstable.legacyPackages.${prev.stdenv.hostPlatform.system};})
      nixpkgs-staging.overlays.default
      (final: _: {
        chips-sync = final.callPackage ../sync {};
        chips-deploy = final.writeShellScriptBin "deploy" ''exec ${final.bun}/bin/bun run ${../deploy}/cli.ts "$@"'';
      })
    ]
    ++ cfg.nixpkgs.overlays
  );

  nixosConfigurations =
    whenSrc "nixosConfigurations" (d:
      mkSysConfigs "nixosConfiguration" d nixpkgs.lib.nixosSystem "x86_64-linux" "/aarch64/" "aarch64-linux" mergedNixosMods cfg.specialArgs.nixos);

  darwinConfigurations = whenSrc "darwinConfigurations" (d:
    if cfg.darwin.lib == null
    then throw "nix-chips: `sources.darwinConfigurations` requires `darwin.lib` (e.g. inputs.nix-darwin.lib)."
    else mkSysConfigs "darwinConfiguration" d cfg.darwin.lib.darwinSystem "aarch64-darwin" "/x86_64/" "x86_64-darwin" (optNix ../modules/nix-darwin ++ cfg.modules.darwin ++ sharedMods) (cfg.specialArgs.darwin // {inherit nixosConfigurations;}));

  homeConfigurations = whenSrc "homeConfigurations" (d:
    forSystems (s: {
      homeConfigurations = listToUniqueAttrs "homeConfiguration" (map (p: {
        name = baseNameOf (dirOf p);
        sourcePath = p;
        value = home-manager.lib.homeManagerConfiguration {
          pkgs = pkgsBySystem.${s};
          extraSpecialArgs = cfg.specialArgs.home // {inherit nixosConfigurations darwinConfigurations;};
          modules = cfg.modules.home ++ optNix ../modules/home-manager ++ sharedMods ++ [p];
        };
      }) (filter (p: baseNameOf p == "home.nix") (nixFilesIn d)));
    }));

  devShells = whenSrc "devShells" (d:
    forSystems (s: let
      shells = listToUniqueAttrs "devShell" (map (p: {
        name = devShellName d p;
        sourcePath = p;
        value = evalChips s (nixFilesIn ../modules/chips ++ cfg.modules.chips ++ nixFilesIn ../modules/nixos-shims ++ sharedMods ++ [p]);
      }) (nixFilesIn d));
    in
      mapAttrs (_: c: builtins.seq c c.devShell.output) (shells
        // mapAttrs (a: t: shells.${t} or (throw "devShells.aliases.${a} points at unknown devShell '${t}'")) cfg.devShells.aliases)));

  checks = whenSrc "checks" (d:
    genAttrs (filter (hasSuffix "-linux") cfg.systems) (s: let
      pkgs = pkgsBySystem.${s};
      nixosLib = import (pkgs.path + "/nixos/lib") {};
    in
      listToUniqueAttrs "check" (map (p: {
        name = entryName d p;
        sourcePath = p;
        value =
          (nixosLib.runTest {
            hostPkgs = pkgs;
            defaults.documentation.enable = mkDefault false;
            node.specialArgs.self = {
              nixosModules.default.imports = mergedNixosMods;
              overlays.default = overlay;
            };
            imports = [(import p)];
          }).config.result;
      }) (nixFilesIn d))));

  perSystemAttrs = foldl' (acc: s: let
    ret =
      {formatter = pkgsBySystem.${s}.alejandra;}
      // cfg.perSystem {
        system = s;
        pkgs = pkgsBySystem.${s};
        inputs = ctxInputs;
        self = ctxInputs.self or self;
      };
  in
    foldl' (m: k: m // {${k} = (m.${k} or {}) // {${s} = ret.${k};};}) acc (attrNames ret)) {}
  cfg.systems;
in
  mergeOutputs [
    {legacyPackages = homeConfigurations;}
    {legacyPackages = evalLegacy "nomadJobs" "nomadJobs" ([../modules/chips/config/nomadJob.nix] ++ cfg.modules.nomadJobs);}
    {
      inherit checks devShells nixosConfigurations darwinConfigurations;
      apps = let
        allApps = dirEntries ../apps ++ optionals (cfg.sources.apps != null) (dirEntries cfg.sources.apps);
      in
        forSystems (s: callEntries "app" (v: removeAttrs v ["override" "overrideDerivation"]) pkgsBySystem.${s} allApps);
      packages = whenSrc "packages" (d: forSystems (s: callEntries "package" id pkgsBySystem.${s} (dirEntries d)));
      legacyPackages = evalLegacy "dockerImages" "dockerImages" [../modules/chips/config/dockerImage.nix];
      nixosModules.default.imports = cfg.modules.nixos ++ projNixosMods;
      overlays.default = overlay;
    }
    perSystemAttrs
    cfg.outputs
  ]
