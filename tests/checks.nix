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
          elasticmq = {
            enable = true;
            queues = {
              reports.deadLetterQueue.name = "failed";
              failed = {};
            };
          };
          phpfpm.pools.frontend = {
            phpPackage = pkgs.php.buildEnv {extraConfig = "memory_limit = 512M";};
            settings = {
              pm = "static";
              "pm.max_children" = 2;
            };
          };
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
      outputs.lib.mkProject = {systems}: self.lib.mkFlake {inherit inputs systems;};
    }
    {
      sources.devShells = ./eval-matrix/devShells;
      outputs.meta.b = 2;
      outputs.lib.disabled = pkgs.lib.mkIf false "unused";
    }
  ];
  # A kit can re-export a constructor alongside another module's metadata.
  project = composableFlake.lib.mkProject {systems = [system];};
  conflicting = self.lib.mkFlake [
    {inherit inputs;}
    {outputs.lib.mkProject = x: x;}
    {outputs.lib.mkProject = _: {};}
  ];
  consumer = import inputs.nixpkgs {
    inherit system;
    overlays = [project.overlays.default];
  };
in {
  format = pkgs.runCommand "check-format" {nativeBuildInputs = [pkgs.alejandra];} ''
    alejandra --check ${nixSrc}
    touch "$out"
  '';

  shell-entry = let
    shell = hooks: let
      projectShell = lib.testing.evalModule {
        inherit pkgs system;
        modules = [
          {
            devShell = {
              requireProjectDirectory = true;
              allowedProjectDirectories = ["../allowed"];
              hooks = pkgs.lib.mkForce hooks;
            };
          }
        ];
      };
    in
      pkgs.writeText "shell-hook" projectShell.config.devShell.output.shellHook;
    bare = shell {};
    setup = shell {probe.script = "echo setup >> runs";};
  in
    pkgs.runCommand "check-shell-entry" {} ''
      mkdir allowed allowed-sibling
      # The relative allowlist resolves from each entry directory, not the build root.
      test "$(cd allowed-sibling && realpath ../allowed)" = "$(realpath allowed)"
      for hook in ${bare} ${setup}; do
        if (cd allowed-sibling && source "$hook"); then exit 1; fi
        test ! -e allowed-sibling/.chips
        test ! -e allowed-sibling/runs
      done
      cd allowed
      source ${bare}
      profile_rc=$PWD/profile.rc
      touch "$profile_rc"
      source ${setup}
      source ${setup}
      test "$(cat runs)" = setup
      touch "$out"
    '';

  service-configs = let
    programs = fullStack.config.programs.supervisord.programs;
    mq = fullStack.config.services.elasticmq;
    checkQueues = pkgs.writeText "CheckQueues.java" ''
      import com.typesafe.config.ConfigFactory;
      import org.elasticmq.server.config.ElasticMQServerConfig;
      class CheckQueues {
        public static void main(String[] args) {
          var config = new ElasticMQServerConfig(ConfigFactory.load());
          if (config.baseQueues().size() != 2) throw new AssertionError();
        }
      }
    '';
  in
    pkgs.runCommand "check-service-configs" {} ''
      set -o pipefail
      ${programs.phpfpm-frontend.command} -t 2>&1 | tee fpm.log
      ${programs.phpfpm-frontend.command} -i | grep '^memory_limit => 512M =>'
      if grep -i 'already loaded' fpm.log; then exit 1; fi
      mkdir conf.d
      echo "memory_limit = 768M" > conf.d/override.ini
      PHP_INI_SCAN_DIR="$PWD/conf.d" ${programs.phpfpm-frontend.command} -i | grep '^memory_limit => 768M =>'
      JAVA_TOOL_OPTIONS=${pkgs.lib.escapeShellArg programs.elasticmq.environment.JAVA_TOOL_OPTIONS} \
        ${pkgs.jdk}/bin/java -cp ${mq.package}/share/elasticmq-server/elasticmq-server.jar ${checkQueues}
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
  assert builtins.functionArgs composableFlake.lib.mkProject == {systems = false;};
  assert !(composableFlake.lib ? disabled);
  assert !(builtins.tryEval conflicting.lib.mkProject).success;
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
