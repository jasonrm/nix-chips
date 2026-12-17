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

        track1ConfigModules = [
          ./modules/chips/config/dir.nix
          ./modules/chips/config/project.nix
          ./modules/chips/config/ports.nix
          ./modules/chips/config/shell.nix
          ./modules/chips/config/dns.nix
          ./modules/chips/config/loopback.nix
        ];

        evalTrack1 = extraModules:
          lib.testing.evalModule {
            inherit pkgs system;
            includeChipsModules = false;
            modules =
              track1ConfigModules
              ++ (
                if builtins.isList extraModules
                then extraModules
                else [extraModules]
              );
          };

        evalDocker = extraModule:
          lib.testing.evalModule {
            inherit pkgs system;
            includeChipsModules = false;
            modules = [
              ./modules/chips/config/dockerImage.nix
              extraModule
            ];
          };

        # Verify composable mkFlake kits + perSystem precedence + outputs merge + modules.nomadJobs
        composableFlake = lib.mkFlake [
          {
            inherit inputs;
            systems = [system];
            nixpkgs.config = {allowUnfree = true;};
            specialArgs.nixos = {kitA = 1;};
            outputs.kitMeta.fromA = true;
            modules.nomadJobs = [({...}: {})];
            perSystem = {...}: {
              packages.fromKitA = pkgs.hello;
            };
          }
          {
            sources.devShells = ./tests/eval-matrix/devShells;
            specialArgs.nixos = {kitB = 2;};
            outputs.kitMeta.fromB = true;
            perSystem = {...}: {
              packages.fromKitB = pkgs.hello;
            };
          }
        ];

        # Verify discovery helpers ignore _-prefixed files/segments and name <dir>/default.nix after <dir>
        discoveryLib = import ./lib/discovery.nix {inherit (pkgs) lib;};
        discoveryFixture = pkgs.runCommand "discovery-fixture" {} ''
          mkdir -p "$out/pkg-a" "$out/_hidden" "$out/nested/_priv"
          touch "$out/root.nix" "$out/default.nix" "$out/pkg-a/default.nix" "$out/_shared.nix" "$out/_hidden/ignored.nix" "$out/nested/_priv/nope.nix"
        '';
        discoveredNames = builtins.sort builtins.lessThan (
          map (discoveryLib.entryName discoveryFixture) (discoveryLib.nixFilesIn discoveryFixture)
        );
        duplicateDiscoveryProbe = builtins.tryEval (
          builtins.seq (
            discoveryLib.listToUniqueAttrs "package" [
              {
                name = "dup";
                sourcePath = "/a.nix";
                value = 1;
              }
              {
                name = "dup";
                sourcePath = "/b.nix";
                value = 2;
              }
            ]
          )
          true
        );

        # Verify missing darwin.lib fails loudly when sources.darwinConfigurations is set
        missingDarwinLibProbe = builtins.tryEval (
          builtins.attrNames (
            (lib.mkFlake {
              inherit inputs;
              systems = [system];
              sources.darwinConfigurations = ./tests/eval-matrix;
            }).darwinConfigurations
          )
        );

        # Verify minimal nomadJob stub evaluates cleanly
        nomadStubEval = lib.testing.evalModule {
          inherit pkgs system;
          includeChipsModules = false;
          extraSpecialArgs = {
            targetPkgs = pkgs;
            deploy = {
              env = "default";
              namespace = "default";
              baseDomain = "preview.example.com";
              src = null;
              targetSystem = "x86_64-linux";
              rev = "";
            };
          };
          modules = [
            ./modules/chips/config/nomadJob.nix
            {
              nomadJobs.jobs.demo = {
                targetHost = "ssh-ng://build-host";
                datacenters = ["dc1"];
                groups.web.tasks.app = {
                  command = "echo";
                  args = ["ok"];
                };
              };
            }
          ];
        };

        templateEval = evalTrack1 [./templates/default/nix/devShells/default.nix];

        dockerEval = evalDocker {
          dockerImages.images.app = {
            contents = [pkgs.hello];
            command = ["hello" "--greeting" "hi"];
            environment = ["FOO=bar"];
            config.Env = ["BAZ=qux"];
          };
        };

        dnsAndLoopbackEval = evalTrack1 [
          {
            options.programs.supervisord.programs = pkgs.lib.mkOption {
              type = pkgs.lib.types.attrsOf pkgs.lib.types.raw;
              default = {};
            };
            options.programs.taskfile.config.tasks = pkgs.lib.mkOption {
              type = pkgs.lib.types.attrsOf pkgs.lib.types.raw;
              default = {};
            };
            config = {
              project = {
                name = "eval-demo";
                dns.enable = true;
                proxy = "traefik";
              };
              dir.project = "/tmp/eval-demo";
              workspace = {
                repositories = {frontend = "front";};
                allowJjWorkspaces = true;
              };
              devShell.env = {
                SAFE_KEY = "hello world";
                URL_LIKE = "github:org/repo?ref=main&dir=sub";
              };
              devShell.pathAdditions = ["/tmp/abs-bin" "rel/bin"];
            };
          }
        ];

        distinctPortEval = evalTrack1 {
          ports.allocations = {
            svcA = {
              host = "127.0.0.10";
              port = 8080;
              owner = "a";
            };
            svcB = {
              host = "127.0.0.11";
              port = 8080;
              owner = "b";
            };
          };
        };

        matrixCases = {
          apiVersion = lib.apiVersion;
          capabilities = lib.capabilities;
          emptyDrv = (evalTrack1 {}).config.devShell.output.drvPath;
          templateDrv = templateEval.config.devShell.output.drvPath;
          composableHasHello = composableFlake.packages.${system}.fromKitA.drvPath;
          composableHasKitB = composableFlake.packages.${system}.fromKitB.drvPath;
          composableHasFormatter = composableFlake.formatter.${system}.drvPath;
          discoveredNames = discoveredNames;
          dnsPortAlloc = dnsAndLoopbackEval.config.ports.allocations.dns.port;
          dnsProxy = dnsAndLoopbackEval.config.project.proxy;
          allowedDirs = dnsAndLoopbackEval.config.devShell.allowedProjectDirectories;
          distinctPortCount = builtins.length (builtins.attrNames distinctPortEval.config.ports.allocations);
          dockerImageDrv = dockerEval.config.dockerImages.output.app.drvPath;
          nomadJobDrv = nomadStubEval.config.nomadJobs.output.demo.metaJson.drvPath;
          positiveAddress = (evalTrack1 {project.address = "127.0.0.42";}).config.devShell.output.drvPath;
          warningsFixture = (evalTrack1 {warnings = ["track1-test-warning"];}).config.devShell.output.drvPath;
        };

        # Negative probes (all must fail loudly)
        negBadAddress = builtins.tryEval (builtins.seq (evalTrack1 {project.address = "10.0.0.1";}).config.devShell.output.drvPath true);
        negBadAddressOctet = builtins.tryEval (builtins.seq (evalTrack1 {project.address = "127.256.0.1";}).config.devShell.output.drvPath true);
        negBadDomain = builtins.tryEval (builtins.seq (evalTrack1 {project.domainSuffix = "../etc";}).config.devShell.output.drvPath true);
        negDevNullDir = builtins.tryEval (builtins.seq (evalTrack1 {dir.project = "/dev/null";}).config.devShell.output.drvPath true);
        negBadEnvKey = builtins.tryEval (builtins.seq (evalTrack1 {devShell.env."BAD-KEY" = "1";}).config.devShell.output.drvPath true);
        negUnknownHook = builtins.tryEval (
          builtins.seq
          (
            evalTrack1 {
              devShell.hooks.a = {
                after = ["missing"];
                script = "true";
              };
            }
          ).config.devShell.output.drvPath
          true
        );
        negHookCycle = builtins.tryEval (
          builtins.seq
          (
            evalTrack1 {
              devShell.hooks = {
                a = {
                  after = ["b"];
                  script = "true";
                };
                b = {
                  after = ["a"];
                  script = "true";
                };
              };
            }
          ).config.devShell.output.drvPath
          true
        );
        negPortCollision = builtins.tryEval (
          builtins.seq
          (
            evalTrack1 {
              ports.allocations = {
                a = {
                  host = "127.0.0.2";
                  port = 9000;
                  owner = "a";
                };
                b = {
                  host = "127.0.0.2";
                  port = 9000;
                  owner = "b";
                };
              };
            }
          ).config.devShell.output.drvPath
          true
        );
        negWildcardPortCollision = builtins.tryEval (
          builtins.seq
          (
            evalTrack1 {
              ports.allocations = {
                a = {
                  host = "0.0.0.0";
                  port = 9000;
                  owner = "a";
                };
                b = {
                  host = "127.0.0.2";
                  port = 9000;
                  owner = "b";
                };
              };
            }
          ).config.devShell.output.drvPath
          true
        );
        negWarning = builtins.tryEval (builtins.seq (evalTrack1 {warnings = [(throw "forced-warning-probe")];}).config.devShell.output.drvPath true);
        negActivateWrongWhen = builtins.tryEval (
          builtins.seq
          (
            evalTrack1 {
              devShell.hooks.act = {
                phase = "activate";
                when = "generation";
                script = "true";
              };
            }
          ).config.devShell.output.drvPath
          true
        );

        matrixPayload = assert lib.apiVersion == 2;
        assert discoveredNames == ["default" "pkg-a" "root"];
        assert !duplicateDiscoveryProbe.success;
        assert !missingDarwinLibProbe.success;
        assert !negBadAddress.success;
        assert !negBadAddressOctet.success;
        assert !negBadDomain.success;
        assert !negDevNullDir.success;
        assert !negBadEnvKey.success;
        assert !negUnknownHook.success;
        assert !negHookCycle.success;
        assert !negPortCollision.success;
        assert !negWildcardPortCollision.success;
        assert !negWarning.success;
        assert !negActivateWrongWhen.success;
          builtins.mapAttrs (_: v:
            if builtins.isString v
            then builtins.unsafeDiscardStringContext v
            else v)
          matrixCases;

        evalLibCheck = lib.testing.mkEvalCheck {
          inherit pkgs;
          name = "track1-lib-testing";
          includeChipsModules = false;
          modules =
            track1ConfigModules
            ++ [
              {
                project.name = "testing-check";
                project.address = "127.0.0.55";
              }
            ];
          assertFn = ev: ev.config.project.address == "127.0.0.55";
        };

        # Full-repo multi-service evaluation matrix across Tracks 1-5
        dummySecretRoot = pkgs.runCommand "eval-matrix-secrets" {} ''
          mkdir -p "$out/secrets"
          printf 'AGE-CIPHERTEXT\n' > "$out/secrets/app.env.age"
        '';

        evalFull = extraModules:
          lib.testing.evalModule {
            inherit pkgs system;
            includeChipsModules = true;
            modules =
              if builtins.isList extraModules
              then extraModules
              else [extraModules];
          };

        fullStackBase = {
          dir.project = "/tmp/chips-full-stack";
          workspace = {
            repositories = {frontend = "apps/web";};
            allowJjWorkspaces = true;
          };
          project = {
            name = "full-stack";
            address = "127.0.0.42";
            domainSuffix = "stack.test";
            dns.enable = true;
            directories."/tmp/chips-full-stack/var".mode = "0750";
            shims.hello = pkgs.hello;
            files."README.local.md" = {
              strategy = "copy";
              text = "hello\n";
            };
            retireFiles = [
              {
                path = "/tmp/chips-full-stack/old.env";
                sha256 = "0000000000000000000000000000000000000000000000000000000000000000";
              }
            ];
          };
          secrets = {
            enable = true;
            sources.root = dummySecretRoot;
            decryptCommand = "cp";
            collections.app = {
              source = "secrets/app.env.age";
              export = true;
              requiredKeys = ["APP_KEY"];
            };
            composedEnv.dotenv = {
              dest = "/tmp/chips-full-stack/.env";
              baseFile = "app";
              bindings.APP_SECRET = {
                from = "app";
                key = "APP_KEY";
              };
            };
          };
          toolchains = {
            nodejs.enable = true;
            bun.enable = true;
            php.enable = true;
            rust.enable = true;
          };
          programs = {
            supervisord = {
              enable = true;
              metaProfiles.worker = ["worker"];
            };
            taskfile.enable = true;
            lefthook.enable = true;
            zed.enable = true;
            jujutsu.enable = true;
            biome.enable = true;
            nodejs.enable = true;
            bun.enable = true;
            rust.enable = true;
            php.enable = true;
            deploy = {
              enable = true;
              flake = "/tmp/fake-flake";
              job = "demo";
            };
            lego = {
              enable = true;
              email = "ops@stack.test";
              envFile = "/tmp/lego.env";
            };
          };
          services = {
            managed.worker = {
              enable = true;
              command = "echo worker";
              env.PCT = "100%";
              profiles = ["bg"];
              ports.http = 18123;
              readiness.tcp = "127.0.0.42:18123";
              routes = [
                {
                  subdomain = "worker";
                  port = "http";
                  adminLink = true;
                }
              ];
              runtimeEnv.WORKER_ENABLED = "1";
            };
            mysql = {
              enable = true;
              ensureDatabases = ["app"];
              ensureUsers = [
                {
                  name = "app";
                  ensurePermissions."app.*" = "ALL PRIVILEGES";
                }
              ];
            };
            phpfpm.enable = true;
            php = {
              sharedEnv.SHARED_FLAG = "1";
              instances.app.enable = true;
            };
            redis.enable = true;
            rabbitmq.enable = true;
            mailpit.enable = true;
            victorialogs = {
              enable = true;
              fileInputs.app.include = ["/tmp/chips-full-stack/app-logs/*.jsonl"];
            };
            elasticmq = {
              enable = true;
              queues.jobs.fifo = true;
            };
            garage.enable = true;
            tomcat.enable = true;
            vite.instances.web.enable = true;
            dynamodb.enable = true;
            imgproxy.enable = true;
            memcached.enable = true;
            sql-tap.instances.db = {
              enable = true;
              driver = "mysql";
              upstream = "127.0.0.42:3306";
            };
          };
        };

        fullHaproxyEval = evalFull [
          fullStackBase
          {
            project.proxy = "haproxy";
            services.haproxy = {
              enable = true;
              stats.enable = true;
            };
          }
        ];

        fullTraefikEval = evalFull [
          fullStackBase
          {
            project.proxy = "traefik";
            services.traefik = {
              enable = true;
              enableHttps = true;
            };
          }
        ];

        fullNoneEval = evalFull [
          fullStackBase
          {
            project.proxy = "none";
          }
        ];

        nullProjectWorkspaceEval = evalFull {
          dir.project = null;
          workspace = {
            root = "/tmp/ws";
            repositories = {api = "services/api";};
            allowJjWorkspaces = true;
          };
          programs.jujutsu.enable = true;
        };

        negManagedProfileNoCmd = builtins.tryEval (
          builtins.seq
          (evalFull {
            services.managed.bad = {
              enable = true;
              profiles = ["bg"];
            };
          }).config.devShell.output.drvPath
          true
        );

        negManagedUnknownPort = builtins.tryEval (
          builtins.seq
          (evalFull {
            services.managed.bad = {
              enable = true;
              command = "true";
              routes = [{port = "missing";}];
            };
          }).config.devShell.output.drvPath
          true
        );

        negLegoStoreEnvFile = builtins.tryEval (
          builtins.seq
          (evalFull {
            programs.lego = {
              enable = true;
              email = "ops@stack.test";
              envFile = "${pkgs.hello}/env";
            };
          }).config.devShell.output.drvPath
          true
        );

        negFullPortCollision = builtins.tryEval (
          builtins.seq
          (evalFull {
            services.redis.enable = true;
            services.managed.clash = {
              enable = true;
              command = "true";
              ports.http = 6379;
            };
          }).config.devShell.output.drvPath
          true
        );

        negFullWarning = builtins.tryEval (
          builtins.seq
          (evalFull {
            warnings = [(throw "full-stack-warning-probe")];
          }).config.devShell.output.drvPath
          true
        );

        negPhpSslPortCollision = builtins.tryEval (
          builtins.seq
          (evalFull {
            dir.project = "/tmp/chips-php-ssl-collision";
            project.proxy = "none";
            programs.lego = {
              enable = true;
              email = "ops@stack.test";
            };
            services.php.instances.app.enable = true;
            services.managed.conflict = {
              enable = true;
              command = "true";
              ports.https = 443;
            };
          }).config.devShell.output.drvPath
          true
        );

        negReservedPhpProbes =
          builtins.map (
            cfgMod:
              builtins.tryEval (
                builtins.deepSeq
                (evalFull cfgMod).config.devShell.output.drvPath
                true
              )
          ) [
            {
              programs.php = {
                enable = true;
                phpEnv."BAD-NAME" = "";
              };
            }
            {
              programs.php = {
                enable = true;
                phpEnv.CHIPS_CLI_PHP_UNSET_KEYS = "";
              };
            }
            {services.php.sharedEnv.CHIPS_PHP_UNSET_KEYS = "";}
            {
              services.phpfpm.pools.custom = {
                inheritEnv = ["CHIPS_PHP_UNSET_KEYS"];
                settings = {
                  pm = "static";
                  "pm.max_children" = 1;
                };
              };
            }
          ];

        # Cross-track interaction fixtures
        profiledAutostartEval = evalFull {
          programs.supervisord.enable = true;
          project.profiles.bg = ["extworker"];
          services.managed.profiledAuto = {
            enable = true;
            command = "echo auto";
            profiles = ["bg"];
            autostart = true;
          };
          services.managed.extworker = {
            enable = true;
            command = "echo ext1";
          };
        };

        supervisordRuntimeEval = evalFull {
          programs.supervisord = {
            enable = true;
            programs = {
              depSvc = {
                command = "echo dep";
                readiness.tcp = "127.0.0.42:18124";
              };
              consumerSvc = {
                command = "echo consumer";
                depends_on = ["depSvc"];
                envFiles = ["/tmp/consumer.env"];
              };
              nullenv = {
                command = "echo ok";
                envFiles = null;
              };
              hijackTest = {
                command = "sh -c 'printf \"%s\\n\" \"$HIJACK_TEST\" > \"$HIJACK_OUT\"'";
                envFiles = ["app.env"];
              };
              failingEnvSvc = {
                command = "sh -c 'touch \"$FAILING_ENV_MARKER\"'";
                envFiles = ["failing.env"];
              };
            };
          };
        };

        phpSharedOverrideEval = evalFull {
          services.php.sharedEnv = {
            SHARED_KEY = "from-service";
            KEEP_KEY = "keep";
          };
          programs.php = {
            enable = true;
            extraConfig = ''
              auto_prepend_file = "/tmp/my app/bootstrap.php" ; note
            '';
            phpEnv.SHARED_KEY = "from-program";
          };
        };

        phpInstanceCollisionEval = evalFull {
          dir.project = "/tmp/chips-php-instance-test";
          services.php = {
            sharedEnv.COLLIDE = "shared";
            poolConfig.clear_env = true;
            instances.app = {
              enable = true;
              envFiles = ["/tmp/a.env"];
              phpEnv = {
                COLLIDE = "instance";
                BOOL_TRUE = true;
                BOOL_FALSE = false;
                INT_VAL = 42;
              };
              php.extraConfig = ''
                auto_prepend_file = "/tmp/my app/bootstrap.php" ; note
              '';
            };
          };
        };

        phpSingleQuotePrependEval = evalFull {
          dir.project = "/tmp/chips-php-sq-prepend";
          services.php = {
            sharedEnv.SHARED_SQ = "1";
            instances.app = {
              enable = true;
              php.extraConfig = "auto_prepend_file = '\${APP_ROOT}/bootstrap.php'\n";
            };
          };
          programs.php = {
            enable = true;
            extraConfig = "auto_prepend_file = '\${APP_ROOT}/bootstrap.php'\n";
          };
        };

        phpRuntimeOverrideEval = evalFull {
          services.php.sharedEnv = {
            COLLIDE = "shared";
            ONLY_SHARED = "shared";
            FLAG_PHPENV_EMPTY = "shared_default";
          };
          programs.php = {
            enable = true;
            phpEnv = {
              COLLIDE = "program";
              FLAG_PHPENV_EMPTY = "";
              BOOL_TRUE = true;
              BOOL_FALSE = false;
              INT_VAL = 42;
            };
          };
        };

        phpRuntimeStackEval = evalFull {
          dir.project = "/tmp/chips-php-runtime-stack";
          dir.data = "/tmp/chips-php-runtime-stack/.chips";
          services.phpfpm.settings.error_log = "/dev/stderr";
          services.php = {
            sharedEnv = {
              PATH = "/nonexistent-app-bin";
              SHARED_ONLY = "from_shared";
              FLAG_ENV_EMPTY = "shared_default";
              FLAG_PHPENV_EMPTY = "shared_default";
              SHARED_EMPTY = "";
              CLI_ORDER = "from_shared";
            };
            poolConfig = {
              pm = "static";
              "pm.max_children" = 1;
              clear_env = true;
            };
            instances.app = {
              enable = true;
              envFiles = ["runtime.env"];
              phpEnv = {
                COLLIDE = "from_phpEnv";
                FLAG_PHPENV_EMPTY = "";
                CLI_ORDER = "from_phpEnv";
              };
              php.extraConfig = ''
                auto_prepend_file = "''${APP_EXTRA}/boot-''${CHIPS_PHP_UNSET_KEYS}-''${CHIPS_CLI_PHP_UNSET_KEYS}.php"
              '';
            };
          };
        };

        haproxyPemTestEval = evalFull {
          dir.project = "/tmp/chips-haproxy-pem-test";
          dir.data = "/tmp/chips-haproxy-pem-test/.chips";
          programs.lego = {
            enable = true;
            email = "ops@stack.test";
          };
          services.haproxy.enable = true;
        };

        haproxyNoLegoTestEval = evalFull {
          dir.project = "/tmp/chips-haproxy-nolego-test";
          dir.data = "/tmp/chips-haproxy-nolego-test/.chips";
          programs.lego.enable = false;
          services.haproxy.enable = true;
        };

        haproxyNoHttpsTestEval = evalFull {
          dir.project = "/tmp/chips-haproxy-nohttps-test";
          dir.data = "/tmp/chips-haproxy-nohttps-test/.chips";
          services.haproxy = {
            enable = true;
            frontends.https.enable = false;
          };
        };

        legoFailHookEval = evalFull {
          dir.project = "/tmp/chips-lego-fail-hook";
          dir.data = "/tmp/chips-lego-fail-hook/.chips";
          programs.lego = {
            enable = true;
            email = "ops@stack.test";
            domains = ["example.test"];
            runHooks = ''
              false
              touch /tmp/chips-lego-fail-hook/.chips/should-not-run
              true
            '';
          };
        };

        fullStackPayload = assert fullHaproxyEval.config.project.profiles.bg == ["worker"];
        assert fullHaproxyEval.config.project.metaProfiles.worker == ["worker"];
        assert fullHaproxyEval.config.services.haproxy.virtualHosts ? worker;
        assert fullHaproxyEval.config.services.haproxy.virtualHosts ? mailpit;
        assert fullHaproxyEval.config.services.haproxy.virtualHosts ? "php-app-0";
        assert fullHaproxyEval.config.devShell.env.SHARED_FLAG == "1";
        assert fullHaproxyEval.config.devShell.env.WORKER_ENABLED == "1";
        assert fullHaproxyEval.config.devShell.env.MAIL_HOST == "127.0.0.42";
        assert fullHaproxyEval.config.devShell.env.REDIS_HOST == "127.0.0.42";
        assert fullHaproxyEval.config.devShell.env.MYSQL_HOST == "127.0.0.42";
        assert fullHaproxyEval.config.devShell.env.AWS_ENDPOINT_URL_S3 != "";
        assert fullHaproxyEval.config.devShell.env.VICTORIALOGS_URL != "";
        assert fullHaproxyEval.config.devShell.env.DEPLOY_AUTH_METHOD == "none";
        assert fullHaproxyEval.config.devShell.env.CHIPS_SERVICES_CONFIG != "";
        assert fullTraefikEval.config.services.traefik.routers ? worker;
        assert fullTraefikEval.config.services.haproxy.virtualHosts == {};
        assert fullNoneEval.config.services.haproxy.virtualHosts == {};
        assert fullNoneEval.config.services.traefik.routers == {};
        assert nullProjectWorkspaceEval.config.dir.project == null;
        assert nullProjectWorkspaceEval.config.dir.data == ".chips";
        assert builtins.elem "/tmp/ws/.jj-workspaces" nullProjectWorkspaceEval.config.devShell.allowedProjectDirectories;
        assert builtins.elem "/tmp/ws/services/api/.jj-workspaces" nullProjectWorkspaceEval.config.devShell.allowedProjectDirectories;
        assert profiledAutostartEval.config.programs.supervisord.programs.profiledAuto.autostart == true;
        assert profiledAutostartEval.config.programs.supervisord.programs.extworker.autostart == false;
        assert phpSharedOverrideEval.config.devShell.env.SHARED_KEY == "from-program";
        assert phpSharedOverrideEval.config.devShell.env.KEEP_KEY == "keep";
        assert phpSingleQuotePrependEval.config.services.phpfpm.pools."app-default".inheritEnv == [];
        assert phpRuntimeStackEval.config.services.phpfpm.pools."app-default".inheritEnv == ["APP_EXTRA"];
        assert !negManagedProfileNoCmd.success;
        assert !negManagedUnknownPort.success;
        assert !negLegoStoreEnvFile.success;
        assert !negFullPortCollision.success;
        assert !negFullWarning.success;
        assert !negPhpSslPortCollision.success;
        assert builtins.all (p: !p.success) negReservedPhpProbes; {
          repoDevShellDrv = builtins.unsafeDiscardStringContext self.devShells.${system}.default.drvPath;
          fullHaproxyDrv = builtins.unsafeDiscardStringContext fullHaproxyEval.config.devShell.output.drvPath;
          fullTraefikDrv = builtins.unsafeDiscardStringContext fullTraefikEval.config.devShell.output.drvPath;
          fullNoneDrv = builtins.unsafeDiscardStringContext fullNoneEval.config.devShell.output.drvPath;
          nullProjectDrv = builtins.unsafeDiscardStringContext nullProjectWorkspaceEval.config.devShell.output.drvPath;
          profiledAutostartDrv = builtins.unsafeDiscardStringContext profiledAutostartEval.config.devShell.output.drvPath;
          supervisordRuntimeDrv = builtins.unsafeDiscardStringContext supervisordRuntimeEval.config.devShell.output.drvPath;
          phpSharedOverrideDrv = builtins.unsafeDiscardStringContext phpSharedOverrideEval.config.devShell.output.drvPath;
          phpInstanceCollisionDrv = builtins.unsafeDiscardStringContext phpInstanceCollisionEval.config.devShell.output.drvPath;
          phpRuntimeOverrideDrv = builtins.unsafeDiscardStringContext phpRuntimeOverrideEval.config.devShell.output.drvPath;
          fullWarningDrv = builtins.unsafeDiscardStringContext (evalFull {warnings = ["full-stack-warning"];}).config.devShell.output.drvPath;
        };

        # Runtime tests for Track 1 devShell.hooks, escaping, bare shell, and init-dev-shell
        bareRuntimeShell = (evalTrack1 {}).config.devShell.output;
        fullRuntimeShell =
          (evalTrack1 {
            devShell = {
              env = {
                PLAIN = "value";
                SPACED = "hello world";
                QUERY = "github:org/repo?ref=main&dir=sub";
                QUOTED = "it's $NOT_EXPANDED";
              };
              pathAdditions = ["/opt/custom bin" "rel/bin dir"];
              hooks = {
                d1 = {
                  phase = "dirs";
                  script = ''
                    printf 'dirs:d1\n' >> "$CHIPS_TRACE_FILE"
                  '';
                };
                s1 = {
                  phase = "secrets";
                  script = ''
                    printf 'secrets:s1\n' >> "$CHIPS_TRACE_FILE"
                  '';
                };
                f2 = {
                  phase = "files";
                  after = ["f1"];
                  script = ''
                    printf 'files:f2\n' >> "$CHIPS_TRACE_FILE"
                  '';
                };
                f1 = {
                  phase = "files";
                  script = ''
                    printf 'files:f1\n' >> "$CHIPS_TRACE_FILE"
                  '';
                };
                setup_always = {
                  phase = "setup";
                  when = "always";
                  script = ''
                    printf 'setup:always\n' >> "$CHIPS_TRACE_FILE"
                    INTERNAL_NON_ACTIVATE="should_not_leak"
                    export EXPORTED_NON_ACTIVATE="should_not_leak"
                  '';
                };
                setup_watch = {
                  phase = "setup";
                  when = {
                    watchFiles = [
                      "watched.env"
                      "missing-initially.env"
                    ];
                  };
                  script = ''
                    printf 'setup:watch\n' >> "$CHIPS_TRACE_FILE"
                  '';
                };
                setup_warn_fail = {
                  phase = "setup";
                  when = {
                    watchFiles = ["warn-trigger.txt"];
                  };
                  onError = "warn";
                  script = ''
                    printf 'setup:warn_attempt\n' >> "$CHIPS_TRACE_FILE"
                    if [ -f "$CHIPS_TEST_DIR/fail-warn-hook" ]; then
                      false
                    fi
                  '';
                };
                act1 = {
                  phase = "activate";
                  when = "always";
                  script = ''
                    export ACTIVATE_EXPORTED="from-activate"
                  '';
                };
              };
            };
          }).config.devShell.output;

        failRuntimeShell =
          (evalTrack1 {
            devShell.hooks.boom = {
              phase = "setup";
              onError = "fail";
              script = ''
                false
              '';
            };
          }).config.devShell.output;

        allowedProjectShell =
          (evalTrack1 {
            devShell = {
              requireProjectDirectory = true;
              allowedProjectDirectories = ["/private" "/tmp" "/build" "/nix/var/nix/builds"];
            };
          }).config.devShell.output;

        rejectedProjectShell =
          (evalTrack1 {
            devShell = {
              requireProjectDirectory = true;
              allowedProjectDirectories = ["/nonexistent-chips-dir"];
            };
          }).config.devShell.output;

        projProbeHookFile = pkgs.writeText "proj-probe-hook.sh" (
          (evalTrack1 {
            dir.project = "proj-probe";
            devShell = {
              requireProjectDirectory = false;
              hooks.probe = {
                phase = "setup";
                script = "true";
              };
            };
          }).config.devShell.output.shellHook
        );

        bareHookFile = pkgs.writeText "bare-hook.sh" bareRuntimeShell.shellHook;
        fullHookFile = pkgs.writeText "full-hook.sh" fullRuntimeShell.shellHook;
        failHookFile = pkgs.writeText "fail-hook.sh" failRuntimeShell.shellHook;
        allowedHookFile = pkgs.writeText "allowed-hook.sh" allowedProjectShell.shellHook;
        rejectedHookFile = pkgs.writeText "rejected-hook.sh" rejectedProjectShell.shellHook;

        typecheckLintSrc = pkgs.lib.fileset.toSource {
          root = ./.;
          fileset = pkgs.lib.fileset.unions [
            ./biome.json
            ./deploy
            (pkgs.lib.fileset.difference ./docs (
              pkgs.lib.fileset.unions [
                (pkgs.lib.fileset.maybeMissing ./docs/node_modules)
                (pkgs.lib.fileset.maybeMissing ./docs/dist)
                (pkgs.lib.fileset.maybeMissing ./docs/public/data)
              ]
            ))
            ./tests/deploy.test.ts
            ./tests/taskfile.test.mjs
          ];
        };

        docsParitySrc = pkgs.lib.fileset.toSource {
          root = ./docs;
          fileset = pkgs.lib.fileset.unions [
            ./docs/package.json
            ./docs/package-lock.json
            ./docs/bun.lock
          ];
        };

        docsDataPkg = self.packages.${system}.docs-data;
        docsSitePkg = self.packages.${system}.docs;
        supervisordDebug = pkgs.lib.findFirst (p: (p.name or "") == "supervisord-debug") null fullHaproxyEval.config.devShell.contents;
        supervisordRuntimeDebug = pkgs.lib.findFirst (p: (p.name or "") == "supervisord-debug") null supervisordRuntimeEval.config.devShell.contents;
        phpSharedEnvOut = phpSharedOverrideEval.config.programs.php.env;
        phpRuntimeEnvOut = phpRuntimeOverrideEval.config.programs.php.env;
        phpRuntimeHookFile = pkgs.writeText "php-runtime-hook.sh" phpRuntimeOverrideEval.config.devShell.output.shellHook;
        phpRuntimeXdebugBin = pkgs.lib.findFirst (p: (p.name or "") == "php-xdebug") null phpRuntimeOverrideEval.config.devShell.contents;
        phpInstanceFpmCmd = phpInstanceCollisionEval.config.programs.supervisord.programs.phpfpm-app-default.command;
        phpSingleQuoteCliOut = phpSingleQuotePrependEval.config.programs.php.env;
        phpSingleQuoteFpmCmd = phpSingleQuotePrependEval.config.programs.supervisord.programs.phpfpm-app-default.command;
        phpStackFpmWrapper = phpRuntimeStackEval.config.programs.supervisord.programs.phpfpm-app-default.command;
        phpStackFpmPkg = phpRuntimeStackEval.config.services.phpfpm.pools."app-default".phpPackage;
        phpStackPcovBin = pkgs.lib.findFirst (p: (p.name or "") == "php-pcov-app") null phpRuntimeStackEval.config.devShell.contents;
        phpStackExcimerBin = pkgs.lib.findFirst (p: (p.name or "") == "php-excimer-app") null phpRuntimeStackEval.config.devShell.contents;
        buildHaproxyPemBin = pkgs.lib.findFirst (p: (p.name or "") == "build-haproxy-pem") null haproxyPemTestEval.config.devShell.contents;
        haproxyExecBin = pkgs.lib.last (pkgs.lib.splitString " " haproxyPemTestEval.config.programs.supervisord.programs.haproxy.command);
        haproxyPkg = haproxyPemTestEval.config.services.haproxy.package;
        buildHaproxyNoLegoPemBin = pkgs.lib.findFirst (p: (p.name or "") == "build-haproxy-pem") null haproxyNoLegoTestEval.config.devShell.contents;
        haproxyNoLegoExecBin = pkgs.lib.last (pkgs.lib.splitString " " haproxyNoLegoTestEval.config.programs.supervisord.programs.haproxy.command);
        haproxyNoLegoPkg = haproxyNoLegoTestEval.config.services.haproxy.package;
        haproxyNoHttpsExecBin = pkgs.lib.last (pkgs.lib.splitString " " haproxyNoHttpsTestEval.config.programs.supervisord.programs.haproxy.command);
        haproxyNoHttpsPkg = haproxyNoHttpsTestEval.config.services.haproxy.package;
        legoFailHookBin = "${pkgs.lib.findFirst (p: (p.name or "") == "lego-ensure-certs") null legoFailHookEval.config.devShell.contents}/bin/lego-ensure-certs";
      in {
        checks.format =
          pkgs.runCommand "check-format" {
            nativeBuildInputs = [pkgs.alejandra];
          } ''
            alejandra --check ${nixFiles}
            touch "$out"
          '';

        checks.typecheck-lint =
          pkgs.runCommand "check-typecheck-lint" {
            nativeBuildInputs = [pkgs.typescript pkgs.biome];
          } ''
            set -euo pipefail
            work="$TMPDIR/work"
            cp -R ${typecheckLintSrc} "$work"
            chmod -R u+w "$work"
            ln -s ${docsSitePkg.nodeModules}/node_modules "$work/docs/node_modules"
            cd "$work"
            tsc --noEmit -p deploy/tsconfig.json
            tsc --noEmit -p docs/tsconfig.json
            biome check --vcs-enabled=false .
            touch "$out"
          '';

        checks.eval-matrix =
          pkgs.runCommand "check-eval-matrix" {
            buildInputs = [evalLibCheck];
          } ''
            if grep -rn "arcanum" ${./templates/default} ${./apps/init-dev-shell.nix}; then
              echo "Found unexpected hardcoded 'arcanum' reference" >&2
              exit 1
            fi
            ${supervisordDebug}/bin/supervisord-debug | grep -Fq 'PCT=100%'
            if ${supervisordDebug}/bin/supervisord-debug | grep -Fq 'PCT=100%%'; then
              echo "Unexpected %% escaping in supervisord.ini" >&2
              exit 1
            fi

            sup_ini="$TMPDIR/supervisord-runtime.ini"
            ${supervisordRuntimeDebug}/bin/supervisord-debug > "$sup_ini"
            if grep -Fq 'envFiles=' "$sup_ini"; then
              echo "Unexpected envFiles= directive in supervisord.ini" >&2
              exit 1
            fi
            consumer_cmd="$(${pkgs.gawk}/bin/awk '/^\[program:consumerSvc\]/{in_sec=1; next} /^\[/{in_sec=0} in_sec && /^command=/{sub(/^command=/, ""); print; exit}' "$sup_ini")"
            test -n "$consumer_cmd"
            grep -Fq '/tmp/consumer.env' "$consumer_cmd"
            set_e_line="$(grep -n -m1 -E 'set -([a-zA-Z]*e|o errexit)' "$consumer_cmd" | cut -d: -f1)"
            wait4x_line="$(grep -n -m1 'wait4x' "$consumer_cmd" | cut -d: -f1)"
            test -n "$set_e_line" && test -n "$wait4x_line" && test "$set_e_line" -lt "$wait4x_line"

            php_ini="${phpSharedEnvOut}/lib/php.ini"
            prepend_file="$(grep -m1 '^auto_prepend_file=' "$php_ini" | cut -d= -f2-)"
            test -f "$prepend_file"
            grep -Fq '/tmp/my app/bootstrap.php' "$prepend_file"
            grep -Fq 'chips-cli-php-shared-env.php' "$prepend_file"

            php_inst_cmd=${pkgs.lib.escapeShellArg phpInstanceFpmCmd}
            if printf '%s\n' "$php_inst_cmd" | grep -qE '(-c |--fpm-config)'; then
              echo "Unexpected -c or --fpm-config args on phpfpmEnvWrapper command: $php_inst_cmd" >&2
              exit 1
            fi
            fpm_conf="$(grep -oE '/nix/store/[A-Za-z0-9._+-]*phpfpm-app-default-base\.conf' "$php_inst_cmd" | head -n1)"
            grep -Fq 'clear_env = yes' "$fpm_conf"
            grep -Fq 'env[COLLIDE] = "instance"' "$php_inst_cmd"
            grep -Fq 'env[BOOL_TRUE] = yes' "$php_inst_cmd"
            grep -Fq 'env[BOOL_FALSE] = no' "$php_inst_cmd"
            grep -Fq 'env[INT_VAL] = 42' "$php_inst_cmd"

            # Single-quoted auto_prepend_file does not trigger preg_replace_callback expansion
            for sq_ini in \
              "${phpSingleQuoteCliOut}/lib/php.ini" \
              "$(printf '%s\n' ${pkgs.lib.escapeShellArg phpSingleQuoteFpmCmd} | sed -n 's/.* -c \([^ ]*\).*/\1/p')"; do
              sq_combined="$(grep -m1 '^auto_prepend_file=' "$sq_ini" | cut -d= -f2-)"
              grep -Fq ${pkgs.lib.escapeShellArg "\${APP_ROOT}/bootstrap.php"} "$sq_combined"
              if grep -Fq 'preg_replace_callback' "$sq_combined"; then
                echo "Unexpected preg_replace_callback for single-quoted auto_prepend_file" >&2
                exit 1
              fi
            done

            # CLI phpEnv precedence & booleans
            cat > "$TMPDIR/gpcs-check.php" <<'PHPEOF'
            <?php
            foreach (["COLLIDE" => "program", "ONLY_SHARED" => "shared"] as $k => $expected) {
              if (($_ENV[$k] ?? null) !== $expected || ($_SERVER[$k] ?? null) !== $expected || getenv($k) !== $expected) {
                fwrite(STDERR, "Mismatch for $k\n");
                exit(1);
              }
            }
            PHPEOF
            COLLIDE=program ${phpRuntimeEnvOut}/bin/php -d variables_order=GPCS "$TMPDIR/gpcs-check.php"
            grep -Eq "^export BOOL_TRUE='?yes'?$" ${phpRuntimeXdebugBin}/bin/php-xdebug
            grep -Eq "^export BOOL_FALSE='?no'?$" ${phpRuntimeXdebugBin}/bin/php-xdebug
            grep -Eq "^export INT_VAL='?42'?$" ${phpRuntimeXdebugBin}/bin/php-xdebug
            grep -Fq 'unset FLAG_PHPENV_EMPTY' ${phpRuntimeXdebugBin}/bin/php-xdebug

            printf '%s\n' ${pkgs.lib.escapeShellArg (builtins.toJSON {
              track1 = matrixPayload;
              fullStack = fullStackPayload;
            })} > "$out"
          '';

        checks.shell-runtime =
          pkgs.runCommand "check-shell-runtime" {
            nativeBuildInputs = [pkgs.bash pkgs.coreutils pkgs.bun];
          } ''
            set -euo pipefail

            # 1. Bare shell must NOT create .chips/ and must NOT leak errexit/nounset/pipefail or __chips_*
            bare_dir="$TMPDIR/bare"
            mkdir -p "$bare_dir"
            ${pkgs.bash}/bin/bash -c '
              set +euo pipefail
              cd "$1"
              source "$2"
              case "$-" in
                *e*|*u*) echo "errexit/nounset leaked: $-" >&2; exit 1 ;;
              esac
              if set -o | grep -q "pipefail[[:space:]]*on"; then
                echo "pipefail leaked" >&2
                exit 1
              fi
              if [ -n "$(compgen -v __chips_ || true)" ] || [ -n "$(compgen -A function __chips_ || true)" ]; then
                echo "__chips_ leaked in bare shell" >&2
                exit 1
              fi
              if [ -e "$1/.chips" ]; then
                echo ".chips created in bare shell" >&2
                exit 1
              fi
            ' _ "$bare_dir" "${bareHookFile}"

            # 2. Full runtime shell: env escaping, pathAdditions, topological phase order, per-hook when, onError=warn no-stamp
            test_dir="$TMPDIR/full"
            mkdir -p "$test_dir"
            ${pkgs.bash}/bin/bash -s -- "$test_dir" "${fullHookFile}" << 'TESTEOF'
              set -euo pipefail
              work="$1"
              hook_file="$2"
              export CHIPS_TEST_DIR="$work"
              export CHIPS_TRACE_FILE="$work/trace.log"
              printf "initial\n" > "$work/watched.env"
              printf "trigger\n" > "$work/warn-trigger.txt"
              touch "$work/fail-warn-hook"
              profile_rc="$work/gen1.rc"
              touch "$profile_rc"
              export profile_rc

              set +euo pipefail
              cd "$work"
              source "$hook_file"
              set -euo pipefail

              if [ -n "$(compgen -v __chips_ || true)" ] || [ -n "$(compgen -A function __chips_ || true)" ]; then
                echo "__chips_ leaked in full shell" >&2
                exit 1
              fi
              if [ -n "''${INTERNAL_NON_ACTIVATE:-}" ] || [ -n "''${EXPORTED_NON_ACTIVATE:-}" ]; then
                echo "non-activate hook env leaked into outer shell" >&2
                exit 1
              fi
              [ "$ACTIVATE_EXPORTED" = "from-activate" ]
              [ "$PLAIN" = "value" ]
              [ "$SPACED" = "hello world" ]
              [ "$QUERY" = "github:org/repo?ref=main&dir=sub" ]
              [ "$QUOTED" = "it's \$NOT_EXPANDED" ]
              case ":$PATH:" in
                *":/opt/custom bin:"*) ;;
                *) echo "missing abs pathAddition in PATH: $PATH" >&2; exit 1 ;;
              esac
              case ":$PATH:" in
                *":$work/rel/bin dir:"*) ;;
                *) echo "missing rel pathAddition in PATH: $PATH" >&2; exit 1 ;;
              esac

              expected_run1=$(printf '%s\n' dirs:d1 secrets:s1 files:f1 files:f2 setup:always setup:warn_attempt setup:watch)
              [ "$(cat "$CHIPS_TRACE_FILE")" = "$expected_run1" ]
              [ ! -e "$work/.chips/.dev-shell.watch.setup_warn_fail" ]
              [ -f "$work/.chips/.dev-shell.watch.setup_watch" ]

              rm -f "$work/fail-warn-hook"
              : > "$CHIPS_TRACE_FILE"
              set +euo pipefail
              source "$hook_file"
              set -euo pipefail
              [ "$(cat "$CHIPS_TRACE_FILE")" = "$(printf '%s\n' setup:always setup:warn_attempt)" ]
              [ -f "$work/.chips/.dev-shell.watch.setup_warn_fail" ]

              printf "modified\n" > "$work/watched.env"
              : > "$CHIPS_TRACE_FILE"
              set +euo pipefail
              source "$hook_file"
              set -euo pipefail
              [ "$(cat "$CHIPS_TRACE_FILE")" = "$(printf '%s\n' setup:always setup:watch)" ]

              printf "now-present\n" > "$work/missing-initially.env"
              : > "$CHIPS_TRACE_FILE"
              set +euo pipefail
              source "$hook_file"
              set -euo pipefail
              [ "$(cat "$CHIPS_TRACE_FILE")" = "$(printf '%s\n' setup:always setup:watch)" ]

              sleep 1
              profile_rc="$work/gen2.rc"
              touch "$profile_rc"
              export profile_rc
              : > "$CHIPS_TRACE_FILE"
              set +euo pipefail
              source "$hook_file"
              set -euo pipefail
              [ "$(cat "$CHIPS_TRACE_FILE")" = "$expected_run1" ]
            TESTEOF

            # 3. onError = "fail", requireProjectDirectory, and dir.project dangling-symlink / regular-file guard
            if ${pkgs.bash}/bin/bash -c 'cd "$1" && source "$2"' _ "$TMPDIR/bare" "${failHookFile}" 2>/dev/null; then
              echo "onError=fail did not fail" >&2
              exit 1
            fi
            mkdir -p "$TMPDIR/proj-check"
            ${pkgs.bash}/bin/bash -c 'cd "$1" && source "$2"' _ "$TMPDIR/proj-check" "${allowedHookFile}"
            if ${pkgs.bash}/bin/bash -c 'cd "$1" && source "$2"' _ "$TMPDIR/proj-check" "${rejectedHookFile}" 2>/dev/null; then
              echo "requireProjectDirectory allowed outside dir" >&2
              exit 1
            fi
            proj_probe_work="$TMPDIR/proj-probe-work"
            proj_probe_absent="$TMPDIR/proj-probe-absent"
            mkdir -p "$proj_probe_work"
            ln -s "$proj_probe_absent" "$proj_probe_work/proj-probe"
            if ${pkgs.bash}/bin/bash -c 'cd "$1" && source "$2"' _ "$proj_probe_work" "${projProbeHookFile}" 2>/dev/null; then
              echo "dev-shell-setup allowed dangling symlink dir.project" >&2
              exit 1
            fi
            [ ! -e "$proj_probe_absent" ]
            rm -f "$proj_probe_work/proj-probe"
            touch "$proj_probe_work/proj-probe"
            if ${pkgs.bash}/bin/bash -c 'cd "$1" && source "$2"' _ "$proj_probe_work" "${projProbeHookFile}" 2>/dev/null; then
              echo "dev-shell-setup allowed regular file dir.project" >&2
              exit 1
            fi
            rm -f "$proj_probe_work/proj-probe"
            ${pkgs.bash}/bin/bash -c 'cd "$1" && source "$2"' _ "$proj_probe_work" "${projProbeHookFile}"
            [ -d "$proj_probe_work/proj-probe/.chips" ]

            # 4. init-dev-shell offline & input validation
            init_repo="$TMPDIR/init-repo"
            fake_home="$TMPDIR/fake-home"
            mkdir -p "$init_repo/.jj" "$fake_home"
            (
              cd "$init_repo"
              HOME="$fake_home" ${self.apps.${system}.init-dev-shell.program} alice
            )
            [ -f "$init_repo/nix/devShells/alice/default.nix" ]
            grep -Fq "dir.project = \"$init_repo\";" "$init_repo/nix/devShells/alice/default.nix"
            if (cd "$init_repo" && HOME="$fake_home" ${self.apps.${system}.init-dev-shell.program} "../evil" 2>/dev/null); then
              echo "init-dev-shell accepted invalid GitHub username" >&2
              exit 1
            fi
            multiline_user="$(printf 'alice\n/../../../outside')"
            if (cd "$init_repo" && HOME="$fake_home" ${self.apps.${system}.init-dev-shell.program} "$multiline_user" 2>/dev/null); then
              echo "init-dev-shell accepted multiline GitHub username" >&2
              exit 1
            fi
            [ ! -e "$TMPDIR/outside/default.nix" ]

            # 5. haproxy PEM sync (lego.enable = true / false, frontends.https.enable = false, FIFO/symlink rejection)
            pem_work="$TMPDIR/haproxy-pem-work"
            mkdir -p "$pem_work/.chips/lego/pem" "$pem_work/.chips/haproxy-certs"
            printf 'MERGED\n' > "$pem_work/.chips/lego.pem"
            printf 'GOOD\n' > "$pem_work/.chips/lego/pem/good.pem"
            printf 'DASH\n' > "$pem_work/.chips/lego/pem/-bad.pem"
            printf 'keep-me\n' > "$pem_work/.chips/haproxy-certs/sentinel.txt"
            printf 'STALE\n' > "$pem_work/.chips/haproxy-certs/stale.pem"
            patched_pem_bin="$TMPDIR/build-haproxy-pem-test"
            ${pkgs.gnused}/bin/sed "s|/tmp/chips-haproxy-pem-test|$pem_work|g" ${buildHaproxyPemBin}/bin/build-haproxy-pem > "$patched_pem_bin"
            chmod +x "$patched_pem_bin"
            validate_pem_store_bin="$(grep -oE '/nix/store/[A-Za-z0-9._+-]*validate-haproxy-pem/bin/validate-haproxy-pem' ${pkgs.lib.escapeShellArg haproxyExecBin} | head -n1)"
            patched_validate_pem="$TMPDIR/validate-haproxy-pem-test"
            ${pkgs.gnused}/bin/sed "s|/tmp/chips-haproxy-pem-test|$pem_work|g" "$validate_pem_store_bin" > "$patched_validate_pem"
            chmod +x "$patched_validate_pem"
            "$patched_pem_bin"
            test "$(cat "$pem_work/.chips/haproxy-certs/good.pem")" = "GOOD"
            test "$(cat "$pem_work/.chips/haproxy-certs/-bad.pem")" = "DASH"
            test ! -e "$pem_work/.chips/haproxy-certs/stale.pem"
            test "$(cat "$pem_work/.chips/haproxy-certs/sentinel.txt")" = "keep-me"
            "$patched_validate_pem"

            mkfifo "$pem_work/.chips/haproxy-certs/fifo.pem"
            if "$patched_pem_bin" 2>/dev/null || "$patched_validate_pem" 2>/dev/null; then
              echo "haproxy accepted FIFO in haproxy-certs/" >&2
              exit 1
            fi
            rm -f "$pem_work/.chips/haproxy-certs/fifo.pem"

            pem_outside="$TMPDIR/haproxy-pem-outside"
            mkdir -p "$pem_outside"
            printf 'OUTSIDE\n' > "$pem_outside/secret.pem"
            ln -s "$pem_outside/secret.pem" "$pem_work/.chips/haproxy-certs/link.pem"
            if "$patched_pem_bin" 2>/dev/null || "$patched_validate_pem" 2>/dev/null; then
              echo "haproxy accepted symlink in haproxy-certs/" >&2
              exit 1
            fi
            rm -f "$pem_work/.chips/haproxy-certs/link.pem"

            haproxy_stub_sbin="$TMPDIR/haproxy-stub-sbin"
            haproxy_stub_marker="$TMPDIR/haproxy-stub-invoked"
            mkdir -p "$haproxy_stub_sbin"
            cat > "$haproxy_stub_sbin/haproxy" <<EOF
            #!${pkgs.bash}/bin/bash
            touch "$haproxy_stub_marker"
            exit 0
            EOF
            chmod +x "$haproxy_stub_sbin/haproxy"
            ln -s "$pem_outside/secret.pem" "$pem_work/.chips/haproxy-certs/link.pem"
            patched_haproxy_exec="$TMPDIR/haproxy-exec-test"
            ${pkgs.gnused}/bin/sed \
              -e "s|${buildHaproxyPemBin}/bin/build-haproxy-pem|$patched_pem_bin|g" \
              -e "s|$validate_pem_store_bin|$patched_validate_pem|g" \
              -e "s|${haproxyPkg}/sbin/haproxy|$haproxy_stub_sbin/haproxy|g" \
              ${pkgs.lib.escapeShellArg haproxyExecBin} > "$patched_haproxy_exec"
            chmod +x "$patched_haproxy_exec"
            if "$patched_haproxy_exec" 2>/dev/null; then
              echo "haproxy-exec succeeded despite failing build-haproxy-pem" >&2
              exit 1
            fi
            test ! -e "$haproxy_stub_marker"

            # lego.enable = false ignores existing/empty haproxy-certs/extra.pem
            nolego_work="$TMPDIR/haproxy-nolego-work"
            mkdir -p "$nolego_work/.chips/haproxy-certs"
            : > "$nolego_work/.chips/haproxy-certs/extra.pem"
            validate_nolego_store_bin="$(grep -oE '/nix/store/[A-Za-z0-9._+-]*validate-haproxy-pem/bin/validate-haproxy-pem' ${pkgs.lib.escapeShellArg haproxyNoLegoExecBin} | head -n1)"
            patched_nolego_build="$TMPDIR/build-haproxy-pem-nolego-test"
            patched_nolego_validate="$TMPDIR/validate-haproxy-pem-nolego-test"
            ${pkgs.gnused}/bin/sed "s|/tmp/chips-haproxy-nolego-test|$nolego_work|g" ${buildHaproxyNoLegoPemBin}/bin/build-haproxy-pem > "$patched_nolego_build"
            ${pkgs.gnused}/bin/sed "s|/tmp/chips-haproxy-nolego-test|$nolego_work|g" "$validate_nolego_store_bin" > "$patched_nolego_validate"
            chmod +x "$patched_nolego_build" "$patched_nolego_validate"
            patched_nolego_exec="$TMPDIR/haproxy-exec-nolego-test"
            ${pkgs.gnused}/bin/sed \
              -e "s|${buildHaproxyNoLegoPemBin}/bin/build-haproxy-pem|$patched_nolego_build|g" \
              -e "s|$validate_nolego_store_bin|$patched_nolego_validate|g" \
              -e "s|${haproxyNoLegoPkg}/sbin/haproxy|$haproxy_stub_sbin/haproxy|g" \
              ${pkgs.lib.escapeShellArg haproxyNoLegoExecBin} > "$patched_nolego_exec"
            chmod +x "$patched_nolego_exec"
            "$patched_nolego_exec"
            test -s "$nolego_work/.chips/haproxy.pem"
            test -f "$haproxy_stub_marker"
            test -f "$nolego_work/.chips/haproxy-certs/extra.pem" && test ! -s "$nolego_work/.chips/haproxy-certs/extra.pem"

            # frontends.https.enable = false syntax & stub haproxy -W -f <cfg>
            ${pkgs.bash}/bin/bash -n ${pkgs.lib.escapeShellArg haproxyNoHttpsExecBin}
            nohttps_stub_sbin="$TMPDIR/haproxy-nohttps-stub-sbin"
            nohttps_stub_marker="$TMPDIR/haproxy-nohttps-stub-invoked"
            mkdir -p "$nohttps_stub_sbin"
            cat > "$nohttps_stub_sbin/haproxy" <<EOF
            #!${pkgs.bash}/bin/bash
            set -eu
            [ "\$1" = "-W" ]
            [ "\$2" = "-f" ]
            [ -s "\$3" ]
            touch "$nohttps_stub_marker"
            exit 0
            EOF
            chmod +x "$nohttps_stub_sbin/haproxy"
            patched_nohttps_exec="$TMPDIR/haproxy-exec-nohttps-test"
            ${pkgs.gnused}/bin/sed "s|${haproxyNoHttpsPkg}/sbin/haproxy|$nohttps_stub_sbin/haproxy|g" ${pkgs.lib.escapeShellArg haproxyNoHttpsExecBin} > "$patched_nohttps_exec"
            chmod +x "$patched_nohttps_exec"
            "$patched_nohttps_exec"
            test -f "$nohttps_stub_marker"

            # 6. lego-ensure-certs failing runHooks propagation
            lego_fail_work="$TMPDIR/lego-fail-hook-work"
            mkdir -p "$lego_fail_work/.chips/lego/per-domain/certificates"
            ${pkgs.openssl}/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 90 \
              -subj "/CN=example.test" -addext "subjectAltName=DNS:example.test" \
              -keyout "$lego_fail_work/.chips/lego/per-domain/certificates/example.test.key" \
              -out "$lego_fail_work/.chips/lego/per-domain/certificates/example.test.crt" 2>/dev/null
            patched_lego_fail="$TMPDIR/lego-ensure-fail-hook"
            ${pkgs.gnused}/bin/sed "s|/tmp/chips-lego-fail-hook|$lego_fail_work|g" ${pkgs.lib.escapeShellArg legoFailHookBin} > "$patched_lego_fail"
            chmod +x "$patched_lego_fail"
            if "$patched_lego_fail" >/dev/null 2>&1; then
              echo "lego-ensure-certs succeeded despite failing runHooks" >&2
              exit 1
            fi
            test ! -e "$lego_fail_work/.chips/should-not-run"

            # 7. supervisord-wrap relative ./app.env over $PATH decoy & failing envFiles abort
            sup_rt_ini="$TMPDIR/sup-runtime.ini"
            ${supervisordRuntimeDebug}/bin/supervisord-debug > "$sup_rt_ini"
            hijack_wrapper="$(${pkgs.gawk}/bin/awk '/^\[program:hijackTest\]/{in_sec=1; next} /^\[/{in_sec=0} in_sec && /^command=/{sub(/^command=/, ""); print; exit}' "$sup_rt_ini")"
            hijack_work="$TMPDIR/sup-hijack-work"
            hijack_path_dir="$TMPDIR/sup-hijack-path"
            mkdir -p "$hijack_work" "$hijack_path_dir"
            printf 'HIJACK_TEST=from_path_decoy\n' > "$hijack_path_dir/app.env"
            printf 'HIJACK_TEST=from_cwd\n' > "$hijack_work/app.env"
            (cd "$hijack_work" && PATH="$hijack_path_dir:$PATH" HIJACK_OUT="$hijack_work/result.txt" "$hijack_wrapper")
            test "$(cat "$hijack_work/result.txt")" = "from_cwd"

            fail_env_wrapper="$(${pkgs.gawk}/bin/awk '/^\[program:failingEnvSvc\]/{in_sec=1; next} /^\[/{in_sec=0} in_sec && /^command=/{sub(/^command=/, ""); print; exit}' "$sup_rt_ini")"
            fail_env_work="$TMPDIR/sup-fail-env-work"
            mkdir -p "$fail_env_work"
            printf 'return 1\n' > "$fail_env_work/failing.env"
            if (cd "$fail_env_work" && FAILING_ENV_MARKER="$fail_env_work/ran" "$fail_env_wrapper" 2>/dev/null); then
              echo "supervisord wrapper ran command despite failing envFile" >&2
              exit 1
            fi
            test ! -e "$fail_env_work/ran"

            # 8. devShell + PHP CLI/FPM env precedence, unset tracking, sharedEnv.PATH cleanup, and literal reserved placeholders
            php_shell_work="$TMPDIR/php-runtime-shell-work"
            mkdir -p "$php_shell_work"
            cat > "$TMPDIR/php-shell-unset-check.php" <<'PHPEOF'
            <?php
            if (getenv('FLAG_PHPENV_EMPTY') !== false || isset($_ENV['FLAG_PHPENV_EMPTY']) || isset($_SERVER['FLAG_PHPENV_EMPTY'])) {
              fwrite(STDERR, "FLAG_PHPENV_EMPTY leaked via devShell\n");
              exit(1);
            }
            if (($_ENV['COLLIDE'] ?? null) !== 'program' || getenv('COLLIDE') !== 'program' || getenv('ONLY_SHARED') !== 'shared') {
              fwrite(STDERR, "Expected COLLIDE=program and ONLY_SHARED=shared\n");
              exit(1);
            }
            PHPEOF
            FLAG_PHPENV_EMPTY=inherited ${pkgs.bash}/bin/bash -c '
              cd "$1" && source "$2"
              [ -z "''${FLAG_PHPENV_EMPTY+x}" ]
              "$3/bin/php" -d variables_order=GPCS "$4"
            ' _ "$php_shell_work" "${phpRuntimeHookFile}" "${phpRuntimeEnvOut}" "$TMPDIR/php-shell-unset-check.php"
            FLAG_PHPENV_EMPTY=inherited ${phpRuntimeXdebugBin}/bin/php-xdebug -d xdebug.mode=off -d variables_order=GPCS "$TMPDIR/php-shell-unset-check.php"

            stk_work="$TMPDIR/php-stack"
            stk_boot_dir="$TMPDIR/php-stack-boot"
            stk_tmp="$TMPDIR/php-stack-tmp"
            mkdir -p "$stk_work/.chips/run/php/app" "$stk_boot_dir" "$stk_tmp"
            stk_boot_file="$stk_boot_dir/"${pkgs.lib.escapeShellArg "boot-\${CHIPS_PHP_UNSET_KEYS}-\${CHIPS_CLI_PHP_UNSET_KEYS}.php"}
            cat > "$stk_boot_file" <<'PHPEOF'
            <?php
            define('CHIPS_RESREF_BOOTED', 'yes');
            $__chips_path = 'kept';
            $__chips_prepend = 'kept2';
            PHPEOF
            cat > "$stk_work/runtime.env" <<'ENVEOF'
            echo "diag-msg"
            FROM_ENV_FILE=loaded_ok
            COLLIDE=from_env_file
            SHARED_ONLY=overridden_by_env_file
            FLAG_ENV_EMPTY=
            CLI_ORDER=from_env_file
            __chips_feature=enabled
            __chips_empty=
            ENVEOF
            cat > "$TMPDIR/stk-check.php" <<'PHPEOF'
            <?php
            if (php_sapi_name() !== 'cli') {
              header('Content-Type: text/plain');
            }
            if (!defined('CHIPS_RESREF_BOOTED') || CHIPS_RESREF_BOOTED !== 'yes') {
              echo "FAIL:boot\n";
              exit(1);
            }
            if (($__chips_path ?? null) !== 'kept' || ($__chips_prepend ?? null) !== 'kept2') {
              echo "FAIL:prepend_globals\n";
              exit(1);
            }
            foreach (['FROM_ENV_FILE' => 'loaded_ok', 'COLLIDE' => 'from_phpEnv', 'SHARED_ONLY' => 'overridden_by_env_file', '__chips_feature' => 'enabled'] as $ek => $ev) {
              if (getenv($ek) !== $ev || ($_SERVER[$ek] ?? null) !== $ev) {
                echo "FAIL:$ek=" . var_export(getenv($ek), true) . "\n";
                exit(1);
              }
            }
            foreach (['INHERITED_SECRET', 'FLAG_ENV_EMPTY', 'FLAG_PHPENV_EMPTY', 'SHARED_EMPTY', '__chips_empty'] as $uk) {
              if (getenv($uk, true) !== false || getenv($uk) !== false || array_key_exists($uk, $_ENV) || array_key_exists($uk, $_SERVER)) {
                echo "FAIL:leaked_$uk\n";
                exit(1);
              }
            }
            echo "PASS_STACK\n";
            PHPEOF

            # Live phpfpm FastCGI verification
            stk_base_cfg_store="$(grep -oE '/nix/store/[A-Za-z0-9._+-]*phpfpm-app-default-base\.conf' ${pkgs.lib.escapeShellArg phpStackFpmWrapper} | head -n1)"
            stk_base_cfg_patched="$TMPDIR/stk-base.conf"
            ${pkgs.gnused}/bin/sed "s|/tmp/chips-php-runtime-stack|$stk_work|g" "$stk_base_cfg_store" > "$stk_base_cfg_patched"
            patched_stk_fpm="$TMPDIR/stk-fpm-wrapper"
            ${pkgs.gnused}/bin/sed \
              -e "s|/tmp/chips-php-runtime-stack|$stk_work|g" \
              -e "s|$stk_base_cfg_store|$stk_base_cfg_patched|g" \
              ${pkgs.lib.escapeShellArg phpStackFpmWrapper} > "$patched_stk_fpm"
            chmod +x "$patched_stk_fpm"
            stk_fpm_log="$TMPDIR/stk-fpm.log"
            INHERITED_SECRET=must_not_leak SHARED_EMPTY=dirty FLAG_ENV_EMPTY=dirty __chips_empty=dirty APP_EXTRA="$stk_boot_dir" CHIPS_PHP_UNSET_KEYS=SHARED_ONLY CHIPS_CLI_PHP_UNSET_KEYS=SHARED_ONLY "$patched_stk_fpm" >"$stk_fpm_log" 2>&1 &
            stk_fpm_pid=$!
            stk_sock="$stk_work/.chips/run/php/app/default.sock"
            stk_ready=0
            for _ in $(seq 1 50); do
              if [ -S "$stk_sock" ]; then
                stk_ready=1
                break
              fi
              sleep 0.1
            done
            if [ "$stk_ready" -ne 1 ]; then
              kill "$stk_fpm_pid" 2>/dev/null || true
              wait "$stk_fpm_pid" 2>/dev/null || true
              cat "$stk_fpm_log" >&2
              exit 1
            fi
            stk_rc=0
            bun -e '
              import net from "node:net";
              const [sockPath, scriptPath] = process.argv.slice(1);
              function encodePair(k, v) {
                const kb = Buffer.from(k), vb = Buffer.from(v);
                const lb = (n) => n < 128 ? Buffer.from([n]) : (() => { const b = Buffer.alloc(4); b.writeUInt32BE((n | 0x80000000) >>> 0, 0); return b; })();
                return Buffer.concat([lb(kb.length), lb(vb.length), kb, vb]);
              }
              function frame(type, reqId, content) {
                const padLen = (8 - (content.length % 8)) % 8;
                const hdr = Buffer.alloc(8);
                hdr[0] = 1; hdr[1] = type; hdr.writeUInt16BE(reqId, 2); hdr.writeUInt16BE(content.length, 4); hdr[6] = padLen;
                return Buffer.concat([hdr, content, Buffer.alloc(padLen)]);
              }
              const payload = Buffer.concat([
                frame(1, 1, Buffer.from([0, 1, 0, 0, 0, 0, 0, 0])),
                frame(4, 1, Buffer.concat([encodePair("SCRIPT_FILENAME", scriptPath), encodePair("REQUEST_METHOD", "GET"), encodePair("GATEWAY_INTERFACE", "CGI/1.1")])),
                frame(4, 1, Buffer.alloc(0)),
                frame(5, 1, Buffer.alloc(0)),
              ]);
              const sock = net.createConnection(sockPath);
              const chunks = [];
              sock.on("connect", () => sock.write(payload));
              sock.on("data", (d) => chunks.push(d));
              sock.on("error", (e) => { console.error(e); process.exit(1); });
              sock.on("end", () => {
                const raw = Buffer.concat(chunks);
                let off = 0, out = "", err = "";
                while (off + 8 <= raw.length) {
                  const type = raw[off + 1], len = raw.readUInt16BE(off + 4), pad = raw[off + 6];
                  const body = raw.subarray(off + 8, off + 8 + len).toString("utf8");
                  if (type === 6) out += body; else if (type === 7) err += body;
                  off += 8 + len + pad;
                }
                if (!out.includes("PASS_STACK")) { console.error("FastCGI stack check failed:", out, err); process.exit(1); }
              });
            ' "$stk_sock" "$TMPDIR/stk-check.php" || stk_rc=$?
            kill "$stk_fpm_pid" 2>/dev/null || true
            wait "$stk_fpm_pid" 2>/dev/null || true
            if [ "$stk_rc" -ne 0 ]; then
              cat "$stk_fpm_log" >&2
              exit "$stk_rc"
            fi
            grep -Fq 'diag-msg' "$stk_fpm_log"
            stk_runtime_conf="$stk_work/.chips/phpfpm/phpfpm-app-default.conf"
            if grep -Fq 'INHERITED_SECRET' "$stk_runtime_conf"; then
              echo "INHERITED_SECRET leaked into $stk_runtime_conf" >&2
              exit 1
            fi

            # CLI php-pcov-app & php-excimer-app precedence + TMPDIR cleanup under sharedEnv.PATH="/nonexistent-app-bin" and caller PATH=""
            for cli_bin in "${phpStackPcovBin}/bin/php-pcov-app" "${phpStackExcimerBin}/bin/php-excimer-app"; do
              patched_cli="$TMPDIR/$(basename "$cli_bin")-stk"
              ${pkgs.gnused}/bin/sed "s|/tmp/chips-php-runtime-stack|$stk_work|g" "$cli_bin" > "$patched_cli"
              chmod +x "$patched_cli"
              cli_out="$(TMPDIR="$stk_tmp" PATH="" SHARED_EMPTY=dirty FLAG_ENV_EMPTY=dirty __chips_empty=dirty APP_EXTRA="$stk_boot_dir" "$patched_cli" -d variables_order=EGPCS "$TMPDIR/stk-check.php" 2>"$TMPDIR/cli-err.log")"
              case "$cli_out" in
                *PASS_STACK*) ;;
                *) echo "CLI stack check failed for $cli_bin: $cli_out" >&2; cat "$TMPDIR/cli-err.log" >&2; exit 1 ;;
              esac
              grep -Fq 'diag-msg' "$TMPDIR/cli-err.log"
              test -z "$(ls -A "$stk_tmp")"

              cli_rc=0
              TMPDIR="$stk_tmp" PATH="" "$patched_cli" -r 'exit(1);' 2>/dev/null || cli_rc=$?
              test "$cli_rc" -eq 1
              test -z "$(ls -A "$stk_tmp")"
            done

            # Failing envFile aborts CLI wrapper and phpfpm wrapper cleanly without leftover temp files
            printf 'return 7\n' > "$stk_work/runtime.env"
            cli_env_rc=0
            TMPDIR="$stk_tmp" PATH="" "$TMPDIR/php-pcov-app-stk" -r 'echo "unreachable";' 2>/dev/null || cli_env_rc=$?
            test "$cli_env_rc" -eq 7
            test -z "$(ls -A "$stk_tmp")"
            rm -f "$stk_runtime_conf"
            if (cd "$stk_work" && "$patched_stk_fpm" 2>/dev/null); then
              echo "phpfpm wrapper succeeded despite failing runtime.env" >&2
              exit 1
            fi
            test ! -e "$stk_runtime_conf"

            touch "$out"
          '';

        checks.sync = import ./tests/sync.nix {inherit pkgs;};
        checks.taskfile = import ./tests/taskfile.nix {inherit pkgs;};
        checks.nomad-job = import ./tests/nomad-job.nix {inherit pkgs self;};
        checks.docs =
          pkgs.runCommand "check-docs" {
            nativeBuildInputs = [pkgs.bun pkgs.jq];
          } ''
            set -euo pipefail

            # 1. Verify docs/package-lock.json parity with docs/package.json and docs/bun.lock
            bun -e '
              import assert from "node:assert/strict";
              import { readFileSync } from "node:fs";

              const root = process.argv[1];
              const pkg = JSON.parse(readFileSync(`''${root}/package.json`, "utf8"));
              const npmLock = JSON.parse(readFileSync(`''${root}/package-lock.json`, "utf8"));
              const bunLock = Bun.JSONC.parse(readFileSync(`''${root}/bun.lock`, "utf8"));

              assert.deepEqual(npmLock.packages[""].dependencies, pkg.dependencies);
              assert.deepEqual(npmLock.packages[""].devDependencies, pkg.devDependencies);
              assert.deepEqual(bunLock.workspaces[""].dependencies, pkg.dependencies);
              assert.deepEqual(bunLock.workspaces[""].devDependencies, pkg.devDependencies);

              for (const dep of [
                ...Object.keys(pkg.dependencies ?? {}),
                ...Object.keys(pkg.devDependencies ?? {}),
              ]) {
                assert.ok(npmLock.packages[`node_modules/''${dep}`], `package-lock.json missing node_modules/''${dep}`);
                assert.ok(bunLock.packages[dep], `bun.lock missing ''${dep}`);
              }
            ' ${docsParitySrc}

            # 2. Verify deep nomadJobs task options and services.managed options in generated JSON
            jq -e '
              (.options | map(.name)) as $names |
              ($names | index("nomadJobs.jobs.groups.tasks.script")) != null and
              ($names | index("nomadJobs.jobs.groups.tasks.secretEnv")) != null and
              ($names | index("nomadJobs.jobs.groups.tasks.serviceEndpoints")) != null
            ' ${docsDataPkg}/chips/config/nomadJob.json >/dev/null

            jq -e '
              (.options | map(.name)) as $names |
              ($names | index("services.managed")) != null and
              ($names | index("services.managed.command")) != null and
              ($names | index("services.managed.routes.match.pathPrefix")) != null and
              ($names | index("services.managed.restartPolicy.maxRestarts")) != null
            ' ${docsDataPkg}/chips/services/managed.json >/dev/null

            test -f ${docsDataPkg}/_index.json
            test -f ${docsDataPkg}/lib/mkFlake.json
            test -f ${docsDataPkg}/lib/traefik.json
            test -f ${docsDataPkg}/apps.json

            # 3. Verify built docs output includes _redirects and index.html
            test -f ${docsSitePkg}/_redirects
            test -f ${docsSitePkg}/index.html
            test -f ${docsSitePkg}/data/_index.json

            touch "$out"
          '';

        packages.chips-sync = pkgs.chips-sync;
        packages.chips-deploy = pkgs.chips-deploy;
        packages.docs-data = pkgs.callPackage ./docs/generate-options.nix {
          inherit self;
        };
        packages.docs = pkgs.callPackage ./docs {
          docsData = self.packages.${system}.docs-data;
        };
      };
    };
}
