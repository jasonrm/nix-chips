{pkgs}: let
  inherit (pkgs) lib;
  evaluated = lib.evalModules {
    specialArgs = {
      inherit pkgs;
      system = pkgs.stdenv.hostPlatform.system;
    };
    modules = [
      ../modules/chips/programs/taskfile.nix
      {
        options = with lib.types; {
          workspace.root = lib.mkOption {
            type = nullOr str;
            default = null;
          };
          devShell = {
            contents = lib.mkOption {
              type = listOf package;
              default = [];
            };
            hooks = lib.mkOption {
              type = attrsOf (submodule {
                options = {
                  phase = lib.mkOption {
                    type = enum ["dirs" "secrets" "files" "setup" "activate"];
                    default = "setup";
                  };
                  after = lib.mkOption {
                    type = listOf str;
                    default = [];
                  };
                  before = lib.mkOption {
                    type = listOf str;
                    default = [];
                  };
                  when = lib.mkOption {
                    type = either (enum ["generation" "always"]) (submodule {
                      options.watchFiles = lib.mkOption {
                        type = listOf str;
                        default = [];
                      };
                    });
                    default = "generation";
                  };
                  onError = lib.mkOption {
                    type = enum ["fail" "warn"];
                    default = "fail";
                  };
                  script = lib.mkOption {
                    type = lines;
                  };
                };
              });
              default = {};
            };
          };
        };
        config.programs.taskfile = {
          enable = true;
          config.tasks = {
            prepare.cmd = "printf 'prepare\\n'";
            example = {
              aliases = ["alias"];
              deps = ["prepare"];
              cmds = lib.mkForce ["printf 'body\\n'"];
            };
            wrapped = {
              banner = "=== Banner ===";
              preCmds = ["printf 'pre\\n'"];
              cmd = "printf 'main\\n'";
              postCmds = ["printf 'post\\n'"];
            };
            wrapped-fail = {
              preCmds = ["printf 'pre\\n'"];
              cmd = "exit 3";
              postCmds = ["printf 'should-not-run\\n'"];
            };
            with-status = {
              terminalStatus = true;
              cmds = ["printf 'status-body\\n'"];
            };
            aggregate.deps = ["example"];
            cached = {
              status = ["true"];
              cmds = ["exit 99"];
            };
            failure.cmd = "exit 7";
          };
        };
      }
    ];
  };
in
  pkgs.runCommand "taskfile-v2-test" {
    nativeBuildInputs = [pkgs.go-task pkgs.nodejs pkgs.unixtools.script pkgs.yq-go];
  } ''
    ${evaluated.config.devShell.hooks.taskfile.script}
    export TASK_BIN=${pkgs.go-task}/bin/task
    export YQ_BIN=${pkgs.yq-go}/bin/yq
    export TASKFILE="$PWD/Taskfile.yml"
    node --test ${./taskfile.test.mjs}
    touch "$out"
  ''
