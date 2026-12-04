{
  pkgs,
  self,
}: let
  inherit (pkgs) lib;

  dummyLocalBundle =
    pkgs.runCommand "demo-local-bundle" {
      allowedReferences = [];
    } ''
      mkdir -p "$out/share/demo"
      printf 'hello-preview\n' > "$out/share/demo/index.txt"
    '';

  dummyRuntimePkg = pkgs.hello;

  evaluated = lib.evalModules {
    specialArgs = {
      inherit pkgs;
      targetPkgs = pkgs;
      system = pkgs.stdenv.hostPlatform.system;
      deploy = {
        env = "eng-4120";
        namespace = "preview-ns";
        baseDomain = "preview.example.com";
        src = ../.;
        targetSystem = "x86_64-linux";
        rev = "abcd1234-ef567890";
      };
    };
    modules = [
      ../modules/chips/config/nomadJob.nix
      ../modules/chips/programs/deploy.nix
      {
        options.devShell = {
          contents = lib.mkOption {
            type = lib.types.listOf lib.types.package;
            default = [];
          };
          environment = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [];
          };
        };

        config = {
          programs.deploy = {
            enable = true;
            pkg = pkgs.hello;
            flake = "/tmp/fake-flake";
            job = "demo";
            namespace = "preview-ns";
            nomadAddr = "http://127.0.0.1:4646";
            targetHost = "ssh-ng://build-host";
            baseDomain = "preview.example.com";
          };

          nomadJobs.jobs.demo = {
            targetHost = "ssh-ng://build-host";
            datacenters = ["dc1"];
            constraints = [
              {
                attribute = "\${node.unique.name}";
                value = "build-host";
              }
            ];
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
                bindings = {
                  DB_PASSWORD = {
                    source = "/tmp/secrets/shared.env.age";
                    key = "DB_PASSWORD_DEV";
                  };
                };
                staticItems = {
                  DB_HOST = "db.internal";
                };
                purgeOnRemove = true;
              };
            };
            groups.web = {
              network.ports = {
                http = {};
                api = {};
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
                  packages = [dummyRuntimePkg dummyLocalBundle "#cacert"];
                  command = "hello";
                  args = ["--greeting" "hi"];
                  bindReadOnly = {
                    "/srv/shared" = "/mnt/shared";
                  };
                  capAdd = ["net_bind_service"];
                  env = {
                    APP_ENV = "local";
                  };
                  templates = [
                    {
                      destination = "secrets/.env";
                      data = "{{ with nomadVar \"nomad/jobs/demo-eng-4120\" }}{{ .DB_HOST }}{{ end }}";
                      env = true;
                      perms = "0600";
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
        };
      }
    ];
  };

  demoOut = evaluated.config.nomadJobs.output.demo;
  devShellEnvJson = pkgs.writeText "devshell-env.json" (builtins.toJSON evaluated.config.devShell.environment);
in
  pkgs.runCommand "nomad-job-and-deploy-test" {
    nativeBuildInputs = [pkgs.bun];
  } ''
    export DEMO_META_JSON=${demoOut.metaJson}
    export DEMO_JOB_JSON=${demoOut.jobJson}
    export DEMO_DEVSHELL_ENV_JSON=${devShellEnvJson}
    export HOME="$TMPDIR"
    bun test ${self}/tests/deploy.test.ts
    touch "$out"
  ''
