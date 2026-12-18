{
  description = "dev.mcneil.nix.nix-chips";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

    blaze.url = "github:indexable-inc/blaze";
    blaze.inputs.nixpkgs.follows = "nixpkgs";

    nixpkgs-staging.url = "github:jasonrm/nixpkgs-staging";
    nixpkgs-staging.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = inputs: let
    lib = import ./lib inputs;
  in
    lib.mkFlake {
      inherit inputs;
      sources.devShells = ./devShells;
      outputs.templates.default = {
        path = ./templates/default;
        description = "nix flake new -t github:jasonrm/nix-chips .";
      };
      perSystem = {
        pkgs,
        system,
        self,
        ...
      }: let
        docsData = pkgs.callPackage ./docs/generate-options.nix {inherit self;};
      in {
        checks =
          (import ./tests/checks.nix {
            inherit pkgs system inputs lib self docsData;
          })
          // {
            sync = import ./tests/sync.nix {inherit pkgs;};
            taskfile = import ./tests/taskfile.nix {inherit pkgs;};
            nomad-job = import ./tests/nomad-job.nix {inherit pkgs self;};
          };

        packages = {
          chips-sync = pkgs.chips-sync;
          chips-deploy = pkgs.chips-deploy;
          docs-data = docsData;
        };
      };
    }
    # types.anything wraps functions, breaking mkFlake's overlay fixed point.
    // {inherit lib;};
}
