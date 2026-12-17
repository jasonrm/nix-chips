{
  lib,
  pkgs,
  ...
}: let
  docsTask = desc: cmd: {
    inherit desc;
    deps = ["docs-data" "install-bun"];
    dir = "docs";
    cmds = ["${pkgs.bun}/bin/bun run ${cmd}"];
  };
in {
  config.programs = {
    bun = {
      enable = true;
      workingDirectory = "docs";
      linter = "none";
    };
    biome = {
      enable = true;
      enableTasks = true;
    };
    jujutsu.enable = true;
    taskfile.config.tasks = {
      docs-data = {
        desc = "Generate docs data";
        cmds = [
          ''
            DATA_OUT="$(${pkgs.nix}/bin/nix build .#docs-data --no-link --print-out-paths)"
            ${pkgs.findutils}/bin/find docs/public/data -mindepth 1 ! -name .gitkeep -exec ${pkgs.coreutils}/bin/rm -rf {} +
            ${pkgs.coreutils}/bin/cp -R "$DATA_OUT"/. docs/public/data/ && ${pkgs.coreutils}/bin/chmod -R u+w docs/public/data
          ''
        ];
        sources = ["docs/generate-options.nix" "docs/split-options.ts" "apps/**/*.nix" "lib/**/*.nix" "modules/**/*.nix"];
        generates = ["docs/public/data/_index.json" "docs/public/data/lib/mkFlake.json"];
      };
      dev = lib.mkForce (docsTask "Run docs development server" "dev");
      build = lib.mkForce (docsTask "Build docs for production" "build");
      docs-dev.cmds = [{task = "dev";}];
      docs-build.deps = ["build"];
    };
  };
}
