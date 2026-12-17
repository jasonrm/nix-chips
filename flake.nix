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
        bareHookFile = pkgs.writeText "bare-hook.sh" bareRuntimeShell.shellHook;
        fullHookFile = pkgs.writeText "full-hook.sh" fullRuntimeShell.shellHook;
        failHookFile = pkgs.writeText "fail-hook.sh" failRuntimeShell.shellHook;
        allowedHookFile = pkgs.writeText "allowed-hook.sh" allowedProjectShell.shellHook;
        rejectedHookFile = pkgs.writeText "rejected-hook.sh" rejectedProjectShell.shellHook;
      in {
        checks.format =
          pkgs.runCommand "check-format" {
            nativeBuildInputs = [pkgs.alejandra];
          } ''
            alejandra --check ${nixFiles}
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
            printf '%s\n' ${pkgs.lib.escapeShellArg (builtins.toJSON matrixPayload)} > "$out"
          '';

        checks.shell-runtime =
          pkgs.runCommand "check-shell-runtime" {
            nativeBuildInputs = [pkgs.bash pkgs.coreutils];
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

              # Entry 1: generation + always + watchFiles + failing warn hook
              set +euo pipefail
              cd "$work"
              source "$hook_file"
              set -euo pipefail

              # Verify zero option/var leak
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
              actual_run1=$(cat "$CHIPS_TRACE_FILE")
              if [ "$actual_run1" != "$expected_run1" ]; then
                echo "Run 1 order mismatch:" >&2
                diff -u <(printf "%s\n" "$expected_run1") <(printf "%s\n" "$actual_run1") >&2 || true
                exit 1
              fi

              # Failing warn hook MUST NOT have written its watch stamp!
              if [ -e "$work/.chips/.dev-shell.watch.setup_warn_fail" ]; then
                echo "stamp written despite onError=warn failure!" >&2
                exit 1
              fi
              # Succeeding watch hook MUST have written its watch stamp!
              [ -f "$work/.chips/.dev-shell.watch.setup_watch" ]

              # Entry 2 (cached same generation, watchFiles unchanged, warn hook fixed):
              # -> d1, s1, f1, f2 (generation) SKIPPED
              # -> setup_watch (unchanged) SKIPPED
              # -> setup_always RUNS
              # -> setup_warn_fail RETRIES and SUCCEEDS (and NOW writes stamp!)
              rm -f "$work/fail-warn-hook"
              : > "$CHIPS_TRACE_FILE"
              set +euo pipefail
              source "$hook_file"
              set -euo pipefail
              expected_run2=$(printf '%s\n' setup:always setup:warn_attempt)
              actual_run2=$(cat "$CHIPS_TRACE_FILE")
              if [ "$actual_run2" != "$expected_run2" ]; then
                echo "Run 2 mismatch:" >&2
                diff -u <(printf "%s\n" "$expected_run2") <(printf "%s\n" "$actual_run2") >&2 || true
                exit 1
              fi
              [ -f "$work/.chips/.dev-shell.watch.setup_warn_fail" ]

              # Entry 3: modify watched file -> setup_watch re-runs, warn hook skips!
              printf "modified\n" > "$work/watched.env"
              : > "$CHIPS_TRACE_FILE"
              set +euo pipefail
              source "$hook_file"
              set -euo pipefail
              expected_run3=$(printf '%s\n' setup:always setup:watch)
              actual_run3=$(cat "$CHIPS_TRACE_FILE")
              if [ "$actual_run3" != "$expected_run3" ]; then
                echo "Run 3 mismatch:" >&2
                diff -u <(printf "%s\n" "$expected_run3") <(printf "%s\n" "$actual_run3") >&2 || true
                exit 1
              fi

              # Entry 4: create previously missing watched file -> setup_watch re-runs!
              printf "now-present\n" > "$work/missing-initially.env"
              : > "$CHIPS_TRACE_FILE"
              set +euo pipefail
              source "$hook_file"
              set -euo pipefail
              actual_run4=$(cat "$CHIPS_TRACE_FILE")
              if [ "$actual_run4" != "$expected_run3" ]; then
                echo "Run 4 mismatch:" >&2
                exit 1
              fi

              # Entry 5: new profile_rc generation -> generation hooks + watchFiles re-run!
              sleep 1
              profile_rc="$work/gen2.rc"
              touch "$profile_rc"
              export profile_rc
              : > "$CHIPS_TRACE_FILE"
              set +euo pipefail
              source "$hook_file"
              set -euo pipefail
              if [ "$(cat "$CHIPS_TRACE_FILE")" != "$expected_run1" ]; then
                echo "Run 5 (new generation) mismatch:" >&2
                cat "$CHIPS_TRACE_FILE" >&2
                exit 1
              fi
            TESTEOF

            # 3. onError = "fail" must exit non-zero
            if ${pkgs.bash}/bin/bash -c 'cd "$1" && source "$2"' _ "$TMPDIR/bare" "${failHookFile}" 2>/dev/null; then
              echo "onError=fail did not fail" >&2
              exit 1
            fi

            # 4. requireProjectDirectory
            mkdir -p "$TMPDIR/proj-check"
            ${pkgs.bash}/bin/bash -c 'cd "$1" && source "$2"' _ "$TMPDIR/proj-check" "${allowedHookFile}"
            if ${pkgs.bash}/bin/bash -c 'cd "$1" && source "$2"' _ "$TMPDIR/proj-check" "${rejectedHookFile}" 2>/dev/null; then
              echo "requireProjectDirectory allowed outside dir" >&2
              exit 1
            fi

            # 5. init-dev-shell offline (no SSH keys, no network, plain/.jj dir)
            init_repo="$TMPDIR/init-repo"
            fake_home="$TMPDIR/fake-home"
            mkdir -p "$init_repo/.jj" "$fake_home"
            (
              cd "$init_repo"
              HOME="$fake_home" ${self.apps.${system}.init-dev-shell.program} alice
            )
            [ -f "$init_repo/nix/devShells/alice/default.nix" ]
            if grep -q "arcanum" "$init_repo/nix/devShells/alice/default.nix"; then
              echo "init-dev-shell emitted arcanum!" >&2
              exit 1
            fi
            grep -Fq "dir.project = \"$init_repo\";" "$init_repo/nix/devShells/alice/default.nix"

            touch "$out"
          '';

        checks.nomad-job = import ./tests/nomad-job.nix {inherit pkgs self;};
        packages.chips-deploy = pkgs.chips-deploy;
        packages.docs-data = pkgs.callPackage ./docs/generate-options.nix {
          inherit self;
        };
      };
    };
}
