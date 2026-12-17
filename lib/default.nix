{nixpkgs, ...} @ inputs: let
  testing = {
    evalModule = {
      pkgs,
      system ? pkgs.stdenv.hostPlatform.system,
      modules ? [],
      extraSpecialArgs ? {},
      checkAssertions ? true,
      includeChipsModules ? true,
    }: let
      inherit (pkgs) lib;
      inherit (import ./discovery.nix {inherit lib;}) nixFilesIn;
      baseModules =
        [
          (nixpkgs + "/lib/modules/generic/assertions.nix")
          (nixpkgs + "/lib/modules/generic/meta-maintainers.nix")
        ]
        ++ lib.optionals includeChipsModules (
          nixFilesIn ../modules/chips
          ++ [../modules/nixos-shims/services/nginx.nix]
        );
      raw = lib.evalModules {
        modules = baseModules ++ modules;
        specialArgs =
          {
            inherit pkgs system;
            chips = inputs.self or inputs;
            inputs = {};
            modulesPath = pkgs.path + "/nixos/modules";
            deploy = {
              env = "default";
              namespace = "default";
              baseDomain = "preview.example.com";
              src = null;
              targetSystem = "x86_64-linux";
              rev = "";
            };
            targetPkgs = pkgs;
          }
          // extraSpecialArgs;
      };
      failed = map (a: a.message) (builtins.filter (a: !a.assertion) raw.config.assertions);
    in
      if checkAssertions && failed != []
      then throw "\nFailed assertions:\n${lib.concatMapStringsSep "\n" (m: "- ${m}") failed}"
      else if checkAssertions
      then lib.showWarnings raw.config.warnings raw
      else raw;

    mkEvalCheck = {
      pkgs,
      name,
      modules ? [],
      extraSpecialArgs ? {},
      assertFn ? (_: true),
      includeChipsModules ? true,
    }: let
      evaluated = testing.evalModule {
        inherit pkgs modules extraSpecialArgs includeChipsModules;
      };
      ok = builtins.seq evaluated (assertFn evaluated);
    in
      assert ok;
        pkgs.runCommand "check-${name}" {} ''
          touch "$out"
        '';
  };
in {
  apiVersion = 2;
  capabilities = {
    nomadJobs = true;
    secrets = true;
    files = true;
    managedServices = true;
    chipsSync = true;
  };
  inherit testing;
  mkFlake = import ./mkFlake.nix inputs;
  traefik = import ./traefik.nix {inherit (nixpkgs) lib;};
  overlays = {
    unstable = throw "nix-chips: chips.lib.overlays.unstable was removed; pkgs.unstable is now provided automatically when your flake has a `nixpkgs-unstable` input (passed to mkFlake via `inherit inputs;`)";
  };
}
