{
  pkgs,
  self,
}: let
  sys = pkgs.stdenv.hostPlatform.system;
  other =
    if sys == "x86_64-linux"
    then "aarch64-darwin"
    else "x86_64-linux";
  noarch = pkgs.runCommand "auto-noarch" {allowedReferences = [];} "mkdir $out";
  ctxOnly = pkgs.runCommand "ctx-only" {} "mkdir $out";
  eval = cfg:
    (pkgs.lib.evalModules {
      specialArgs = {
        inherit pkgs;
        targetPkgs = pkgs;
        system = sys;
        deploy = {
          env = "eng-4120";
          namespace = "preview";
          baseDomain = "p.test";
          src = ../.;
          targetSystem = sys;
          rev = "abc123";
        };
      };
      modules = [../modules/chips/config/nomadJob.nix {config = cfg;}];
    }).config.nomadJobs.output;
  out = eval {
    nomadJobs.defaults.task.user = "app";
    nomadJobs.jobs.demo = {
      mkBuild = _: {srcArt = noarch;};
      variables."nomad/jobs/demo" = {
        fromFile = "/s/s.env.age";
        pick.DB = "DB_DEV";
        purgeOnRemove = true;
      };
      groups.web = {
        allocDirs = ["/alloc/tmp"];
        network.ports = {
          http = {};
          db.deterministicStatic.stride = 3;
          cache.deterministicStatic = {
            stride = 3;
            offset = 1;
          };
        };
        services.web = {
          port = "http";
          routes = [{hostSuffix = ".eng-4120.p.test";}];
          checks = [{path = "/health";}];
        };
        tasks.app = {
          packages = [pkgs.hello noarch "#cacert"];
          script = "echo ${noarch} ${ctxOnly}; exec hello";
          secretEnv."secrets/.env" = "nomad/jobs/demo";
          serviceEndpoints.API = "demo-api";
        };
      };
    };
    nomadJobs.jobs.batch = {
      type = "batch";
      envScoped = false;
      groups.g.tasks.t.command = "true";
    };
  };
  bad = cfg: !(builtins.tryEval (builtins.seq (eval {nomadJobs.jobs.bad = cfg;}).bad.jobJson true)).success;
in
  assert builtins.all bad [
    {
      targetSystem = other;
      groups.g.tasks.t = {
        packages = [pkgs.hello];
        command = "hello";
      };
    }
    {
      meta.chips_x = "1";
      groups.g.tasks.t.command = "true";
    }
  ];
    pkgs.runCommand "nomad-job-and-deploy-test" {nativeBuildInputs = [pkgs.bun];} ''
      export DEMO_META_JSON=${out.demo.metaJson} DEMO_JOB_JSON=${out.demo.jobJson}
      export DEMO_CTX_JSON=${(out.demo.withContext {env = "alt";}).metaJson}
      export BATCH_JOB_JSON=${out.batch.jobJson} HOME="$TMPDIR"
      bun test ${self}/tests/deploy.test.ts
      touch "$out"
    ''
