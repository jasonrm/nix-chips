{
  description = "dev.mcneil.nix.nix-chips";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

    blaze.url = "github:indexable-inc/blaze";
    blaze.inputs.nixpkgs.follows = "nixpkgs";

    task-src = {
      url = "github:jasonrm/task/osc-7501";
      flake = false;
    };

    nixpkgs-staging.url = "github:jasonrm/nixpkgs-staging";
    nixpkgs-staging.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = inputs: let
    lib = import ./lib inputs;
  in
    lib.mkFlake {
      inherit inputs;
      sources.devShells = ./devShells;
      outputs = {
        inherit lib;
        templates.default = {
          path = ./templates/default;
          description = "nix flake new -t github:jasonrm/nix-chips .";
        };
      };
      perSystem = {
        pkgs,
        self,
        ...
      }: {
        formatter = pkgs.alejandra;
        checks.taskfile = import ./tests/taskfile.nix {inherit pkgs;};
        checks.nomad-job = import ./tests/nomad-job.nix {inherit pkgs self;};
        packages.chips-deploy = pkgs.chips-deploy;
        packages.docs-data = pkgs.callPackage ./docs/generate-options.nix {
          inherit self;
        };
      };
    };
}
