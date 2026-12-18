{lib, ...}: let
  inherit (lib) genAttrs isDerivation mkOption types;
  # Merge output namespaces, never function results. Wrapping a constructor
  # loses its argument names and forces the overlay fixed point it returns.
  outputValue = lib.mkOptionType {
    name = "flakeOutput";
    description = "flake output";
    merge = loc: defs: let
      namespace = v: builtins.isAttrs v && !lib.isStringLike v && !(v ? _type) && !(v ? __functor);
    in
      if builtins.all (d: namespace d.value) defs
      # Strict attrsOf inspects each child's outer form to omit mkIf false keys.
      then (types.attrsOf outputValue).merge loc defs
      else if builtins.any (d: builtins.isAttrs d.value || builtins.isFunction d.value) defs
      then lib.mergeOneOption loc defs
      else lib.mergeEqualOption loc defs;
  };
  mergeAttrs = a: b:
    if builtins.isAttrs a && builtins.isAttrs b && !isDerivation a && !isDerivation b
    then a // b
    else b;
  perSystemType = lib.mkOptionType {
    name = "perSystemFunction";
    description = "function returning per-system flake outputs";
    check = builtins.isFunction;
    merge = _: defs: args:
      builtins.foldl' (acc: def: let
        res = def.value args;
      in
        builtins.foldl' (m: k: m // {${k} = mergeAttrs (m.${k} or null) res.${k};}) acc (builtins.attrNames res)) {}
      defs;
  };
  mkOpt = type: default: description: mkOption {inherit type default description;};
in {
  options = {
    inputs = mkOption {
      type = types.attrs;
      description = "Consuming flake inputs (`inherit inputs;`).";
    };
    outputs = mkOpt (types.attrsOf outputValue) {} "Extra flake outputs. Namespaces merge recursively; functions must have a single definition.";
    systems = mkOpt (types.listOf types.str) ["aarch64-darwin" "aarch64-linux" "x86_64-linux"] "Target systems.";
    sources = genAttrs ["apps" "checks" "devShells" "packages" "dockerImages" "nomadJobs" "nixosModules" "nixosConfigurations" "darwinConfigurations" "homeConfigurations"] (
      n: mkOpt (types.nullOr types.path) null "Directory containing ${n}."
    );
    devShells.aliases = mkOpt (types.attrsOf types.str) {} "Alias names for existing devShells.";
    nixpkgs = {
      config = mkOpt (types.lazyAttrsOf types.raw) {} "Nixpkgs config.";
      overlays = mkOpt (types.listOf types.raw) [] "Nixpkgs overlays.";
    };
    modules = genAttrs ["chips" "nixos" "darwin" "home" "nomadJobs"] (n: mkOpt (types.listOf types.raw) [] "Extra ${n} modules.");
    specialArgs = genAttrs ["nixos" "darwin" "home"] (n: mkOpt (types.lazyAttrsOf types.raw) {} "Extra specialArgs for ${n}.");
    darwin.lib = mkOpt (types.nullOr types.raw) null "nix-darwin library (e.g. `nix-darwin.lib`).";
    perSystem = mkOpt perSystemType ({...}: {}) "Per-system `{pkgs, system, inputs, self}` outputs function.";
  };
}
