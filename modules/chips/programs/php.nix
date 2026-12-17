{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (lib) concatMap concatStringsSep elem escapeShellArg foldl' mapAttrs mapAttrsToList mkDefault mkEnableOption mkIf mkMerge mkOption optional optionalString types;
  inherit (pkgs.writers) writeBashBin;

  cfg = config.programs.php;

  builtPhpEnv = cfg.pkg.buildEnv {
    inherit (cfg) extraConfig extensions;
  };

  sharedEnv = config.services.php.sharedEnv or {};
  cliEnvVars = sharedEnv // cfg.phpEnv;
  cliEnvExports = concatStringsSep "\n" (mapAttrsToList (k: v: "export ${k}=${escapeShellArg v}") cliEnvVars);

  chipsSyncCmd =
    if pkgs ? chips-sync
    then "${pkgs.chips-sync}/bin/chips-sync"
    else "chips-sync";

  wdPrefix =
    if cfg.workingDirectory != null
    then "${cfg.workingDirectory}/"
    else "";
  workspaceFile = "${wdPrefix}.idea/workspace.xml";
  phpFile = "${wdPrefix}.idea/php.xml";

  pathHash = builtins.hashString "sha256" "${builtPhpEnv}";
  shortHash = builtins.substring 0 8 pathHash;
  interpreterId = "${builtins.substring 0 8 pathHash}-${builtins.substring 8 4 pathHash}-${builtins.substring 12 4 pathHash}-${builtins.substring 16 4 pathHash}-${builtins.substring 20 12 pathHash}";
  phpVersion = cfg.pkg.version or "8";
  interpreterName = "Project PHP ${phpVersion} (${shortHash})";

  ideaManifest = pkgs.writeText "idea-workspace-php.json" (builtins.toJSON {
    inherit workspaceFile phpFile;
    rust = null;
    php = {
      phpBin = "${builtPhpEnv}/bin/php";
      composerBin = "${builtPhpEnv.packages.composer}/bin/composer";
      inherit phpVersion interpreterId interpreterName;
    };
  });

  phpCsFixerTasks = {
    format-php-cs-fixer = {
      dir = cfg.workingDirectory;
      cmds = [
        "${builtPhpEnv}/bin/php ./vendor/bin/php-cs-fixer fix --config ${cfg.php-cs-fixer.filename} {{.CLI_ARGS}}"
      ];
      preconditions = ["test -f ${cfg.php-cs-fixer.filename}"];
      deps = ["install-composer"];
      desc = "Format PHP files with PHP-CS-Fixer";
    };
    check-php-cs-fixer = {
      dir = cfg.workingDirectory;
      cmds = [
        "${builtPhpEnv}/bin/php ./vendor/bin/php-cs-fixer fix --config ${cfg.php-cs-fixer.filename} --dry-run {{.CLI_ARGS}}"
      ];
      preconditions = ["test -f ${cfg.php-cs-fixer.filename}"];
      deps = ["install-composer"];
      desc = "Check PHP files with PHP-CS-Fixer";
    };
  };

  phpstanTasks = {
    check-phpstan = {
      dir = cfg.workingDirectory;
      cmds = ["${builtPhpEnv}/bin/php ./vendor/phpstan/phpstan/phpstan.phar --memory-limit=4G analyse"];
      preconditions = ["test -f phpstan.neon"];
      deps = ["install-composer"];
      desc = "Check PHP files with PHPStan";
    };
  };

  psalmTasks = {
    check-psalm = {
      dir = cfg.workingDirectory;
      cmds = ["${builtPhpEnv}/bin/php ./vendor/bin/psalm --config=psalm.xml --memory-limit=8G"];
      preconditions = ["test -f psalm.xml"];
      deps = ["install-composer"];
      desc = "Check PHP files with Psalm";
    };
  };

  magoTasks = {
    format-mago = {
      dir = cfg.workingDirectory;
      cmds = ["${cfg.mago.pkg}/bin/mago --config ${cfg.mago.filename} format {{.CLI_ARGS}}"];
      preconditions = ["test -f ${cfg.mago.filename}"];
      desc = "Format PHP files with Mago";
    };
    check-mago = {
      dir = cfg.workingDirectory;
      cmds = [
        "${cfg.mago.pkg}/bin/mago --config ${cfg.mago.filename} format --check"
        "${cfg.mago.pkg}/bin/mago --config ${cfg.mago.filename} lint"
      ];
      preconditions = ["test -f ${cfg.mago.filename}"];
      desc = "Check PHP files with Mago (format + lint)";
    };
  };

  linterTasksByName = {
    php-cs-fixer = phpCsFixerTasks;
    phpstan = phpstanTasks;
    psalm = psalmTasks;
    mago = magoTasks;
  };

  linterFormatDepsByName = {
    php-cs-fixer = ["format-php-cs-fixer"];
    phpstan = [];
    psalm = [];
    mago = ["format-mago"];
  };

  linterCheckDepsByName = {
    php-cs-fixer = ["check-php-cs-fixer"];
    phpstan = ["check-phpstan"];
    psalm = ["check-psalm"];
    mago = ["check-mago"];
  };

  linterLefthookByName = {
    php-cs-fixer = {
      pre-commit.commands.format-php-cs-fixer = {
        glob = mkDefault "*.php";
        run = mkDefault "${pkgs.go-task}/bin/task format-php-cs-fixer -- {staged_files}";
        stage_fixed = true;
        root = mkDefault cfg.workingDirectory;
      };
      pre-push.commands.check-php-cs-fixer = {
        glob = mkDefault "*.php";
        run = mkDefault "${pkgs.go-task}/bin/task check-php-cs-fixer";
        root = mkDefault cfg.workingDirectory;
      };
    };
    phpstan = {
      pre-push.commands.check-phpstan = {
        glob = mkDefault "*.php";
        run = mkDefault "${pkgs.go-task}/bin/task check-phpstan";
        root = mkDefault cfg.workingDirectory;
      };
    };
    psalm = {
      pre-push.commands.check-psalm = {
        glob = mkDefault "*.php";
        run = mkDefault "${pkgs.go-task}/bin/task check-psalm";
        root = mkDefault cfg.workingDirectory;
      };
    };
    mago = {
      pre-commit.commands.format-mago = {
        glob = mkDefault "*.php";
        run = mkDefault "${pkgs.go-task}/bin/task format-mago -- {staged_files}";
        stage_fixed = true;
        root = mkDefault cfg.workingDirectory;
      };
      pre-push.commands.check-mago = {
        glob = mkDefault "*.php";
        run = mkDefault "${pkgs.go-task}/bin/task check-mago";
        root = mkDefault cfg.workingDirectory;
      };
    };
  };

  selectedLinterTasks = foldl' (acc: name: acc // linterTasksByName.${name}) {} cfg.linters;
  selectedFormatDeps = concatMap (name: linterFormatDepsByName.${name}) cfg.linters;
  selectedCheckDeps = concatMap (name: linterCheckDepsByName.${name}) cfg.linters;
  selectedLefthook = map (name: linterLefthookByName.${name}) cfg.linters;

  extendExtensions = baseFn: additional: {...} @ args: (baseFn args) ++ additional;

  phpDebugEnv = cfg.pkg.buildEnv {
    extraConfig = ''
      ${cfg.extraConfig}

      # xdebug
      xdebug.mode=debug
      xdebug.start_with_request=yes
      ${cfg.xdebug.extraConfig}
    '';
    extensions = extendExtensions cfg.extensions [cfg.pkg.extensions.xdebug];
  };
  phpSpxEnv = cfg.pkg.buildEnv {
    extraConfig = ''
      ${cfg.extraConfig}

      # spx
      spx.http_enabled=1
      spx.http_key="dev"
      spx.http_ip_whitelist="${config.project.address}"
      ${cfg.spx.extraConfig}
    '';
    extensions = extendExtensions cfg.extensions [cfg.pkg.extensions.spx];
  };

  flamegraph = writeBashBin "flamegraph-php" ''
    ${cfg.pkg}/bin/php ${pkgs.flamegraph.src}/stackcollapse-xdebug.php "$1" | ${pkgs.flamegraph}/bin/flamegraph.pl > "$2"
  '';

  php-xdebug = writeBashBin "php-xdebug" ''
    ${cliEnvExports}
    exec ${phpDebugEnv}/bin/php "$@"
  '';

  php-spx = writeBashBin "php-spx" ''
    ${cliEnvExports}
    export SPX_ENABLED=''${SPX_ENABLED:-1}
    export SPX_REPORT=''${SPX_REPORT:-full}
    exec ${phpSpxEnv}/bin/php "$@"
  '';

  zedMago = pkgs.writeShellScriptBin "zed-mago" ''
    ${optionalString (cfg.workingDirectory != null) "cd ${escapeShellArg cfg.workingDirectory}"}
    exec ${cfg.mago.pkg}/bin/mago "$@"
  '';
in {
  options.programs.php = with types; {
    enable = mkEnableOption "PHP support";

    pkg = mkOption {
      type = package;
      default = config.toolchains.php.package;
      description = "Base PHP package.";
    };

    workingDirectory = mkOption {
      type = nullOr str;
      default =
        if config.dir.project != null && config.dir.project != "/dev/null"
        then config.dir.project
        else null;
    };

    env = mkOption {
      type = package;
      readOnly = true;
      default = builtPhpEnv;
    };

    extensions = mkOption {
      type = functionTo (listOf package);
      default = config.toolchains.php.extensions;
    };

    extraConfig = mkOption {
      type = lines;
      default = config.toolchains.php.extraConfig;
    };

    phpEnv = mkOption {
      type = attrsOf str;
      default = {};
      description = "Environment variables exported to devShell.env and CLI PHP wrappers (merged on top of services.php.sharedEnv).";
    };

    enableTasks = mkOption {
      type = bool;
      default = true;
      description = "Whether to register PHP/Composer tasks in Taskfile.";
    };

    enableHooks = mkOption {
      type = bool;
      default = false;
      description = "Whether to register PHP/Composer git hooks in Lefthook.";
    };

    linters = mkOption {
      type = listOf (enum ["php-cs-fixer" "phpstan" "psalm" "mago"]);
      default = ["php-cs-fixer" "phpstan" "psalm"];
      description = "Which PHP linters/formatters to wire into format/check tasks and lefthook hooks.";
    };

    php-cs-fixer = {
      filename = mkOption {
        type = str;
        default = ".php-cs-fixer.dist.php";
      };
      addToGitIgnore = mkOption {
        type = bool;
        default = false;
      };
    };

    mago = {
      pkg = mkOption {
        type = package;
        default = pkgs.mago;
      };
      filename = mkOption {
        type = str;
        default = "mago.toml";
      };
    };

    xdebug = {
      env = mkOption {
        type = package;
        readOnly = true;
        default = phpDebugEnv;
      };
      extraConfig = mkOption {
        type = lines;
        default = "";
      };
    };

    spx = {
      env = mkOption {
        type = package;
        readOnly = true;
        default = phpSpxEnv;
      };
      extraConfig = mkOption {
        type = lines;
        default = "";
      };
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      devShell = {
        env = mapAttrs (_: mkDefault) cliEnvVars;
        pathAdditions = [
          (
            if cfg.workingDirectory != null
            then "${cfg.workingDirectory}/vendor/bin"
            else "vendor/bin"
          )
        ];
        contents = [
          flamegraph
          php-spx
          php-xdebug
          builtPhpEnv
          builtPhpEnv.packages.composer
        ];
        hooks = {
          php-idea-workspace = {
            phase = "files";
            script = ''
              if [ -e ${escapeShellArg workspaceFile} ] && [ -e ${escapeShellArg phpFile} ]; then
                ${chipsSyncCmd} idea-workspace --manifest ${escapeShellArg "${ideaManifest}"}
              fi
            '';
          };
          php-gitignore = mkIf cfg.php-cs-fixer.addToGitIgnore {
            phase = "files";
            script = ''
              if exclude_file="$(${pkgs.git}/bin/git rev-parse --git-path info/exclude 2>/dev/null)"; then
                mkdir -p "$(dirname "$exclude_file")"
                touch "$exclude_file"
                if ! ${pkgs.gnugrep}/bin/grep -Fqx ${escapeShellArg cfg.php-cs-fixer.filename} "$exclude_file"; then
                  printf '%s\n' ${escapeShellArg cfg.php-cs-fixer.filename} >> "$exclude_file"
                fi
              fi
            '';
          };
        };
      };
    }

    (mkIf cfg.enableTasks {
      programs.taskfile.enable = mkDefault true;
      programs.taskfile.config.tasks =
        {
          install-composer = {
            dir = cfg.workingDirectory;
            cmds = ["${builtPhpEnv.packages.composer}/bin/composer install"];
            generates = [
              "vendor/composer/installed.json"
              "vendor/autoload.php"
            ];
            desc = "Install Composer Dependencies";
            sources = [
              "composer.json"
              "composer.lock"
            ];
          };
          update-composer = {
            dir = cfg.workingDirectory;
            cmds = ["${builtPhpEnv.packages.composer}/bin/composer update"];
            desc = "Update Composer Dependencies";
          };
          check-composer = {
            dir = cfg.workingDirectory;
            cmds = ["${builtPhpEnv.packages.composer}/bin/composer validate --strict --no-check-all"];
            preconditions = ["test -f composer.json"];
            generates = ["composer.lock"];
            desc = "Check Composer Lock File";
            sources = ["composer.json"];
          };

          check.deps = selectedCheckDeps ++ ["check-composer"];
          format.deps = selectedFormatDeps;
          install.deps = ["install-composer"];
          update.deps = ["update-composer"];
        }
        // selectedLinterTasks;
    })

    (mkIf cfg.enableHooks {
      programs.lefthook.config = mkMerge (
        [
          {
            pre-push.commands.check-composer = {
              glob = mkDefault "composer.{json,lock}";
              run = mkDefault "${pkgs.go-task}/bin/task check-composer";
              root = mkDefault cfg.workingDirectory;
            };
          }
        ]
        ++ selectedLefthook
      );
    })

    (mkIf config.programs.zed.enable (mkMerge [
      {
        programs.zed.settings = {
          languages.PHP.language_servers = [
            "phpantom"
            "!intelephense"
            "!phpactor"
            "!phpsense"
            "!phptools"
            "..."
          ];
          # PHPantom is provided by Zed's official PHP extension.
          lsp.phpantom.binary.path = "${pkgs.phpantom-lsp}/bin/phpantom_lsp";
        };
        devShell.contents = [pkgs.phpantom-lsp];
      }
      (mkIf (elem "mago" cfg.linters) {
        programs.zed.settings.languages.PHP.formatter.external = {
          command = "${zedMago}/bin/zed-mago";
          arguments = ["format" "--stdin-input"];
        };
      })
    ]))
  ]);
}
