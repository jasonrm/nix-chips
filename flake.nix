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
      outputs = {
        inherit lib;
        templates.default = {
          path = ./templates/default;
          description = "nix flake new -t github:jasonrm/nix-chips .";
        };
      };
      perSystem = {
        pkgs,
        system,
        self,
        ...
      }: let
        nixFiles = pkgs.lib.fileset.toSource {
          root = ./.;
          fileset = pkgs.lib.fileset.fileFilter (file: file.hasExt "nix") ./.;
        };

        mkTestShell = extraModule:
          (lib.mkFlake {
            inherit inputs;
            systems = [system];
            sources.devShells = ./tests/eval-matrix/devShells;
            modules.chips = [extraModule];
          }).devShells.${
            system
          }.default;

        matrixCases = {
          empty = (mkTestShell ({...}: {})).drvPath;
          repoDefaultShell = self.devShells.${system}.default.drvPath;
          supervisord =
            (mkTestShell {
              programs.supervisord = {
                enable = true;
                programs.demo = {
                  command = ["echo" "ok"];
                  environment = {
                    A = "a,B=b";
                    PCT = "100%";
                  };
                  readiness = {tcp = "127.0.0.1:8080";};
                  restartPolicy = {maxRestarts = 3;};
                };
              };
            }).drvPath;
          haproxy =
            (mkTestShell {
              programs.supervisord.enable = true;
              services.haproxy.enable = true;
            }).drvPath;
          nginx =
            (mkTestShell {
              programs.supervisord.enable = true;
              services.nginx.enable = true;
            }).drvPath;
          mysql =
            (mkTestShell {
              programs.supervisord.enable = true;
              services.mysql.enable = true;
            }).drvPath;
          redis =
            (mkTestShell {
              programs.supervisord.enable = true;
              services.redis.servers.test.enable = true;
            }).drvPath;
          rabbitmq =
            (mkTestShell {
              programs.supervisord.enable = true;
              services.rabbitmq.enable = true;
            }).drvPath;
          phpfpm =
            (mkTestShell {
              programs.supervisord.enable = true;
              services.phpfpm.pools.www = {
                user = "nobody";
                listen = "/tmp/php.sock";
                settings = {
                  pm = "static";
                  "pm.max_children" = 2;
                };
              };
            }).drvPath;
          stubs =
            (mkTestShell ({config, ...}: {
              services.mailpit.enable = true;
              services.managed.demo = {
                enable = true;
                command = "echo ok";
              };
              toolchains = {
                nodejs.enable = true;
                bun.enable = true;
                php.enable = true;
                rust.enable = true;
              };
              secrets.enable = true;
              project.files."hello.txt" = {
                strategy = "copy";
                text = "hello\n";
              };
              programs.supervisord.serviceMetadata.demo = {
                endpoint = "http://127.0.0.1:8080";
              };
              devShell.environment = [
                ("CHIPS_STUBS_CHECK="
                  + builtins.toJSON {
                    mailpitPort = config.services.mailpit.httpPort;
                    managedCmd = config.services.managed.demo.command;
                    managedAutostart = config.services.managed.demo.autostart;
                    nodePkg = builtins.unsafeDiscardStringContext config.toolchains.nodejs.package.drvPath;
                    bunPkg = builtins.unsafeDiscardStringContext config.toolchains.bun.package.drvPath;
                    phpEnv = builtins.unsafeDiscardStringContext config.toolchains.php.env.drvPath;
                    rustTc = builtins.unsafeDiscardStringContext config.toolchains.rust.toolchain.drvPath;
                    secretsTree = builtins.unsafeDiscardStringContext config.secrets.sourceTree.drvPath;
                    fileStrategy = config.project.files."hello.txt".strategy;
                    serviceMeta = config.programs.supervisord.serviceMetadata.demo.endpoint;
                  })
              ];
            })).drvPath;
          positiveAssertion = (mkTestShell {project.address = "127.0.0.42";}).drvPath;
          warningsFixture = (mkTestShell {warnings = ["wave0-test-warning"];}).drvPath;
        };

        negativeAssertion = builtins.tryEval (builtins.seq (mkTestShell {project.address = "10.0.0.1";}).drvPath true);
        negativeWarning = builtins.tryEval (builtins.seq (mkTestShell {warnings = [(throw "forced-warning-probe")];}).drvPath true);
        negativeEnvNewline = builtins.tryEval (builtins.seq
          (mkTestShell {
            programs.supervisord = {
              enable = true;
              programs.bad = {
                command = "echo ok";
                environment = {BAD = "line1\nline2";};
              };
            };
          }).drvPath
          true);
        matrixPayload = assert !negativeAssertion.success;
        assert !negativeWarning.success;
        assert !negativeEnvNewline.success;
          builtins.mapAttrs (_: builtins.unsafeDiscardStringContext) matrixCases;
      in {
        formatter = pkgs.alejandra;
        checks.format =
          pkgs.runCommand "check-format" {
            nativeBuildInputs = [pkgs.alejandra];
          } ''
            alejandra --check ${nixFiles}
            touch "$out"
          '';
        checks.eval-matrix = pkgs.runCommand "check-eval-matrix" {} ''
          printf '%s\n' ${pkgs.lib.escapeShellArg (builtins.toJSON matrixPayload)} > "$out"
        '';
        checks.nomad-job = import ./tests/nomad-job.nix {inherit pkgs self;};
        packages.chips-deploy = pkgs.chips-deploy;
        packages.docs-data = pkgs.callPackage ./docs/generate-options.nix {
          inherit self;
        };
      };
    };
}
