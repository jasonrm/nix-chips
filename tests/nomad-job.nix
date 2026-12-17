{
  pkgs,
  self,
}: let
  inherit (pkgs) lib;
  hostSystem = pkgs.stdenv.hostPlatform.system;
  otherSystem =
    if hostSystem == "x86_64-linux"
    then "aarch64-darwin"
    else "x86_64-linux";

  dummyLocalBundle =
    pkgs.runCommand "demo-local-bundle" {
      allowedReferences = [];
    } ''
      mkdir -p "$out/share/demo"
      printf 'hello-preview\n' > "$out/share/demo/index.txt"
    '';

  autoNoarchDrv =
    pkgs.runCommand "auto-noarch-assets" {
      allowedReferences = [];
    } ''
      mkdir -p "$out/assets"
      printf 'css\n' > "$out/assets/app.css"
    '';

  contextOnlyDrv = pkgs.runCommand "context-only-runtime" {} ''
    mkdir -p "$out/share"
    printf 'cfg\n' > "$out/share/app.conf"
  '';

  dummyRuntimePkg = pkgs.hello;

  evalWith = extraConfig: {deployOverride ? {}}:
    lib.evalModules {
      specialArgs = {
        inherit pkgs;
        targetPkgs = pkgs;
        system = hostSystem;
        deploy =
          {
            env = "eng-4120";
            namespace = "preview-ns";
            baseDomain = "preview.example.com";
            src = ../.;
            targetSystem = hostSystem;
            rev = "abcd1234-ef567890";
          }
          // deployOverride;
      };
      modules = [
        ../modules/chips/config/nomadJob.nix
        ../modules/chips/programs/deploy.nix
        {
          options = {
            dir = {
              project = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = "/tmp/demo-repo";
              };
              data = lib.mkOption {
                type = lib.types.str;
                default = "/tmp/demo-repo/.chips";
              };
            };
            devShell = {
              contents = lib.mkOption {
                type = lib.types.listOf lib.types.package;
                default = [];
              };
              env = lib.mkOption {
                type = lib.types.attrsOf lib.types.str;
                default = {};
              };
            };
          };
          config = extraConfig;
        }
      ];
    };

  evaluated = evalWith {
    programs.deploy = {
      enable = true;
      pkg = pkgs.hello;
      flake = "/tmp/fake-flake";
      job = "demo";
      namespace = "preview-ns";
      nomadAddr = "http://127.0.0.1:4646";
      targetHost = "ssh-ng://build-host";
      baseDomain = "preview.example.com";
      authMethod = "tsidp";
    };

    nomadJobs.defaults = {
      datacenters = ["us-west-az1"];
      targetHost = "ssh-ng://cluster-default";
      constraints = [
        {
          attribute = "\${node.unique.name}";
          value = "cluster-node";
        }
      ];
      meta = {
        team = "platform";
      };
      group.update.autoRevert = false;
      task.user = "nomad-workload";
    };

    nomadJobs.jobs.demo = {config, ...}: {
      app = "demo-app";
      targetHost = "ssh-ng://build-host";
      mkBuild = src: {
        srcArtifact =
          pkgs.runCommand "built-from-src" {
            allowedReferences = [];
          } ''
            mkdir -p "$out"
            printf '%s\n' ${lib.escapeShellArg (builtins.baseNameOf (toString src))} > "$out/src.txt"
          '';
      };
      urls = [
        {
          label = "App";
          url = "https://www.demo.eng-4120.preview.example.com";
        }
        {
          label = "API";
          url = "https://api.eng-4120.preview.example.com";
        }
      ];
      localArtifacts = {
        bundle = dummyLocalBundle;
      };
      variables = {
        "nomad/jobs/demo-eng-4120" = {
          baseFile = "/tmp/secrets/base.env.age";
          rawFiles = {
            CERT_KEY = "/tmp/secrets/cert.key.age";
          };
          fromFile = "/tmp/secrets/shared.env.age";
          pick = {
            DB_PASSWORD = "DB_PASSWORD_DEV";
            DB_USER = "DB_USERNAME_DEV";
          };
          staticItems = {
            DB_HOST = "db.internal";
          };
          purgeOnRemove = true;
        };
      };
      groups.web = {
        allocDirs = ["/alloc/tmp" "/alloc/cache"];
        network.ports = {
          http = {};
          api = {};
          db.deterministicStatic = {
            base = 13000;
            slots = 2300;
            stride = 3;
            offset = 0;
          };
          cache.deterministicStatic = {
            base = 13000;
            slots = 2300;
            stride = 3;
            offset = 1;
          };
        };
        volumes.data = {
          type = "host";
          source = "demo-data";
        };
        services = {
          frontend = {
            name = "demo-eng-4120-frontend";
            port = "http";
            routes = [
              {hostSuffix = ".eng-4120.preview.example.com";}
            ];
            tlsDomains = [
              "*.eng-4120.preview.example.com"
              "*.app.eng-4120.preview.example.com"
            ];
            checks = [
              {
                type = "http";
                path = "/health";
              }
            ];
          };
          api = {
            name = "demo-eng-4120-api";
            port = "api";
            routes = [
              {host = "api.eng-4120.preview.example.com";}
            ];
          };
        };
        tasks = {
          app = {
            packages = [dummyRuntimePkg dummyLocalBundle autoNoarchDrv "#cacert"];
            script = ''
              echo "asset=${autoNoarchDrv}/assets/app.css"
              echo "cfg=${contextOnlyDrv}/share/app.conf"
              echo "built=${config.build.srcArtifact or ""}"
              exec hello --greeting hi
            '';
            bindReadOnly = {
              "/srv/shared" = "/mnt/shared";
            };
            capAdd = ["net_bind_service"];
            env = {
              APP_ENV = "local";
              BUNDLE_PATH = "${autoNoarchDrv}/assets";
              CONF_PATH = "${contextOnlyDrv}/share/app.conf";
            };
            secretEnv."secrets/.env" = {
              path = "nomad/jobs/demo-eng-4120";
            };
            envFromVars = ["nomad/jobs/demo-eng-4120"];
            serviceEndpoints = {
              API_URL = {
                service = "demo-eng-4120-api";
                path = "/v1";
              };
            };
            volumeMounts = [
              {
                volume = "data";
                destination = "/alloc/persistent";
              }
            ];
            resources = {
              cpu = 500;
              memory = 512;
            };
          };
        };
      };
    };

    nomadJobs.jobs.batchJob = {
      type = "batch";
      envScoped = false;
      groups.migrate = {
        tasks.run = {
          command = "true";
        };
      };
    };

    nomadJobs.jobs.dupLocalJob = {
      localArtifacts = {
        primary = dummyLocalBundle;
        alias = dummyLocalBundle;
      };
      mkBuild = _src: {
        mkAlias = dummyLocalBundle;
      };
      groups.web.tasks.app = {
        command = "true";
      };
    };
  } {};

  demoOut = evaluated.config.nomadJobs.output.demo;
  demoWithCtx = demoOut.withContext {
    env = "custom-preview";
    namespace = "custom-ns";
    rev = "rev999";
  };
  batchOut = evaluated.config.nomadJobs.output.batchJob;
  dupLocalOut = evaluated.config.nomadJobs.output.dupLocalJob;

  # Negative assertion probes (each MUST fail evaluation).
  expectFail = name: extraConfig: let
    res = builtins.tryEval (builtins.seq (evalWith extraConfig {}).config.nomadJobs.output.bad.jobJson true);
  in
    if res.success
    then throw "nomad-job negative test `${name}` unexpectedly succeeded!"
    else true;

  minimalValidJob = {
    groups.web = {
      network.ports.http = {};
      tasks.app.command = "true";
    };
  };

  negativeChecks = [
    (expectFail "targetSystem-mismatch" {
      nomadJobs.jobs.bad =
        minimalValidJob
        // {
          targetSystem = otherSystem;
          groups.web.tasks.app = {
            packages = [dummyRuntimePkg];
            command = "hello";
          };
        };
    })
    (expectFail "batch-with-update" {
      nomadJobs.jobs.bad = {
        type = "batch";
        groups.migrate = {
          update.maxParallel = 1;
          tasks.run.command = "true";
        };
      };
    })
    (expectFail "missing-service-port" {
      nomadJobs.jobs.bad = {
        groups.web = {
          services.web.port = "nonexistent";
          tasks.app.command = "true";
        };
      };
    })
    (expectFail "missing-check-port" {
      nomadJobs.jobs.bad = {
        groups.web = {
          network.ports.http = {};
          services.web = {
            port = "http";
            checks = [
              {
                type = "tcp";
                port = "missing-port";
              }
            ];
          };
          tasks.app.command = "true";
        };
      };
    })
    (expectFail "http-check-without-path" {
      nomadJobs.jobs.bad = {
        groups.web = {
          network.ports.http = {};
          services.web = {
            port = "http";
            checks = [
              {
                type = "http";
              }
            ];
          };
          tasks.app.command = "true";
        };
      };
    })
    (expectFail "missing-volume-mount" {
      nomadJobs.jobs.bad = {
        groups.web.tasks.app = {
          command = "true";
          volumeMounts = [
            {
              volume = "missing-vol";
              destination = "/mnt/x";
            }
          ];
        };
      };
    })
    (expectFail "signal-without-changeSignal" {
      nomadJobs.jobs.bad = {
        groups.web.tasks.app = {
          command = "true";
          templates = [
            {
              destination = "local/a.conf";
              data = "x";
              changeMode = "signal";
            }
          ];
        };
      };
    })
    (expectFail "reserved-chips-meta" {
      nomadJobs.jobs.bad =
        minimalValidJob
        // {
          meta.chips_custom = "nope";
        };
    })
    (expectFail "both-command-and-script" {
      nomadJobs.jobs.bad = {
        groups.web.tasks.app = {
          command = "echo";
          script = "echo hi";
        };
      };
    })
    (expectFail "pick-without-fromFile" {
      nomadJobs.jobs.bad =
        minimalValidJob
        // {
          variables."nomad/jobs/bad".pick.KEY = "SRC_KEY";
        };
    })
    (expectFail "duplicate-static-port" {
      nomadJobs.jobs.bad = {
        groups.web = {
          network.ports = {
            a.static = 15000;
            b.static = 15000;
          };
          tasks.app.command = "true";
        };
      };
    })
  ];

  devShellEnvJson = pkgs.writeText "devshell-env.json" (builtins.toJSON evaluated.config.devShell.env);
in
  assert builtins.all (x: x) negativeChecks;
  assert builtins.length dupLocalOut.meta.localDerivations == 1;
    pkgs.runCommand "nomad-job-and-deploy-test" {
      nativeBuildInputs = [pkgs.bun];
    } ''
      export DEMO_META_JSON=${demoOut.metaJson}
      export DEMO_JOB_JSON=${demoOut.jobJson}
      export DEMO_WITH_CTX_META_JSON=${demoWithCtx.metaJson}
      export BATCH_JOB_JSON=${batchOut.jobJson}
      export DEMO_DEVSHELL_ENV_JSON=${devShellEnvJson}
      export HOME="$TMPDIR"
      bun test ${self}/tests/deploy.test.ts
      touch "$out"
    ''
