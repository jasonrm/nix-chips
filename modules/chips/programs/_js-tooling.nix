args:
if args ? options
then {}
else let
  inherit (args) pkgs lib;
  inherit (lib) foldl' genAttrs mkDefault mkEnableOption mkIf mkMerge mkOption optional optionals optionalAttrs optionalString removePrefix replaceStrings types;

  resolvePkg = name: caller: pkgs.${name} or (pkgs.unstable.${name} or (throw "${caller}: requires pkgs.${name} or pkgs.unstable.${name}"));
  wsSuffix = ws: replaceStrings ["/"] ["-"] (removePrefix "./" ws);
  resolveWsDir = wd: ws:
    if lib.hasPrefix "/" ws || wd == null
    then ws
    else "${wd}/${ws}";
  task = "${pkgs.go-task}/bin/task";
  mkOpt = type: default: mkOption {inherit type default;};

  commonOptions = config: {
    enableTasksDefault ? true,
    extra ? {},
  }:
    with types;
      {
        workingDirectory = mkOpt (nullOr str) (
          if config.dir.project != null && config.dir.project != "/dev/null"
          then config.dir.project
          else null
        );
        enableTasks = mkOpt bool enableTasksDefault;
        enableHooks = mkOpt bool false;
      }
      // extra;

  wireCommon = cfg: tooling: extra:
    mkIf cfg.enable (mkMerge [
      extra
      (mkIf cfg.enableTasks {
        programs.taskfile.enable = mkDefault true;
        programs.taskfile.config.tasks = tooling.tasks;
      })
      (mkIf cfg.enableHooks {programs.lefthook.config = tooling.lefthook;})
    ]);

  mkPathAdditions = {
    workingDirectory,
    workspaces ? [],
  }:
    if workingDirectory != null
    then ["${workingDirectory}/node_modules/.bin"]
    else if workspaces == []
    then ["node_modules/.bin"]
    else map (ws: "${ws}/node_modules/.bin") workspaces;

  mkZedBiomeSettings = pkg: let
    fmt = [{language_server.name = "biome";}];
    jsLang = {
      code_actions_on_format = {
        "source.fixAll.biome" = true;
        "source.organizeImports.biome" = true;
      };
      formatter = fmt;
    };
  in {
    lsp.biome.binary = {
      path = "${pkg}/bin/biome";
      arguments = ["lsp-proxy"];
    };
    languages = genAttrs ["CSS" "GraphQL" "JSON" "JSONC"] (_: {formatter = fmt;}) // genAttrs ["JavaScript" "TSX" "TypeScript"] (_: jsLang);
  };

  mkZedOxSettings = {
    formatter,
    linter,
  }: let
    fmt = [{language_server.name = "oxfmt";}];
    entry = {
      format_on_save = "on";
      prettier.allowed = false;
      formatter = fmt;
    };
  in
    mkMerge [
      (mkIf (formatter == "oxfmt") {
        lsp.oxfmt.initialization_options.settings = {
          "fmt.configPath" = null;
          run = "onSave";
        };
        languages =
          genAttrs ["CSS" "GraphQL" "Handlebars" "HTML" "JSON" "JSON5" "JSONC" "Less" "Markdown" "MDX" "SCSS" "TypeScript" "TSX" "Vue.js" "YAML"] (_: entry)
          // {JavaScript = entry // {formatter = fmt ++ optional (linter == "oxlint") {code_action = "source.fixAll.oxc";};};};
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
    pmKind,
    pkg,
    pnpmPkg ? null,
    packageManager ? "pnpm",
    formatter ? "none",
    linter ? "none",
    workingDirectory ? null,
    workspaces ? [],
  }: let
    oxfmtPkg = resolvePkg "oxfmt" callerName;
    oxlintPkg = resolvePkg "oxlint" callerName;
    hasRoot = workspaces == [] || workingDirectory != null;
    rootDeps = optionals hasRoot ["install-${pmKind}"];
    isBun = pmKind == "bun";
    isPnpm = !isBun && packageManager == "pnpm";
    label =
      if isBun
      then "bun"
      else packageManager;
    pmBin =
      if isBun
      then "${pkg}/bin/bun"
      else if isPnpm
      then "${pnpmPkg}/bin/pnpm"
      else "${pkg}/bin/npm";
    lock =
      if isBun
      then "bun.lock"
      else if isPnpm
      then "pnpm-lock.yaml"
      else "package-lock.json";
    gen =
      if isBun
      then "node_modules/.bin"
      else if isPnpm
      then "node_modules/.modules.yaml"
      else "node_modules/.package-lock.json";
    eslintCmd =
      if isBun
      then "${pkg}/bin/bun run eslint"
      else "${pkg}/bin/node ./node_modules/eslint/bin/eslint.js";
    eslintPre =
      if isBun
      then "test -f ./node_modules/.bin/eslint"
      else "test -f ./node_modules/eslint/bin/eslint.js";
    mkT = dir: cmds: desc: pre: deps: {inherit dir cmds desc;} // optionalAttrs (pre != []) {preconditions = pre;} // optionalAttrs (deps != []) {inherit deps;};
    mkRT = mkT workingDirectory;
    mkHook = glob: t: root: staged:
      {
        glob = mkDefault glob;
        run = mkDefault "${task} ${t}${optionalString staged " -- {staged_files}"}";
        root = mkDefault root;
      }
      // optionalAttrs staged {stage_fixed = true;};

    mkPmTasks = prefix: dir: let
      inst = "install-${pmKind}${prefix}";
    in {
      ${inst} =
        mkT dir [
          "${pmBin} ${
            if !isBun && !isPnpm
            then "clean-install"
            else "install"
          }"
        ] "Install Dependencies (${label}${prefix})" [] []
        // {
          generates = [gen];
          run = "once";
          sources = ["package.json" lock];
        };
      "check-${pmKind}${prefix}" =
        {
          inherit dir;
          desc = "Check Project (${label}${prefix})";
        }
        // (
          if isBun || isPnpm
          then {
            cmds = ["${pmBin} install --frozen-lockfile"];
            sources = ["package.json" lock];
            generates = optionals isPnpm [gen];
          }
          else {deps = [inst];}
        );
      "build-${pmKind}${prefix}" = mkT dir ["${pmBin} run build"] "Build Project (${label}${prefix})" [] [inst];
    };

    depNames = verb: optionals hasRoot ["${verb}-${pmKind}"] ++ map (ws: "${verb}-${pmKind}-${wsSuffix ws}") workspaces;
    formatDeps = optional (formatter == "eslint") "format-eslint" ++ optional (formatter == "oxfmt") "format-oxfmt" ++ optional (linter == "oxlint") "format-oxlint";
    checkDeps = optional (linter == "eslint") "check-eslint" ++ optional (linter == "oxlint") "check-oxlint" ++ optional (formatter == "oxfmt") "check-oxfmt" ++ optional hasRoot "check-tsc" ++ depNames "check";
    jsGlob = "*.{js,ts,jsx,tsx}";
    lockGlob = "{package.json,${lock}}";
    bioGlob = "*.{js,ts,jsx,tsx,json,jsonc,css}";

    tasks =
      if pmKind == "biome"
      then {
        format-biome = mkRT ["${pkg}/bin/biome check --write {{.CLI_ARGS}}"] "Format files with Biome" [] [];
        check-biome = mkRT ["${pkg}/bin/biome check ."] "Check files with Biome" [] [];
        format.deps = ["format-biome"];
        check.deps = ["check-biome"];
      }
      else
        optionalAttrs hasRoot (mkPmTasks "" workingDirectory
          // {
            "update-${pmKind}" = mkRT ["${pmBin} update"] "Update Dependencies (${label})" [] [];
            check-tsc = mkRT [
              "${
                if isBun
                then "${pkg}/bin/bun run tsc"
                else "${pkgs.typescript}/bin/tsc"
              } --noEmit --project tsconfig.json"
            ] "Check TypeScript files" ["test -f tsconfig.json"] (optionals isBun ["install-bun"]);
          })
        // foldl' (acc: ws: acc // mkPmTasks "-${wsSuffix ws}" (resolveWsDir workingDirectory ws)) {} workspaces
        // optionalAttrs (formatter == "eslint" || linter == "eslint") {
          format-eslint = mkRT ["${eslintCmd} --cache --fix --max-warnings 0 {{.CLI_ARGS}}"] "Format JS/TS" [eslintPre] rootDeps;
          check-eslint = mkRT ["${eslintCmd} --cache --max-warnings 0"] "Check JS/TS" [eslintPre] rootDeps;
        }
        // optionalAttrs (formatter == "oxfmt") {
          format-oxfmt = mkRT ["${oxfmtPkg}/bin/oxfmt --no-error-on-unmatched-pattern {{.CLI_ARGS}}"] "Format JS/TS" [] rootDeps;
          check-oxfmt = mkRT ["${oxfmtPkg}/bin/oxfmt --check ."] "Check JS/TS formatting" [] rootDeps;
        }
        // optionalAttrs (linter == "oxlint") {
          format-oxlint = mkRT ["${oxlintPkg}/bin/oxlint --fix {{.CLI_ARGS}}"] "Apply safe Oxlint fixes" [] rootDeps;
          check-oxlint = mkRT ["${oxlintPkg}/bin/oxlint --deny-warnings"] "Check JS/TS" [] rootDeps;
        }
        // optionalAttrs (formatDeps != []) {format.deps = formatDeps;}
        // optionalAttrs (checkDeps != []) {check.deps = checkDeps;}
        // optionalAttrs (depNames "install" != []) {install.deps = depNames "install";}
        // optionalAttrs hasRoot {update.deps = ["update-${pmKind}"];}
        // optionalAttrs (depNames "build" != []) {build.deps = depNames "build";};

    lefthook =
      if pmKind == "biome"
      then {
        pre-commit.commands.format-biome = mkHook bioGlob "format-biome" workingDirectory true;
        pre-push.commands.check-biome = mkHook bioGlob "check-biome" workingDirectory false;
      }
      else {
        pre-commit.commands =
          optionalAttrs (formatter == "eslint") {format-eslint = mkHook jsGlob "format-eslint" workingDirectory true;}
          // optionalAttrs (formatter == "oxfmt") {format-oxfmt = mkHook jsGlob "format-oxfmt" workingDirectory true;}
          // optionalAttrs (linter == "oxlint") {format-oxlint = mkHook jsGlob "format-oxlint" workingDirectory true;};
        pre-push.commands =
          optionalAttrs hasRoot {
            check-tsc = mkHook "*.{ts,tsx}" "check-tsc" workingDirectory false;
            "check-${pmKind}" = mkHook lockGlob "check-${pmKind}" workingDirectory false;
          }
          // foldl' (acc: ws: let t = "check-${pmKind}-${wsSuffix ws}"; in acc // {${t} = mkHook lockGlob t (resolveWsDir workingDirectory ws) false;}) {} workspaces
          // optionalAttrs (linter == "eslint") {check-eslint = mkHook jsGlob "check-eslint" workingDirectory false;}
          // optionalAttrs (linter == "oxlint") {check-oxlint = mkHook jsGlob "check-oxlint" workingDirectory false;}
          // optionalAttrs (formatter == "oxfmt") {check-oxfmt = mkHook jsGlob "check-oxfmt" workingDirectory false;};
      };
  in {inherit tasks lefthook oxfmtPkg oxlintPkg;};
in {inherit commonOptions wireCommon mkPathAdditions mkTooling mkZedBiomeSettings mkZedOxSettings mkOpt;}
