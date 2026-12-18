{
  pkgs,
  system,
  inputs,
  lib,
  self,
  docsData,
}: let
  inherit (pkgs.lib) fileset;
  nixSrc = fileset.toSource {
    root = ../.;
    fileset = fileset.fileFilter (f: f.hasExt "nix") ../.;
  };
  lintSrc = fileset.toSource {
    root = ../.;
    fileset = fileset.unions [
      ../biome.json
      ../deploy
      ../docs/split-options.ts
      ../docs/vite.config.ts
      ../docs/src
      ../tests/deploy.test.ts
    ];
  };

  # Full-stack evaluation verifying all core modules, toolchains, programs, and services compose cleanly.
  fullStack = lib.testing.evalModule {
    inherit pkgs system;
    modules = [
      {
        dir.project = "/tmp/chips-eval";
        project.domainSuffix = "eval.test";
        toolchains = {
          nodejs.enable = true;
          bun.enable = true;
          php.enable = true;
          rust.enable = true;
        };
        programs = {
          supervisord.enable = true;
          taskfile.enable = true;
          lefthook.enable = true;
          zed.enable = true;
          jujutsu.enable = true;
          deploy.enable = true;
          lego = {
            enable = true;
            email = "test@eval.test";
          };
          nodejs.enable = true;
          bun.enable = true;
          php.enable = true;
          rust.enable = true;
          biome.enable = true;
        };
        services = {
          haproxy.enable = true;
          mysql.enable = true;
          redis.servers."" = {enable = true;};
          memcached.enable = true;
          rabbitmq.enable = true;
          mailpit.enable = true;
          victorialogs.enable = true;
          elasticmq.enable = true;
          garage.enable = true;
          dynamodb.enable = true;
          imgproxy.enable = true;
          tomcat.enable = true;
          managed.demo = {
            enable = true;
            command = ["${pkgs.coreutils}/bin/sleep" "1"];
            ports.http = 18123;
            routes = [
              {
                subdomain = "demo";
                port = "http";
                adminLink = true;
              }
            ];
          };
        };
      }
    ];
  };

  traefikStack = lib.testing.evalModule {
    inherit pkgs system;
    modules = [
      {
        dir.project = "/tmp/chips-eval";
        project = {
          domainSuffix = "eval.test";
          proxy = "traefik";
        };
        services.traefik.enable = true;
      }
    ];
  };

  # Verify assertions actually fire on invalid address and port collisions.
  badAddr = builtins.tryEval (lib.testing.evalModule {
    inherit pkgs system;
    modules = [{project.address = "8.8.8.8";}];
  });
  portCollision = builtins.tryEval (lib.testing.evalModule {
    inherit pkgs system;
    modules = [
      {
        ports.allocations = {
          a = {
            port = 19999;
            owner = "a";
          };
          b = {
            port = 19999;
            owner = "b";
          };
        };
      }
    ];
  });
  composableFlake = self.lib.mkFlake [
    {
      inherit inputs;
      systems = [system];
      outputs.meta.a = 1;
    }
    {
      sources.devShells = ./eval-matrix/devShells;
      outputs.meta.b = 2;
    }
  ];
  # Exercise the public mkFlake through a downstream nixpkgs fixed point.
  consumer = import inputs.nixpkgs {
    inherit system;
    overlays = [composableFlake.overlays.default];
  };
in {
  format = pkgs.runCommand "check-format" {nativeBuildInputs = [pkgs.alejandra];} ''
    alejandra --check ${nixSrc}
    touch "$out"
  '';

  typecheck-lint =
    pkgs.runCommand "check-typecheck-lint" {
      nativeBuildInputs = [pkgs.biome pkgs.typescript];
    } ''
      cd ${lintSrc}
      biome check --vcs-enabled=false .
      tsc --noEmit -p deploy/tsconfig.json
      touch "$out"
    '';

  eval-matrix = assert builtins.seq fullStack.config.devShell.output.drvPath true;
  assert builtins.seq traefikStack.config.devShell.output.drvPath true;
  assert !badAddr.success;
  assert !portCollision.success;
  # The wrapped overlay recursed while resolving cargo from rustPackages.
  assert builtins.seq consumer.cargo.drvPath true;
  assert composableFlake.meta
  == {
    a = 1;
    b = 2;
  };
    pkgs.runCommand "check-eval-matrix" {nativeBuildInputs = [pkgs.jq];} ''
      jq -e '(.options | map(.name)) | index("nomadJobs.jobs.groups.tasks.script") != null' ${docsData}/chips/config/nomadJob.json >/dev/null
      jq -e '(.options | map(.name)) | index("services.managed.command") != null' ${docsData}/chips/services/managed.json >/dev/null
      test -f ${docsData}/_index.json
      test -f ${docsData}/lib/mkFlake.json
      touch "$out"
    '';
}
