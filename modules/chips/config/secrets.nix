{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) concatLists concatMapStringsSep escapeShellArg mapAttrsToList mkDefault mkEnableOption mkIf mkMerge mkOption types;

  cfg = config.secrets;
  chipsSync = pkgs.chips-sync or (pkgs.callPackage ../../../sync {});

  validRelativeSource = s:
    s
    != ""
    && s != "."
    && !(lib.hasPrefix "/" s)
    && lib.all (part: part != "" && part != "." && part != "..") (lib.splitString "/" s);

  findMatches = source:
    if builtins.hasAttr source cfg.sources
    then [cfg.sources.${source}]
    else
      lib.filter builtins.pathExists (
        map (root: root + "/${source}") (builtins.attrValues cfg.sources)
      );

  resolvedSources = lib.mapAttrs (_name: c: findMatches c.source) cfg.collections;

  sourceTreeEntries = lib.flatten (
    mapAttrsToList (name: c: let
      matches = resolvedSources.${name};
    in
      if builtins.length matches == 1
      then [
        {
          name = c.source;
          path = builtins.head matches;
        }
      ]
      else [])
    cfg.collections
  );

  collectionEnvPath = name: "${cfg.destinationDirectory}/${name}.env";

  resolveBaseFile = baseFile:
    if builtins.hasAttr baseFile cfg.collections
    then collectionEnvPath baseFile
    else baseFile;

  exportedCollections =
    lib.filter (name: cfg.collections.${name}.export) (builtins.attrNames cfg.collections);

  # Static key collision check across all exported collections.
  exportedDeclaredKeys = concatLists (
    map (name: let
      c = cfg.collections.${name};
    in
      lib.unique (c.requiredKeys ++ lib.flatten c.optionalKeyGroups))
    exportedCollections
  );

  collectionDestPaths = map collectionEnvPath (builtins.attrNames cfg.collections);
  composedDestPaths = map (c: c.dest) (builtins.attrValues cfg.composedEnv);
  retiredPaths = map (r: r.path) (config.project.retireFiles or []);

  composeManifest = pkgs.writeText "chips-secrets-compose-manifest.json" (builtins.toJSON {
    projections =
      mapAttrsToList (_name: comp: {
        inherit (comp) dest mode;
        basePath =
          if comp.baseFile != null
          then resolveBaseFile comp.baseFile
          else if comp.basePath != null
          then "${comp.basePath}"
          else null;
        bindings =
          lib.mapAttrs (_outKey: b: {
            source = collectionEnvPath b.from;
            inherit (b) key optional;
            label =
              if builtins.hasAttr b.from cfg.collections
              then cfg.collections.${b.from}.source
              else b.from;
          })
          comp.bindings;
      })
      cfg.composedEnv;
  });

  checkManifest = pkgs.writeText "chips-secrets-check-manifest.json" (builtins.toJSON {
    collections =
      mapAttrsToList (name: c: {
        inherit name;
        path = collectionEnvPath name;
        inherit (c) source requiredKeys optionalKeyGroups;
        exported = c.export;
      })
      cfg.collections;
    envFiles = map collectionEnvPath exportedCollections;
  });

  watchFiles = lib.unique (
    collectionDestPaths
    ++ concatLists (
      mapAttrsToList (_: comp: lib.optional (comp.baseFile != null) (resolveBaseFile comp.baseFile))
      cfg.composedEnv
    )
  );

  decryptHookExists = cfg.decryptCommand != null && cfg.collections != {};
  secretAfterHooks =
    lib.optional (config.devShell.hooks ? "arcanum-decrypt") "arcanum-decrypt"
    ++ lib.optional decryptHookExists "secrets-decrypt";

  collectionAssertions = concatLists (
    mapAttrsToList (name: c: [
      {
        assertion = validRelativeSource c.source;
        message = "secrets.collections.${name}.source ('${c.source}') must be a safe relative path without leading '/' or '..'";
      }
      {
        assertion = builtins.length resolvedSources.${name} == 1;
        message =
          if resolvedSources.${name} == []
          then "secrets.collections.${name}.source ('${c.source}') was not found in secrets.sources"
          else "secrets.collections.${name}.source ('${c.source}') matched multiple roots in secrets.sources";
      }
    ])
    cfg.collections
  );

  allCollectionSources = map (c: c.source) (builtins.attrValues cfg.collections);

  composedAssertions = concatLists (
    mapAttrsToList (name: comp:
      [
        {
          assertion = comp.baseFile == null || comp.basePath == null;
          message = "secrets.composedEnv.${name}: baseFile and basePath are mutually exclusive";
        }
        {
          assertion = comp.baseFile == null || (!(lib.hasPrefix "/nix/store/" comp.baseFile) && (lib.hasInfix "/" comp.baseFile || builtins.hasAttr comp.baseFile cfg.collections));
          message = "secrets.composedEnv.${name}.baseFile ('${toString comp.baseFile}') must reference a declared collection or a non-store runtime path";
        }
        {
          assertion = builtins.match "0?[0-7]{3,4}" comp.mode != null;
          message = "secrets.composedEnv.${name}.mode ('${comp.mode}') must be a valid octal mode";
        }
        {
          assertion = !(lib.elem comp.dest collectionDestPaths) && !(lib.elem comp.dest retiredPaths);
          message = "secrets.composedEnv.${name}.dest ('${comp.dest}') must not overlap decrypted collection destinations or retired files";
        }
      ]
      ++ mapAttrsToList (outKey: b: {
        assertion =
          builtins.match "[A-Za-z_][A-Za-z0-9_]*" outKey
          != null
          && builtins.hasAttr b.from cfg.collections;
        message = "secrets.composedEnv.${name}.bindings.${outKey}: invalid env variable name or unknown collection '${b.from}'";
      })
      comp.bindings)
    cfg.composedEnv
  );

  globalAssertions = [
    {
      assertion = builtins.length allCollectionSources == builtins.length (lib.unique allCollectionSources);
      message = "secrets.collections: each collection source path must be unique";
    }
    {
      assertion = builtins.length composedDestPaths == builtins.length (lib.unique composedDestPaths);
      message = "secrets.composedEnv: destination paths must be unique";
    }
    {
      assertion = builtins.length exportedDeclaredKeys == builtins.length (lib.unique exportedDeclaredKeys);
      message = "secrets.collections: exported collections declare colliding keys in requiredKeys/optionalKeyGroups";
    }
  ];
in {
  options.secrets = with types; {
    enable = mkEnableOption "first-class encrypted secrets management";

    destinationDirectory = mkOption {
      type = str;
      default = "${config.dir.data}/secrets";
    };

    sources = mkOption {
      type = attrsOf path;
      default = {};
    };

    decryptCommand = mkOption {
      type = nullOr str;
      default = null;
    };

    collections = mkOption {
      type = attrsOf (submodule {
        options = {
          source = mkOption {type = str;};
          export = mkOption {
            type = bool;
            default = false;
          };
          requiredKeys = mkOption {
            type = listOf str;
            default = [];
          };
          optionalKeyGroups = mkOption {
            type = listOf (listOf str);
            default = [];
          };
          recipients = mkOption {
            type = listOf str;
            default = [];
          };
        };
      });
      default = {};
    };

    composedEnv = mkOption {
      type = attrsOf (submodule {
        options = {
          dest = mkOption {type = str;};
          baseFile = mkOption {
            type = nullOr str;
            default = null;
          };
          basePath = mkOption {
            type = nullOr path;
            default = null;
          };
          bindings = mkOption {
            type = attrsOf (submodule {
              options = {
                from = mkOption {type = str;};
                key = mkOption {type = strMatching "[A-Za-z_][A-Za-z0-9_]*";};
                optional = mkOption {
                  type = bool;
                  default = false;
                };
              };
            });
            default = {};
          };
          mode = mkOption {
            type = str;
            default = "0600";
          };
        };
      });
      default = {};
    };

    sourceTree = mkOption {
      type = package;
      readOnly = true;
    };
  };

  config = mkMerge [
    {
      secrets.sourceTree = pkgs.linkFarm "chips-secrets-source-tree" (
        if cfg.enable
        then sourceTreeEntries
        else []
      );
    }
    (mkIf cfg.enable {
      assertions = globalAssertions ++ collectionAssertions ++ composedAssertions;

      project.directories = mkIf (cfg.collections != {}) {
        "${cfg.destinationDirectory}".mode = mkDefault "0700";
      };

      devShell.hooks = mkMerge [
        (mkIf decryptHookExists {
          secrets-decrypt = {
            phase = "secrets";
            onError = "warn";
            script = ''
              ${pkgs.coreutils}/bin/mkdir -p -m 0700 ${escapeShellArg cfg.destinationDirectory}
              __chips_decrypt_rc=0
              ${concatMapStringsSep "\n" (name: let
                c = cfg.collections.${name};
              in ''
                if ! sh -c ${escapeShellArg ''${cfg.decryptCommand} "$1" "$2"''} _ ${escapeShellArg "${cfg.sourceTree}/${c.source}"} ${escapeShellArg (collectionEnvPath name)}; then
                  __chips_decrypt_rc=1
                fi
              '') (builtins.attrNames cfg.collections)}
              if [ "$__chips_decrypt_rc" -ne 0 ]; then
                exit "$__chips_decrypt_rc"
              fi
            '';
          };
        })
        (mkIf (cfg.composedEnv != {}) {
          secrets-compose = {
            phase = "secrets";
            after = secretAfterHooks;
            when = {inherit watchFiles;};
            onError = "warn";
            script = ''
              ${chipsSync}/bin/chips-sync env-compose --manifest ${composeManifest}
            '';
          };
        })
        (mkIf (cfg.collections != {}) {
          secrets-check = {
            phase = "secrets";
            after = secretAfterHooks;
            when = {inherit watchFiles;};
            onError = "warn";
            script = ''
              ${chipsSync}/bin/chips-sync env-check --manifest ${checkManifest}
            '';
          };
        })
        (mkIf (exportedCollections != []) {
          secrets-activate = {
            phase = "activate";
            when = "always";
            onError = "warn";
            script =
              concatMapStringsSep "\n" (name: let
                envPath = collectionEnvPath name;
              in ''
                if [ -f ${escapeShellArg envPath} ] && [ ! -L ${escapeShellArg envPath} ]; then
                  set -a
                  . ${escapeShellArg envPath}
                  set +a
                fi
              '')
              exportedCollections;
          };
        })
      ];
    })
  ];
}
