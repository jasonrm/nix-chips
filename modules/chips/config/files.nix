{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) concatLists mapAttrsToList mkIf mkMerge mkOption types;
  opt = type: default: mkOption {inherit type default;};
  cfgFiles = config.project.files;
  cfgRetire = config.project.retireFiles;
  chipsSync = pkgs.chips-sync or (pkgs.callPackage ../../../sync {});
  projectRoot =
    if config.dir.project == null || config.dir.project == "/dev/null"
    then null
    else config.dir.project;

  validRel = p:
    p
    != ""
    && p != "."
    && !(lib.hasPrefix "/" p)
    && lib.all (s: s != "" && s != "." && s != "..") (lib.splitString "/" p);

  drvName = name: let
    c = lib.removePrefix "." (lib.strings.sanitizeDerivationName name);
  in "chips-file-${
    if c == ""
    then "item"
    else c
  }";

  resolveSrc = name: f:
    if f.strategy == "jsonPatch"
    then null
    else if f.source != null
    then "${f.source}"
    else if f.text != null
    then "${pkgs.writeText (drvName name) f.text}"
    else null;

  filesManifest = pkgs.writeText "chips-files-manifest.json" (builtins.toJSON {
    projectDir = projectRoot;
    dataDir = config.dir.data;
    protectedRoots = [];
    entries =
      mapAttrsToList (name: f: {
        inherit name;
        inherit (f) base targets strategy format patch mode backup gitIgnore onError;
        sourcePath = resolveSrc name f;
      })
      cfgFiles;
  });

  retireManifest = pkgs.writeText "chips-retire-manifest.json" (builtins.toJSON {
    projectDir = projectRoot;
    entries = map (e: {inherit (e) path sha256;}) cfgRetire;
  });

  activeDests = concatLists (mapAttrsToList (name: f:
    map (t: let
      b =
        if f.base == "data"
        then config.dir.data
        else if projectRoot != null
        then projectRoot
        else "";
      rel =
        if t == "."
        then name
        else "${t}/${name}";
    in
      if b == ""
      then rel
      else "${b}/${rel}")
    f.targets)
  cfgFiles);
in {
  options.project = with types; {
    files = opt (attrsOf (submodule {
      options = {
        base = opt (enum ["project" "data"]) "project";
        targets = opt (listOf str) ["."];
        strategy = mkOption {type = enum ["symlink" "copy" "merge" "jsonPatch" "dirSync"];};
        format = opt (enum ["raw" "json" "jsonc" "toml" "yaml"]) "raw";
        source = opt (nullOr (either path package)) null;
        text = opt (nullOr lines) null;
        patch = opt (nullOr (either attrs (listOf attrs))) null;
        mode = opt (nullOr str) null;
        backup = opt (enum ["dataDir" "sibling" "none"]) "dataDir";
        gitIgnore = opt bool false;
        onError = opt (enum ["fail" "warn"]) "fail";
      };
    })) {};
    retireFiles = opt (listOf (submodule {
      options = {
        path = mkOption {type = str;};
        sha256 = mkOption {type = strMatching "[0-9a-fA-F]{64}";};
      };
    })) [];
  };

  config = mkMerge [
    (mkIf (cfgFiles != {}) {
      assertions = concatLists (mapAttrsToList (name: f: [
          {
            assertion = validRel name && f.targets != [] && lib.all (t: t == "." || validRel t) f.targets;
            message = "project.files.${name}: name and targets must be valid relative paths";
          }
          {
            assertion =
              (
                if f.strategy == "jsonPatch"
                then f.patch != null && f.source == null && f.text == null && lib.elem f.format ["raw" "json" "jsonc"]
                else if f.strategy == "dirSync"
                then f.source != null && f.text == null && f.patch == null
                else (f.source != null) != (f.text != null) && f.patch == null
              )
              && (f.mode == null || builtins.match "0?[0-7]{3,4}" f.mode != null);
            message = "project.files.${name}: invalid source/text/patch/mode for strategy '${f.strategy}'";
          }
        ])
        cfgFiles);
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
      assertions =
        map (e: {
          assertion = e.path != "" && !(lib.elem e.path activeDests);
          message = "project.retireFiles: '${e.path}' must be non-empty and not overlap project.files";
        })
        cfgRetire;
      devShell.hooks.chips-retire = {
        phase = "files";
        after = lib.optional (cfgFiles != {}) "chips-files";
        onError = "warn";
        script = "${chipsSync}/bin/chips-sync retire --manifest ${retireManifest}";
      };
    })
  ];
}
