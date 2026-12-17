{lib, ...}: let
  inherit (lib) genAttrs isDerivation mkOption types;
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
    outputs = mkOpt (types.attrsOf types.anything) {} "Extra top-level flake outputs.";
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
