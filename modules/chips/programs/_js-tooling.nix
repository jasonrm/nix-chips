args:
if args ? options
then {}
else let
  inherit (args) pkgs lib;
  inherit (lib) concatMap mkDefault mkIf mkMerge optional optionals optionalAttrs removePrefix replaceStrings;

  oxfmtPkgFor = callerName:
    if pkgs ? oxfmt
    then pkgs.oxfmt
    else if pkgs ? unstable && pkgs.unstable ? oxfmt
    then pkgs.unstable.oxfmt
    else throw "${callerName}: formatter=\"oxfmt\" requires pkgs.oxfmt or pkgs.unstable.oxfmt";

  oxlintPkgFor = callerName:
    if pkgs ? oxlint
    then pkgs.oxlint
    else if pkgs ? unstable && pkgs.unstable ? oxlint
    then pkgs.unstable.oxlint
    else throw "${callerName}: linter=\"oxlint\" requires pkgs.oxlint or pkgs.unstable.oxlint";

  wsSuffix = ws: replaceStrings ["/"] ["-"] (removePrefix "./" ws);

  resolveWsDir = workingDirectory: ws:
    if lib.hasPrefix "/" ws || workingDirectory == null
    then ws
    else "${workingDirectory}/${ws}";

  mkPathAdditions = {
    workingDirectory,
    workspaces ? [],
  }:
    if workingDirectory != null
    then ["${workingDirectory}/node_modules/.bin"]
    else if workspaces == []
    then ["node_modules/.bin"]
    else map (ws: "${ws}/node_modules/.bin") workspaces;

  mkZedBiomeSettings = pkg: {
    lsp.biome.binary = {
      path = "${pkg}/bin/biome";
      arguments = ["lsp-proxy"];
    };
    languages = {
      CSS.formatter = [{language_server.name = "biome";}];
      GraphQL.formatter = [{language_server.name = "biome";}];
      JSON.formatter = [{language_server.name = "biome";}];
      JSONC.formatter = [{language_server.name = "biome";}];
      JavaScript = {
        code_actions_on_format = {
          "source.fixAll.biome" = true;
          "source.organizeImports.biome" = true;
        };
        formatter = [{language_server.name = "biome";}];
      };
      TSX = {
        code_actions_on_format = {
          "source.fixAll.biome" = true;
          "source.organizeImports.biome" = true;
        };
        formatter = [{language_server.name = "biome";}];
      };
      TypeScript = {
        code_actions_on_format = {
          "source.fixAll.biome" = true;
          "source.organizeImports.biome" = true;
        };
        formatter = [{language_server.name = "biome";}];
      };
    };
  };

  mkZedOxSettings = {
    formatter,
    linter,
  }: let
    oxfmtFormatter = [{language_server = {name = "oxfmt";};}];
    oxfmtLanguageNames = [
      "CSS"
      "GraphQL"
      "Handlebars"
      "HTML"
      "JSON"
      "JSON5"
      "JSONC"
      "Less"
      "Markdown"
      "MDX"
      "SCSS"
      "TypeScript"
      "TSX"
      "Vue.js"
      "YAML"
    ];
    oxfmtLanguageEntry = {
      format_on_save = "on";
      prettier.allowed = false;
      formatter = oxfmtFormatter;
    };
    oxfmtLanguages = lib.listToAttrs (map (name: lib.nameValuePair name oxfmtLanguageEntry) oxfmtLanguageNames);
  in
    mkMerge [
      (mkIf (formatter == "oxfmt") {
        lsp.oxfmt.initialization_options.settings = {
          "fmt.configPath" = null;
          run = "onSave";
        };
        languages =
          oxfmtLanguages
          // {
            JavaScript = {
              format_on_save = "on";
              prettier.allowed = false;
              formatter =
                oxfmtFormatter
                ++ optional (linter == "oxlint") {code_action = "source.fixAll.oxc";};
            };
          };
      })
      (mkIf (linter == "oxlint") {
        lsp.oxlint.initialization_options.settings = {
          configPath = null;
          run = "onType";
          disableNestedConfig = false;
          fixKind = "safe_fix";
          unusedDisableDirectives = "deny";
        };
      })
    ];

  mkTooling = {
    callerName,
    pmKind, # "npm" | "bun" | "biome"
    pkg,
    pnpmPkg ? null,
    packageManager ? "pnpm",
    formatter ? "none",
    linter ? "none",
    workingDirectory ? null,
    workspaces ? [],
  }: let
    oxfmtPkg = oxfmtPkgFor callerName;
    oxlintPkg = oxlintPkgFor callerName;

    hasRoot = workspaces == [] || workingDirectory != null;

    mkPmTasks = {
      prefix,
      dir,
      installTaskName,
    }:
      if pmKind == "bun"
      then {
        "install-bun${prefix}" = {
          inherit dir;
          cmds = ["${pkg}/bin/bun install"];
          generates = ["node_modules/.bin"];
          desc = "Install Dependencies (bun${prefix})";
          run = "once";
          sources = [
            "package.json"
            "bun.lock"
          ];
        };
        "check-bun${prefix}" = {
          inherit dir;
          cmds = ["${pkg}/bin/bun install --frozen-lockfile"];
          desc = "Check Project Dependencies (bun${prefix})";
          sources = [
            "package.json"
            "bun.lock"
          ];
        };
        "build-bun${prefix}" = {
          inherit dir;
          cmds = ["${pkg}/bin/bun run build"];
          desc = "Build Project (bun${prefix})";
          deps = [installTaskName];
        };
      }
      else {
        "install-npm${prefix}" =
          if packageManager == "pnpm"
          then {
            inherit dir;
            cmds = ["${pnpmPkg}/bin/pnpm install"];
            generates = ["node_modules/.modules.yaml"];
            desc = "Install Node.JS Dependencies (pnpm${prefix})";
            run = "once";
            sources = [
              "package.json"
              "pnpm-lock.yaml"
            ];
          }
          else {
            inherit dir;
            cmds = ["${pkg}/bin/npm clean-install"];
            generates = ["node_modules/.package-lock.json"];
            desc = "Install Node.JS Dependencies (npm${prefix})";
            run = "once";
            sources = [
              "package.json"
              "package-lock.json"
            ];
          };
        "check-npm${prefix}" =
          if packageManager == "pnpm"
          then {
            inherit dir;
            cmds = ["${pnpmPkg}/bin/pnpm install --frozen-lockfile"];
            generates = ["node_modules/.modules.yaml"];
            desc = "Check Node.JS Project (pnpm${prefix})";
            sources = [
              "package.json"
              "pnpm-lock.yaml"
            ];
          }
          else {
            inherit dir;
            desc = "Check Node.JS Project (npm${prefix})";
            deps = [installTaskName];
          };
        "build-npm${prefix}" =
          if packageManager == "pnpm"
          then {
            inherit dir;
            cmds = ["${pnpmPkg}/bin/pnpm run build"];
            desc = "Build Node.JS Project (pnpm${prefix})";
            deps = [installTaskName];
          }
          else {
            inherit dir;
            cmds = ["${pkg}/bin/npm run build"];
            desc = "Build Node.JS Project (npm${prefix})";
            deps = [installTaskName];
          };
      };

    rootInstallTask =
      if pmKind == "bun"
      then "install-bun"
      else "install-npm";

    rootPmTasks = optionalAttrs hasRoot (
      mkPmTasks {
        prefix = "";
        dir = workingDirectory;
        installTaskName = rootInstallTask;
      }
      // {
        "update-${pmKind}" =
          if pmKind == "bun"
          then {
            dir = workingDirectory;
            cmds = ["${pkg}/bin/bun update"];
            desc = "Update Dependencies (bun)";
          }
          else if packageManager == "pnpm"
          then {
            dir = workingDirectory;
            cmds = ["${pnpmPkg}/bin/pnpm update"];
            desc = "Update Node.JS Dependencies (pnpm)";
          }
          else {
            dir = workingDirectory;
            cmds = ["${pkg}/bin/npm update"];
            desc = "Update Node.JS Dependencies (npm)";
          };

        check-tsc = {
          dir = workingDirectory;
          cmds = [
            (
              if pmKind == "bun"
              then "${pkg}/bin/bun run tsc --noEmit --project tsconfig.json"
              else "${pkgs.typescript}/bin/tsc --noEmit --project tsconfig.json"
            )
          ];
          preconditions = ["test -f tsconfig.json"];
          deps = optionals (pmKind == "bun") ["install-bun"];
          desc = "Check TypeScript files";
        };
      }
    );

    workspacePmTasks = lib.foldl' (acc: ws: let
      suffix = "-${wsSuffix ws}";
      wsDir = resolveWsDir workingDirectory ws;
    in
      acc
      // mkPmTasks {
        prefix = suffix;
        dir = wsDir;
        installTaskName =
          if pmKind == "bun"
          then "install-bun${suffix}"
          else "install-npm${suffix}";
      }) {}
    workspaces;

    eslintCmdPrefix =
      if pmKind == "bun"
      then "${pkg}/bin/bun run eslint"
      else "${pkg}/bin/node ./node_modules/eslint/bin/eslint.js";
    eslintPrecondition =
      if pmKind == "bun"
      then "test -f ./node_modules/.bin/eslint"
      else "test -f ./node_modules/eslint/bin/eslint.js";

    eslintTasks = optionalAttrs (formatter == "eslint" || linter == "eslint") {
      format-eslint = {
        dir = workingDirectory;
        cmds = ["${eslintCmdPrefix} --cache --fix --max-warnings 0 {{.CLI_ARGS}}"];
        preconditions = [eslintPrecondition];
        deps = optionals hasRoot [rootInstallTask];
        desc = "Format JavaScript and TypeScript files";
      };
      check-eslint = {
        dir = workingDirectory;
        cmds = ["${eslintCmdPrefix} --cache --max-warnings 0"];
        preconditions = [eslintPrecondition];
        deps = optionals hasRoot [rootInstallTask];
        desc = "Check JavaScript and TypeScript files";
      };
    };

    oxfmtTasks = optionalAttrs (formatter == "oxfmt") {
      format-oxfmt = {
        dir = workingDirectory;
        cmds = ["${oxfmtPkg}/bin/oxfmt --no-error-on-unmatched-pattern {{.CLI_ARGS}}"];
        deps = optionals hasRoot [rootInstallTask];
        desc = "Format JavaScript and TypeScript files";
      };
      check-oxfmt = {
        dir = workingDirectory;
        cmds = ["${oxfmtPkg}/bin/oxfmt --check ."];
        deps = optionals hasRoot [rootInstallTask];
        desc = "Check JavaScript and TypeScript formatting";
      };
    };

    oxlintTasks = optionalAttrs (linter == "oxlint") {
      format-oxlint = {
        dir = workingDirectory;
        cmds = ["${oxlintPkg}/bin/oxlint --fix {{.CLI_ARGS}}"];
        deps = optionals hasRoot [rootInstallTask];
        desc = "Apply safe Oxlint fixes";
      };
      check-oxlint = {
        dir = workingDirectory;
        cmds = ["${oxlintPkg}/bin/oxlint --deny-warnings"];
        deps = optionals hasRoot [rootInstallTask];
        desc = "Check JavaScript and TypeScript files";
      };
    };

    biomeTasks = {
      format-biome = {
        dir = workingDirectory;
        cmds = ["${pkg}/bin/biome check --write {{.CLI_ARGS}}"];
        desc = "Format files with Biome";
      };
      check-biome = {
        dir = workingDirectory;
        cmds = ["${pkg}/bin/biome check ."];
        desc = "Check files with Biome";
      };
    };

    installDeps =
      optionals hasRoot [rootInstallTask]
      ++ map (ws:
        if pmKind == "bun"
        then "install-bun-${wsSuffix ws}"
        else "install-npm-${wsSuffix ws}")
      workspaces;

    buildDeps =
      optionals hasRoot [
        (
          if pmKind == "bun"
          then "build-bun"
          else "build-npm"
        )
      ]
      ++ map (ws:
        if pmKind == "bun"
        then "build-bun-${wsSuffix ws}"
        else "build-npm-${wsSuffix ws}")
      workspaces;

    checkPmDeps =
      optionals hasRoot [
        (
          if pmKind == "bun"
          then "check-bun"
          else "check-npm"
        )
      ]
      ++ map (ws:
        if pmKind == "bun"
        then "check-bun-${wsSuffix ws}"
        else "check-npm-${wsSuffix ws}")
      workspaces;

    formatDeps =
      optional (formatter == "eslint") "format-eslint"
      ++ optional (formatter == "oxfmt") "format-oxfmt"
      ++ optional (linter == "oxlint") "format-oxlint";

    checkDeps =
      optional (linter == "eslint") "check-eslint"
      ++ optional (linter == "oxlint") "check-oxlint"
      ++ optional (formatter == "oxfmt") "check-oxfmt"
      ++ optional hasRoot "check-tsc"
      ++ checkPmDeps;

    tasks =
      if pmKind == "biome"
      then
        biomeTasks
        // {
          format.deps = ["format-biome"];
          check.deps = ["check-biome"];
        }
      else
        rootPmTasks
        // workspacePmTasks
        // eslintTasks
        // oxfmtTasks
        // oxlintTasks
        // optionalAttrs (formatDeps != []) {format.deps = formatDeps;}
        // optionalAttrs (checkDeps != []) {check.deps = checkDeps;}
        // optionalAttrs (installDeps != []) {install.deps = installDeps;}
        // optionalAttrs hasRoot {update.deps = ["update-${pmKind}"];}
        // optionalAttrs (buildDeps != []) {build.deps = buildDeps;};

    lockGlob =
      if pmKind == "bun"
      then "{package.json,bun.lock}"
      else if packageManager == "pnpm"
      then "{package.json,pnpm-lock.yaml}"
      else "{package.json,package-lock.json}";

    workspaceHooks = lib.foldl' (acc: ws: let
      suffix = wsSuffix ws;
      wsDir = resolveWsDir workingDirectory ws;
      taskName =
        if pmKind == "bun"
        then "check-bun-${suffix}"
        else "check-npm-${suffix}";
    in
      acc
      // {
        ${taskName} = {
          glob = mkDefault lockGlob;
          run = mkDefault "${pkgs.go-task}/bin/task ${taskName}";
          root = mkDefault wsDir;
        };
      }) {}
    workspaces;

    lefthook =
      if pmKind == "biome"
      then {
        pre-commit.commands.format-biome = {
          glob = mkDefault "*.{js,ts,jsx,tsx,json,jsonc,css}";
          run = mkDefault "${pkgs.go-task}/bin/task format-biome -- {staged_files}";
          stage_fixed = true;
          root = mkDefault workingDirectory;
        };
        pre-push.commands.check-biome = {
          glob = mkDefault "*.{js,ts,jsx,tsx,json,jsonc,css}";
          run = mkDefault "${pkgs.go-task}/bin/task check-biome";
          root = mkDefault workingDirectory;
        };
      }
      else {
        pre-commit.commands =
          optionalAttrs (formatter == "eslint") {
            format-eslint = {
              glob = mkDefault "*.{js,ts,jsx,tsx}";
              run = mkDefault "${pkgs.go-task}/bin/task format-eslint -- {staged_files}";
              stage_fixed = true;
              root = mkDefault workingDirectory;
            };
          }
          // optionalAttrs (formatter == "oxfmt") {
            format-oxfmt = {
              glob = mkDefault "*.{js,ts,jsx,tsx}";
              run = mkDefault "${pkgs.go-task}/bin/task format-oxfmt -- {staged_files}";
              stage_fixed = true;
              root = mkDefault workingDirectory;
            };
          }
          // optionalAttrs (linter == "oxlint") {
            format-oxlint = {
              glob = mkDefault "*.{js,ts,jsx,tsx}";
              run = mkDefault "${pkgs.go-task}/bin/task format-oxlint -- {staged_files}";
              stage_fixed = true;
              root = mkDefault workingDirectory;
            };
          };
        pre-push.commands =
          optionalAttrs hasRoot {
            check-tsc = {
              glob = mkDefault "*.{ts,tsx}";
              run = mkDefault "${pkgs.go-task}/bin/task check-tsc";
              root = mkDefault workingDirectory;
            };
            "check-${pmKind}" = {
              glob = mkDefault lockGlob;
              run = mkDefault "${pkgs.go-task}/bin/task check-${pmKind}";
              root = mkDefault workingDirectory;
            };
          }
          // workspaceHooks
          // optionalAttrs (linter == "eslint") {
            check-eslint = {
              glob = mkDefault "*.{js,ts,jsx,tsx}";
              run = mkDefault "${pkgs.go-task}/bin/task check-eslint";
              root = mkDefault workingDirectory;
            };
          }
          // optionalAttrs (linter == "oxlint") {
            check-oxlint = {
              glob = mkDefault "*.{js,ts,jsx,tsx}";
              run = mkDefault "${pkgs.go-task}/bin/task check-oxlint";
              root = mkDefault workingDirectory;
            };
          }
          // optionalAttrs (formatter == "oxfmt") {
            check-oxfmt = {
              glob = mkDefault "*.{js,ts,jsx,tsx}";
              run = mkDefault "${pkgs.go-task}/bin/task check-oxfmt";
              root = mkDefault workingDirectory;
            };
          };
      };
  in {
    inherit tasks lefthook oxfmtPkg oxlintPkg;
  };
in {
  inherit mkPathAdditions mkTooling mkZedBiomeSettings mkZedOxSettings;
}
