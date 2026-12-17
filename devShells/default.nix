{
  lib,
  pkgs,
  ...
}: {
  config = {
    programs.bun = {
      enable = true;
      workingDirectory = "docs";
      linter = "none";
    };

    programs.biome.enable = true;

    programs.taskfile.config.tasks = let
      copyDocsData = ''
        DATA_OUT="$(${pkgs.nix}/bin/nix build .#docs-data --no-link --print-out-paths)"
        ${pkgs.findutils}/bin/find docs/public/data -mindepth 1 ! -name .gitkeep -exec ${pkgs.coreutils}/bin/rm -rf {} +
        ${pkgs.coreutils}/bin/cp -R "$DATA_OUT"/. docs/public/data/
        ${pkgs.coreutils}/bin/chmod -R u+w docs/public/data
      '';
    in {
      docs-data = {
        desc = "Generate docs data";
        cmds = [copyDocsData];
        sources = [
          "docs/generate-options.nix"
          "docs/split-options.ts"
          "apps/**/*.nix"
          "lib/**/*.nix"
          "modules/**/*.nix"
        ];
        generates = [
          "docs/public/data/_index.json"
          "docs/public/data/lib/mkFlake.json"
        ];
      };

      docs-dev = {
        desc = "Run docs development server";
        deps = [
          "docs-data"
          "install-bun"
        ];
        dir = "docs";
        cmds = ["${pkgs.bun}/bin/bun run dev"];
      };

      docs-build = {
        desc = "Build docs for production";
        deps = [
          "docs-data"
          "install-bun"
        ];
        dir = "docs";
        cmds = ["${pkgs.bun}/bin/bun run build"];
      };

      check-tsc = lib.mkDefault {
        desc = "Type-check docs TypeScript";
        deps = ["install-bun"];
        dir = "docs";
        cmds = ["./node_modules/.bin/tsc --noEmit -p tsconfig.json"];
      };

      check-biome = lib.mkDefault {
        desc = "Check docs formatting and lint rules with Biome";
        cmds = ["${pkgs.biome}/bin/biome check docs"];
      };

      check.deps = [
        "check-biome"
      ];

      dev = lib.mkForce {
        desc = "Run docs development server";
        cmds = [{task = "docs-dev";}];
      };

      build = lib.mkForce {
        desc = "Build docs for production";
        deps = ["docs-build"];
      };
    };

    programs.jujutsu.enable = true;
  };
}
