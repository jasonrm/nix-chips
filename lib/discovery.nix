{lib}: let
  inherit (lib) concatStringsSep filterAttrs filesystem hasPrefix hasSuffix removePrefix removeSuffix replaceStrings splitString;
  inherit (filesystem) listFilesRecursive;

  hasUnderscoreSegment = rootDir: path: let
    rootStr = removeSuffix "/" (toString rootDir);
    rel = removePrefix (rootStr + "/") (toString path);
    segments = splitString "/" rel;
  in
    builtins.any (seg: hasPrefix "_" seg) segments;

  onlyNix = rootDir: path:
    hasSuffix ".nix" (baseNameOf path) && !(hasUnderscoreSegment rootDir path);
in {
  nixFilesIn = directory: builtins.filter (onlyNix directory) (listFilesRecursive directory);

  nixFileName = path:
    if baseNameOf path == "default.nix"
    then baseNameOf (dirOf path)
    else removeSuffix ".nix" (baseNameOf path);

  entryName = baseDir: path: let
    base = baseNameOf path;
  in
    if base == "default.nix" && removeSuffix "/" (toString (dirOf path)) != removeSuffix "/" (toString baseDir)
    then baseNameOf (dirOf path)
    else removeSuffix ".nix" base;

  listToUniqueAttrs = context: pairs: let
    grouped = builtins.groupBy (p: p.name) pairs;
    dups = builtins.attrNames (filterAttrs (_: ps: builtins.length ps > 1) grouped);
  in
    if dups != []
    then
      throw (
        "nix-chips: duplicate discovered ${context} name(s): "
        + concatStringsSep ", " (
          map (d: "${d} (${concatStringsSep ", " (map (p: toString (p.sourcePath or p.name)) grouped.${d})})") dups
        )
      )
    else builtins.listToAttrs (map (p: {inherit (p) name value;}) pairs);

  devShellName = devShellsDir: path: let
    dirStr = removeSuffix "/" (toString devShellsDir);
    pathStr = toString path;
    relative = removePrefix (dirStr + "/") pathStr;
    withoutNix = removeSuffix ".nix" relative;
    dotted = replaceStrings ["/"] ["."] withoutNix;
  in
    if hasSuffix ".default" dotted && dotted != "default"
    then removeSuffix ".default" dotted
    else dotted;
}
