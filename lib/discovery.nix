{lib}: let
  inherit (lib) concatStringsSep filterAttrs hasPrefix hasSuffix removePrefix removeSuffix replaceStrings splitString;
  stripRoot = root: path: removePrefix (removeSuffix "/" (toString root) + "/") (toString path);
in {
  nixFilesIn = dir:
    builtins.filter (p: hasSuffix ".nix" (baseNameOf p) && !builtins.any (hasPrefix "_") (splitString "/" (stripRoot dir p)))
    (lib.filesystem.listFilesRecursive dir);

  entryName = baseDir: path:
    if baseNameOf path == "default.nix" && removeSuffix "/" (toString (dirOf path)) != removeSuffix "/" (toString baseDir)
    then baseNameOf (dirOf path)
    else removeSuffix ".nix" (baseNameOf path);

  listToUniqueAttrs = context: pairs: let
    grouped = builtins.groupBy (p: p.name) pairs;
    dups = builtins.attrNames (filterAttrs (_: ps: builtins.length ps > 1) grouped);
  in
    if dups != []
    then throw ("nix-chips: duplicate ${context}(s): " + concatStringsSep ", " (map (d: "${d} (${concatStringsSep ", " (map (p: toString (p.sourcePath or p.name)) grouped.${d})})") dups))
    else builtins.listToAttrs (map (p: {inherit (p) name value;}) pairs);

  devShellName = dir: path: let
    dotted = replaceStrings ["/"] ["."] (removeSuffix ".nix" (stripRoot dir path));
  in
    if hasSuffix ".default" dotted && dotted != "default"
    then removeSuffix ".default" dotted
    else dotted;
}
