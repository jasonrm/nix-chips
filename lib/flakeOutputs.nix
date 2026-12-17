{
  self,
  nixpkgs,
  nixpkgs-staging,
  ...
}: cfg:
with nixpkgs.lib; let
  # Inlined from flake-utils (MIT): builds {output.system = value} attrsets
  # from a per-system function, without the flake-utils input.
  eachSystem = systems: f:
    builtins.foldl' (
      acc: system: let
        ret = f system;
      in
        builtins.foldl' (
          inner: key:
            inner // {${key} = (inner.${key} or {}) // {${system} = ret.${key};};}
        )
        acc (builtins.attrNames ret)
    ) {}
    systems;
  inherit (import ./discovery.nix {lib = nixpkgs.lib;}) devShellName entryName listToUniqueAttrs nixFilesIn;

  contextInputs = cfg.inputs;
  projectSelf = contextInputs.self or self;
  chipsSelf = contextInputs.chips or self;

  # Only forced when homeConfigurations are used or a nixos/darwin module
  # accesses the home-manager specialArg, so dev-shell-only consumers
  # don't need (or fetch) the input at all.
  home-manager =
    contextInputs.home-manager
    or (throw "nix-chips: add a `home-manager` input to your flake (and pass `inherit inputs;` to mkFlake) to use homeConfigurations or the home-manager specialArg");
  eachSupportedSystem = eachSystem cfg.systems;

  pkgsFor = system:
    import nixpkgs {
      inherit system;
      config = cfg.nixpkgs.config;
      overlays = [overlay];
    };

  pkgsBySystem = genAttrs cfg.systems pkgsFor;
  getPkgs = system: pkgsBySystem.${system} or (pkgsFor system);

  callPackageEntries = context: pkgs: entries:
    listToUniqueAttrs context (
      map (entry: {
        inherit (entry) name;
        sourcePath = entry.path;
        value = pkgs.callPackage entry.path {};
      })
      entries
    );

  callAppEntries = pkgs: entries:
    listToUniqueAttrs "app" (
      map (entry: {
        inherit (entry) name;
        sourcePath = entry.path;
        value = removeAttrs (pkgs.callPackage entry.path {}) ["override" "overrideDerivation"];
      })
      entries
    );

  filesOrEmpty = directory:
    if directory != null
    then nixFilesIn directory
    else [];

  combineNixosModules = modules: {
    imports = modules;
  };

  optionalNixFilesIn = directory:
    if builtins.pathExists directory
    then nixFilesIn directory
    else [];

  nixChipModules = nixFilesIn ../modules/chips ++ cfg.modules.chips;
  nixosChipModules = optionalNixFilesIn ../modules/nixos;
  nixosShimModules = nixFilesIn ../modules/nixos-shims;
  darwinChipModules = optionalNixFilesIn ../modules/nix-darwin;
  sharedChipModules = optionalNixFilesIn ../modules/shared;
  homeManagerChipModules = optionalNixFilesIn ../modules/home-manager;

  chipsAppsDir = nixFilesIn ../apps;

  perSystemOutputNames = [
    "apps"
    "checks"
    "devShells"
    "packages"
    "legacyPackages"
  ];

  mergePerSystemAttr = existing: incoming:
    foldl' (
      acc: sys:
        acc
        // {
          ${sys} = (acc.${sys} or {}) // (incoming.${sys} or {});
        }
    )
    existing (builtins.attrNames incoming);

  mergeOutputs = let
    mergeOne = acc: item:
      foldl' (
        a: key: let
          prev = a.${key} or null;
          next = item.${key};
        in
          a
          // {
            ${key} =
              if builtins.elem key perSystemOutputNames
              then mergePerSystemAttr (a.${key} or {}) next
              else if builtins.isAttrs prev && builtins.isAttrs next && !(isDerivation prev) && !(isDerivation next)
              then prev // next
              else next;
          }
      )
      acc (builtins.attrNames item);
  in
    foldl' mergeOne {};

  useApps = appsDir: let
    allApps =
      map (path: {
        name = entryName ../apps path;
        inherit path;
      })
      chipsAppsDir
      ++ optionals (appsDir != null) (
        map (path: {
          name = entryName appsDir path;
          inherit path;
        }) (nixFilesIn appsDir)
      );
  in
    (eachSupportedSystem (
      system: {
        apps = callAppEntries pkgsBySystem.${system} allApps;
      }
    )).apps;

  mkPackagesOverlay = packagesDir: final: prev:
    if packagesDir != null
    then
      callPackageEntries "package" prev (
        map (path: {
          name = entryName packagesDir path;
          inherit path;
        }) (nixFilesIn packagesDir)
      )
    else {};

  readDeployEnv = name: default: let
    val = builtins.getEnv name;
  in
    if val != ""
    then val
    else default;

  deployContext = {
    env = readDeployEnv "NIX_CHIPS_DEPLOY_ENV" "default";
    namespace = readDeployEnv "NIX_CHIPS_DEPLOY_NAMESPACE" "default";
    baseDomain = readDeployEnv "NIX_CHIPS_DEPLOY_BASE_DOMAIN" "preview.example.com";
    src = let
      p = builtins.getEnv "NIX_CHIPS_DEPLOY_SRC";
    in
      if p != ""
      then builtins.toPath p
      else null;
    targetSystem = readDeployEnv "NIX_CHIPS_DEPLOY_TARGET_SYSTEM" "x86_64-linux";
    rev = readDeployEnv "NIX_CHIPS_DEPLOY_REV" "";
  };

  evalChipsModules = {
    pkgs,
    system,
    modules ? [],
    extraSpecialArgs ? {},
  }: let
    raw = evalModules {
      modules =
        [
          (nixpkgs + "/lib/modules/generic/assertions.nix")
          (nixpkgs + "/lib/modules/generic/meta-maintainers.nix")
        ]
        ++ modules;
      specialArgs =
        {
          inherit pkgs system;
          chips = chipsSelf;
          inputs = contextInputs;
          modulesPath = pkgs.path + "/nixos/modules";
          deploy = deployContext;
          targetPkgs = getPkgs deployContext.targetSystem;
        }
        // extraSpecialArgs;
    };
    failed = map (a: a.message) (filter (a: !a.assertion) raw.config.assertions);
  in
    if failed != []
    then throw "\nFailed assertions:\n${concatMapStringsSep "\n" (m: "- ${m}") failed}"
    else showWarnings raw.config.warnings raw.config;

  useDevShells = {
    devShellsDir,
    modules,
    aliases ? {},
  }: let
    nixFiles = nixFilesIn devShellsDir;
  in
    (eachSupportedSystem (
      system: let
        pkgs = pkgsBySystem.${system};
        shells = listToUniqueAttrs "devShell" (
          map (path: {
            name = devShellName devShellsDir path;
            sourcePath = path;
            value = evalChipsModules {
              inherit pkgs system;
              modules = modules ++ [path];
            };
          })
          nixFiles
        );
      in {
        results =
          shells
          // mapAttrs (
            alias: target:
              shells.${target} or (throw "devShells.aliases.${alias} points at unknown devShell '${target}'")
          )
          aliases;
      }
    )).results;

  useDockerImages = {
    dockerImagesDir,
    modules,
  }: let
    nixFiles = nixFilesIn dockerImagesDir;
  in
    (eachSupportedSystem (
      system: let
        pkgs = pkgsBySystem.${system};
      in {
        legacyPackages = foldl recursiveUpdate {} (
          map (nixFile: let
            evaluated = evalChipsModules {
              inherit pkgs system;
              modules = modules ++ [nixFile];
            };
          in {
            dockerImages = builtins.seq evaluated evaluated.dockerImages.output;
          })
          nixFiles
        );
      }
    )).legacyPackages;

  useNomadJobs = {
    nomadJobsDir,
    modules,
  }: let
    nixFiles = nixFilesIn nomadJobsDir;
  in
    (eachSupportedSystem (
      system: let
        pkgs = pkgsBySystem.${system};
      in {
        legacyPackages = foldl recursiveUpdate {} (
          map (nixFile: let
            evaluated = evalChipsModules {
              inherit pkgs system;
              modules = modules ++ [nixFile];
            };
          in {
            nomadJobs = builtins.seq evaluated evaluated.nomadJobs.output;
          })
          nixFiles
        );
      }
    )).legacyPackages;

  usePackages = packagesDir:
    (eachSupportedSystem (
      system: {
        packages = callPackageEntries "package" pkgsBySystem.${system} (
          map (path: {
            name = entryName packagesDir path;
            inherit path;
          }) (nixFilesIn packagesDir)
        );
      }
    )).packages;

  useChecks = {
    checksDir,
    modules,
  }: let
    checks = nixFilesIn checksDir;
    linuxSystems = builtins.filter (hasSuffix "-linux") cfg.systems;
    makeCheck = system: check:
      (import ./makeCheck.nix) (import check) {
        self = {
          nixosModules.default = combineNixosModules modules;
          overlays.default = overlay;
        };
        pkgs = pkgsBySystem.${system};
      };
  in
    ((eachSystem linuxSystems) (system: {
      checks = listToUniqueAttrs "check" (
        map (check: {
          name = entryName checksDir check;
          sourcePath = check;
          value = makeCheck system check;
        })
        checks
      );
    })).checks or {
    };

  useHomeConfigurations = {
    homeConfigurationsDir,
    modules,
    specialArgs ? {},
  }: let
    onlyHomeNix = path: baseNameOf path == "home.nix";

    configurations = map (n: {
      name = builtins.baseNameOf (builtins.dirOf n);
      path = n;
    }) (builtins.filter onlyHomeNix (nixFilesIn homeConfigurationsDir));
  in
    (eachSupportedSystem (
      system: let
        pkgs = pkgsBySystem.${system};
      in {
        results = {
          homeConfigurations = listToUniqueAttrs "homeConfiguration" (
            map (
              configuration: {
                inherit (configuration) name;
                sourcePath = configuration.path;
                value = home-manager.lib.homeManagerConfiguration {
                  inherit pkgs;
                  extraSpecialArgs = specialArgs;
                  modules = modules ++ [configuration.path];
                };
              }
            )
            configurations
          );
        };
      }
    )).results;

  useNixosConfigurations = {
    nixosConfigurationsDir,
    modules,
    specialArgs,
  }: let
    onlyDefaultNix = path: baseNameOf path == "default.nix";

    allDefaultNix = builtins.filter onlyDefaultNix (nixFilesIn nixosConfigurationsDir);
    configurations =
      map (n: {
        name = builtins.baseNameOf (builtins.dirOf n);
        system =
          if hasInfix "/aarch64/" (toString n)
          then "aarch64-linux"
          else "x86_64-linux";
        path = n;
      })
      allDefaultNix;

    nixosConfigurations = listToUniqueAttrs "nixosConfiguration" (
      map (
        configuration: {
          inherit (configuration) name;
          sourcePath = configuration.path;
          value = nixpkgs.lib.nixosSystem {
            system = configuration.system;
            specialArgs =
              specialArgs
              // {
                inherit home-manager sharedChipModules;
                name = configuration.name;
                nodes = nixosConfigurations;
              };
            modules =
              [
                (
                  {...}: {
                    config = {
                      nixpkgs.overlays = [overlay];
                      nixpkgs.config = mapAttrs (_: mkDefault) cfg.nixpkgs.config;
                    };
                  }
                )
              ]
              ++ modules
              ++ [configuration.path];
          };
        }
      )
      configurations
    );
  in
    nixosConfigurations;

  useDarwinConfigurations = {
    darwinConfigurationsDir,
    darwinLib,
    modules,
    specialArgs,
    nixosConfigurations ? {},
  }: let
    onlyDefaultNix = path: baseNameOf path == "default.nix";

    configurations = map (n: {
      name = builtins.baseNameOf (builtins.dirOf n);
      system =
        if hasInfix "/x86_64/" (toString n)
        then "x86_64-darwin"
        else "aarch64-darwin";
      path = n;
    }) (builtins.filter onlyDefaultNix (nixFilesIn darwinConfigurationsDir));

    darwinConfigurations = listToUniqueAttrs "darwinConfiguration" (
      map (
        configuration: {
          inherit (configuration) name;
          sourcePath = configuration.path;
          value = darwinLib.darwinSystem {
            system = configuration.system;
            specialArgs =
              specialArgs
              // {
                inherit home-manager sharedChipModules nixosConfigurations;
                name = configuration.name;
                nodes = darwinConfigurations;
              };
            modules =
              [
                (
                  {...}: {
                    config = {
                      nixpkgs.overlays = [overlay];
                      nixpkgs.config = mapAttrs (_: mkDefault) cfg.nixpkgs.config;
                    };
                  }
                )
              ]
              ++ modules
              ++ [configuration.path];
          };
        }
      )
      configurations
    );
  in
    darwinConfigurations;

  projectNixosModules = filesOrEmpty cfg.sources.nixosModules;

  mergedNixosModules = nixosChipModules ++ cfg.modules.nixos ++ sharedChipModules ++ projectNixosModules;

  # Expose the consuming flake's nixpkgs-unstable (if any) as pkgs.unstable.
  # The attr is omitted entirely when the input is absent so that
  # `pkgs ? unstable` guards (e.g. programs.nodejs) keep working.
  unstableOverlay = final: prev:
    optionalAttrs (contextInputs ? nixpkgs-unstable) {
      unstable = contextInputs.nixpkgs-unstable.legacyPackages.${prev.stdenv.hostPlatform.system};
    };

  # nixpkgs-staging's overlay composes rust-overlay internally, so
  # `pkgs.rust-bin` stays available without a separate rust-overlay input.
  overlay = composeManyExtensions (
    [
      (mkPackagesOverlay cfg.sources.packages)
      unstableOverlay
      nixpkgs-staging.overlays.default
      (final: prev: {
        chips-sync = final.callPackage ../sync {};
        chips-deploy = final.writeShellScriptBin "deploy" ''
          exec ${final.bun}/bin/bun run ${../deploy}/cli.ts "$@"
        '';
      })
    ]
    ++ cfg.nixpkgs.overlays
  );

  packages = optionalAttrs (cfg.sources.packages != null) (usePackages cfg.sources.packages);

  dockerImages = optionalAttrs (cfg.sources.dockerImages != null) (useDockerImages {
    dockerImagesDir = cfg.sources.dockerImages;
    modules = [../modules/chips/config/dockerImage.nix];
  });

  nomadJobs = optionalAttrs (cfg.sources.nomadJobs != null) (useNomadJobs {
    nomadJobsDir = cfg.sources.nomadJobs;
    modules = [../modules/chips/config/nomadJob.nix] ++ cfg.modules.nomadJobs;
  });

  checks = optionalAttrs (cfg.sources.checks != null) (useChecks {
    checksDir = cfg.sources.checks;
    modules = mergedNixosModules;
  });

  apps = useApps cfg.sources.apps;

  nixosConfigurations = optionalAttrs (cfg.sources.nixosConfigurations != null) (useNixosConfigurations {
    nixosConfigurationsDir = cfg.sources.nixosConfigurations;
    modules = mergedNixosModules;
    specialArgs = cfg.specialArgs.nixos;
  });

  darwinConfigurations =
    if cfg.sources.darwinConfigurations != null
    then
      if cfg.darwin.lib == null
      then throw "nix-chips: `sources.darwinConfigurations` is set, so `darwin.lib` (e.g. inputs.nix-darwin.lib) must be provided."
      else
        useDarwinConfigurations {
          inherit nixosConfigurations;
          darwinConfigurationsDir = cfg.sources.darwinConfigurations;
          darwinLib = cfg.darwin.lib;
          modules = darwinChipModules ++ cfg.modules.darwin ++ sharedChipModules;
          specialArgs = cfg.specialArgs.darwin;
        }
    else {};

  homeConfigurations = optionalAttrs (cfg.sources.homeConfigurations != null) (useHomeConfigurations {
    homeConfigurationsDir = cfg.sources.homeConfigurations;
    specialArgs = cfg.specialArgs.home // {inherit nixosConfigurations darwinConfigurations;};
    modules = cfg.modules.home ++ homeManagerChipModules ++ sharedChipModules;
  });

  devShells = optionalAttrs (cfg.sources.devShells != null) (useDevShells {
    devShellsDir = cfg.sources.devShells;
    modules = nixChipModules ++ nixosShimModules ++ sharedChipModules;
    aliases = cfg.devShells.aliases;
  });

  collectFromOutput = attrPath: output: let
    fromPath = getAttrFromPath attrPath;
  in
    mapAttrs (n: v: mapAttrs (n: cfg: builtins.seq cfg (fromPath cfg)) v) output;

  perSystemAttrs = eachSupportedSystem (
    system: let
      pkgs = pkgsBySystem.${system};
    in
      {formatter = pkgs.alejandra;}
      // cfg.perSystem {
        inherit pkgs system;
        inputs = contextInputs;
        self = projectSelf;
      }
  );

  chipsOutput = {
    inherit
      checks
      apps
      packages
      nixosConfigurations
      darwinConfigurations
      ;
    legacyPackages = dockerImages;
    devShells = collectFromOutput ["devShell" "output"] devShells;
    nixosModules.default = combineNixosModules (cfg.modules.nixos ++ projectNixosModules);
    overlays.default = overlay;
  };
in
  mergeOutputs [
    {legacyPackages = homeConfigurations;}
    {legacyPackages = nomadJobs;}
    chipsOutput
    perSystemAttrs
    cfg.outputs
  ]
