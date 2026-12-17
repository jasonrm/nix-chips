{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) concatLists concatMapStringsSep escapeShellArg mapAttrsToList mkDefault mkEnableOption mkIf mkMerge mkOption types;
  opt = type: default: mkOption {inherit type default;};
  cfg = config.secrets;
  chipsSync = pkgs.chips-sync or (pkgs.callPackage ../../../sync {});

  validRel = s:
    s
    != ""
    && s != "."
    && !(lib.hasPrefix "/" s)
    && lib.all (p: p != "" && p != "." && p != "..") (lib.splitString "/" s);

  findMatches = src:
    if builtins.hasAttr src cfg.sources
    then [cfg.sources.${src}]
    else lib.filter builtins.pathExists (map (r: r + "/${src}") (builtins.attrValues cfg.sources));

  resolved = lib.mapAttrs (_: c: findMatches c.source) cfg.collections;
  colPath = name: "${cfg.destinationDirectory}/${name}.env";
  resolveBase = bf:
    if builtins.hasAttr bf cfg.collections
    then colPath bf
    else bf;
  exportedCols = lib.filter (n: cfg.collections.${n}.export) (builtins.attrNames cfg.collections);
  exportedKeys = concatLists (map (n: lib.unique (cfg.collections.${n}.requiredKeys ++ lib.flatten cfg.collections.${n}.optionalKeyGroups)) exportedCols);
  colDests = map colPath (builtins.attrNames cfg.collections);
  compDests = map (c: c.dest) (builtins.attrValues cfg.composedEnv);
  colSources = map (c: c.source) (builtins.attrValues cfg.collections);
  retired = map (r: r.path) (config.project.retireFiles or []);

  composeManifest = pkgs.writeText "chips-secrets-compose-manifest.json" (builtins.toJSON {
    projections =
      mapAttrsToList (_: comp: {
        inherit (comp) dest mode;
        basePath =
          if comp.baseFile != null
          then resolveBase comp.baseFile
          else if comp.basePath != null
          then "${comp.basePath}"
          else null;
        bindings =
          lib.mapAttrs (_: b: {
            source = colPath b.from;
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
        path = colPath name;
        inherit (c) source requiredKeys optionalKeyGroups;
        exported = c.export;
      })
      cfg.collections;
    envFiles = map colPath exportedCols;
  });

  watchFiles = lib.unique (colDests ++ concatLists (mapAttrsToList (_: c: lib.optional (c.baseFile != null) (resolveBase c.baseFile)) cfg.composedEnv));
  hasDecrypt = cfg.decryptCommand != null && cfg.collections != {};
  afterDecrypt = lib.optional (config.devShell.hooks ? "arcanum-decrypt") "arcanum-decrypt" ++ lib.optional hasDecrypt "secrets-decrypt";
in {
  options.secrets = with types; {
    enable = mkEnableOption "first-class encrypted secrets management";
    destinationDirectory = opt str "${config.dir.data}/secrets";
    sources = opt (attrsOf path) {};
    decryptCommand = opt (nullOr str) null;
    collections = opt (attrsOf (submodule {
      options = {
        source = mkOption {type = str;};
        export = opt bool false;
        requiredKeys = opt (listOf str) [];
        optionalKeyGroups = opt (listOf (listOf str)) [];
        recipients = opt (listOf str) [];
      };
    })) {};
    composedEnv = opt (attrsOf (submodule {
      options = {
        dest = mkOption {type = str;};
        baseFile = opt (nullOr str) null;
        basePath = opt (nullOr path) null;
        bindings = opt (attrsOf (submodule {
          options = {
            from = mkOption {type = str;};
            key = mkOption {type = strMatching "[A-Za-z_][A-Za-z0-9_]*";};
            optional = opt bool false;
          };
        })) {};
        mode = opt str "0600";
      };
    })) {};
    sourceTree = mkOption {
      type = package;
      readOnly = true;
    };
  };

  config = mkMerge [
    {
      secrets.sourceTree = pkgs.linkFarm "chips-secrets-source-tree" (
        if !cfg.enable
        then []
        else
          lib.flatten (mapAttrsToList (n: c:
            if builtins.length resolved.${n} == 1
            then [
              {
                name = c.source;
                path = builtins.head resolved.${n};
              }
            ]
            else [])
          cfg.collections)
      );
    }
    (mkIf cfg.enable {
      assertions =
        [
          {
            assertion =
              builtins.length colSources
              == builtins.length (lib.unique colSources)
              && builtins.length compDests == builtins.length (lib.unique compDests)
              && builtins.length exportedKeys == builtins.length (lib.unique exportedKeys);
            message = "secrets: duplicate collection sources, composedEnv destinations, or colliding exported keys";
          }
        ]
        ++ mapAttrsToList (n: c: {
          assertion = validRel c.source && builtins.length resolved.${n} == 1;
          message = "secrets.collections.${n}.source ('${c.source}') must be a valid relative path resolving uniquely in secrets.sources";
        })
        cfg.collections
        ++ concatLists (mapAttrsToList (n: comp:
          [
            {
              assertion =
                (comp.baseFile == null || comp.basePath == null)
                && (comp.baseFile == null || (!(lib.hasPrefix "/nix/store/" comp.baseFile) && (lib.hasInfix "/" comp.baseFile || builtins.hasAttr comp.baseFile cfg.collections)))
                && builtins.match "0?[0-7]{3,4}" comp.mode != null
                && !(lib.elem comp.dest colDests)
                && !(lib.elem comp.dest retired);
              message = "secrets.composedEnv.${n}: invalid baseFile/basePath/mode or destination overlap";
            }
          ]
          ++ mapAttrsToList (k: b: {
            assertion = builtins.match "[A-Za-z_][A-Za-z0-9_]*" k != null && builtins.hasAttr b.from cfg.collections;
            message = "secrets.composedEnv.${n}.bindings.${k}: invalid env name or unknown collection '${b.from}'";
          })
          comp.bindings)
        cfg.composedEnv);

      project.directories = mkIf (cfg.collections != {}) {"${cfg.destinationDirectory}".mode = mkDefault "0700";};

      devShell.hooks = mkMerge [
        (mkIf hasDecrypt {
          secrets-decrypt = {
            phase = "secrets";
            onError = "warn";
            script = ''
              ${pkgs.coreutils}/bin/mkdir -p -m 0700 ${escapeShellArg cfg.destinationDirectory}
              __rc=0
              ${concatMapStringsSep "\n" (n: ''
                sh -c ${escapeShellArg ''${cfg.decryptCommand} "$1" "$2"''} _ ${escapeShellArg "${cfg.sourceTree}/${cfg.collections.${n}.source}"} ${escapeShellArg (colPath n)} || __rc=1
              '') (builtins.attrNames cfg.collections)}
              [ "$__rc" -eq 0 ] || exit "$__rc"
            '';
          };
        })
        (mkIf (cfg.composedEnv != {}) {
          secrets-compose = {
            phase = "secrets";
            after = afterDecrypt;
            when = {inherit watchFiles;};
            onError = "warn";
            script = "${chipsSync}/bin/chips-sync env-compose --manifest ${composeManifest}";
          };
        })
        (mkIf (cfg.collections != {}) {
          secrets-check = {
            phase = "secrets";
            after = afterDecrypt;
            when = {inherit watchFiles;};
            onError = "warn";
            script = "${chipsSync}/bin/chips-sync env-check --manifest ${checkManifest}";
          };
        })
        (mkIf (exportedCols != []) {
          secrets-activate = {
            phase = "activate";
            when = "always";
            onError = "warn";
            script =
              concatMapStringsSep "\n" (n: let
                p = colPath n;
              in ''
                if [ -f ${escapeShellArg p} ] && [ ! -L ${escapeShellArg p} ]; then set -a; . ${escapeShellArg p}; set +a; fi
              '')
              exportedCols;
          };
        })
      ];
    })
  ];
}
