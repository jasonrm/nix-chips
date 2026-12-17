{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) concatLists mapAttrsToList mkIf mkMerge mkOption types;

  cfgFiles = config.project.files;
  cfgRetire = config.project.retireFiles;
  chipsSync = pkgs.chips-sync or (pkgs.callPackage ../../../sync {});

  projectRoot =
    if config.dir.project == null || config.dir.project == "/dev/null"
    then null
    else config.dir.project;

  validRelativePath = p:
    p
    != ""
    && p != "."
    && !(lib.hasPrefix "/" p)
    && lib.all (part: part != "" && part != "." && part != "..") (lib.splitString "/" p);

  validTargetPath = p:
    p == "." || validRelativePath p;

  sanitizeDrvName = name: let
    cleaned = lib.strings.sanitizeDerivationName name;
    noLeadingDot = lib.removePrefix "." cleaned;
  in "chips-file-${
    if noLeadingDot == ""
    then "item"
    else noLeadingDot
  }";

  resolveSourcePath = name: fileCfg:
    if fileCfg.strategy == "jsonPatch"
    then null
    else if fileCfg.source != null
    then "${fileCfg.source}"
    else if fileCfg.text != null
    then "${pkgs.writeText (sanitizeDrvName name) fileCfg.text}"
    else null;

  filesManifest = pkgs.writeText "chips-files-manifest.json" (builtins.toJSON {
    projectDir = projectRoot;
    dataDir = config.dir.data;
    protectedRoots = [];
    entries =
      mapAttrsToList (name: fileCfg: {
        inherit name;
        inherit (fileCfg) base targets strategy format patch mode backup gitIgnore onError;
        sourcePath = resolveSourcePath name fileCfg;
      })
      cfgFiles;
  });

  retireManifest = pkgs.writeText "chips-retire-manifest.json" (builtins.toJSON {
    projectDir = projectRoot;
    entries =
      map (entry: {
        inherit (entry) path sha256;
      })
      cfgRetire;
  });

  activeFileDestinations = concatLists (
    mapAttrsToList (name: fileCfg:
      map (target: let
        basePath =
          if fileCfg.base == "data"
          then config.dir.data
          else if projectRoot != null
          then projectRoot
          else "";
        rel =
          if target == "."
          then name
          else "${target}/${name}";
      in
        if basePath == ""
        then rel
        else "${basePath}/${rel}")
      fileCfg.targets)
    cfgFiles
  );

  fileAssertions = concatLists (
    mapAttrsToList (name: fileCfg: [
      {
        assertion = validRelativePath name;
        message = "project.files.${name}: name must be a relative path without leading '/' or '..' components";
      }
      {
        assertion = fileCfg.targets != [] && lib.all validTargetPath fileCfg.targets;
        message = "project.files.${name}: targets must be non-empty relative paths (or '.')";
      }
      {
        assertion =
          if fileCfg.strategy == "jsonPatch"
          then fileCfg.patch != null && fileCfg.source == null && fileCfg.text == null && lib.elem fileCfg.format ["raw" "json" "jsonc"]
          else if fileCfg.strategy == "dirSync"
          then fileCfg.source != null && fileCfg.text == null && fileCfg.patch == null
          else (fileCfg.source != null) != (fileCfg.text != null) && fileCfg.patch == null;
        message = "project.files.${name}: invalid source/text/patch combination for strategy '${fileCfg.strategy}'";
      }
      {
        assertion = fileCfg.mode == null || builtins.match "0?[0-7]{3,4}" fileCfg.mode != null;
        message = "project.files.${name}: mode must be a 3-4 digit octal string";
      }
    ])
    cfgFiles
  );

  retireAssertions =
    map (entry: {
      assertion = entry.path != "" && !(lib.elem entry.path activeFileDestinations);
      message = "project.retireFiles: '${entry.path}' must be non-empty and must not overlap active project.files destinations";
    })
    cfgRetire;
in {
  options.project = with types; {
    files = mkOption {
      type = attrsOf (submodule {
        options = {
          base = mkOption {
            type = enum ["project" "data"];
            default = "project";
          };
          targets = mkOption {
            type = listOf str;
            default = ["."];
          };
          strategy = mkOption {
            type = enum ["symlink" "copy" "merge" "jsonPatch" "dirSync"];
          };
          format = mkOption {
            type = enum ["raw" "json" "jsonc" "toml" "yaml"];
            default = "raw";
          };
          source = mkOption {
            type = nullOr (either path package);
            default = null;
          };
          text = mkOption {
            type = nullOr lines;
            default = null;
          };
          patch = mkOption {
            type = nullOr (either attrs (listOf attrs));
            default = null;
          };
          mode = mkOption {
            type = nullOr str;
            default = null;
          };
          backup = mkOption {
            type = enum ["dataDir" "sibling" "none"];
            default = "dataDir";
          };
          gitIgnore = mkOption {
            type = bool;
            default = false;
          };
          onError = mkOption {
            type = enum ["fail" "warn"];
            default = "fail";
          };
        };
      });
      default = {};
    };

    retireFiles = mkOption {
      type = listOf (submodule {
        options = {
          path = mkOption {type = str;};
          sha256 = mkOption {type = strMatching "[0-9a-fA-F]{64}";};
        };
      });
      default = [];
    };
  };

  config = mkMerge [
    (mkIf (cfgFiles != {}) {
      assertions = fileAssertions;
      devShell.hooks.chips-files = {
        phase = "files";
        after = lib.optional (config.project.shims != {}) "chips-shims";
        script = ''
          ${chipsSync}/bin/chips-sync files --manifest ${filesManifest} \
            ''${HOME:+--protected-root "$HOME/.claude" --protected-root "$HOME/.claude.json"} \
            ''${USER_CLAUDE_SKILLS:+--protected-root "$USER_CLAUDE_SKILLS"}
        '';
      };
    })
    (mkIf (cfgRetire != []) {
      assertions = retireAssertions;
      devShell.hooks.chips-retire = {
        phase = "files";
        after = lib.optional (cfgFiles != {}) "chips-files";
        onError = "warn";
        script = ''
          ${chipsSync}/bin/chips-sync retire --manifest ${retireManifest}
        '';
      };
    })
  ];
}
