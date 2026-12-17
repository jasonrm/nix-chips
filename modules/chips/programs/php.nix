{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (lib) attrNames concatMap concatMapStringsSep concatStringsSep elem escapeShellArg filter filterAttrs foldl' hasInfix hasPrefix head mapAttrs mapAttrsToList mkDefault mkEnableOption mkIf mkMerge mkOption mkOverride optional optionalAttrs optionalString optionals replaceStrings splitString toLower types;
  inherit (pkgs.writers) writeBashBin;
  cfg = config.programs.php;
  mkOpt = type: default: mkOption {inherit type default;};
  mkRO = default:
    mkOption {
      type = types.package;
      readOnly = true;
      inherit default;
    };
  mkT = cmds: desc: pre: deps:
    {
      dir = cfg.workingDirectory;
      inherit cmds desc;
    }
    // optionalAttrs (pre != []) {preconditions = pre;} // optionalAttrs (deps != []) {inherit deps;};
  task = "${pkgs.go-task}/bin/task";

  valStr = v:
    if v == true
    then "yes"
    else if v == false
    then "no"
    else toString v;
  isValidKey = k: builtins.match "^[A-Za-z_][A-Za-z0-9_]*$" k != null;
  sharedEnv = config.services.php.sharedEnv or {};
  effectiveShared = filterAttrs (k: _: !(cfg.phpEnv ? ${k} && valStr cfg.phpEnv.${k} == "")) sharedEnv;
  cliEnv = sharedEnv // cfg.phpEnv;
  cliUnset = filter isValidKey (attrNames (filterAttrs (_: v: valStr v == "") cliEnv));
  cliExports = concatStringsSep "\n" (
    mapAttrsToList (k: v:
      if valStr v == ""
      then "unset ${k}"
      else "export ${k}=${escapeShellArg (valStr v)}") (filterAttrs (k: _: isValidKey k) cliEnv)
    ++ optional (!(cliEnv ? CHIPS_CLI_PHP_UNSET_KEYS)) (
      if cliUnset != []
      then "export CHIPS_CLI_PHP_UNSET_KEYS=${escapeShellArg (concatStringsSep "," cliUnset)}"
      else "unset CHIPS_CLI_PHP_UNSET_KEYS"
    )
  );

  escPhp = replaceStrings ["\\" "'"] ["\\\\" "\\'"];
  trim = s: let
    m = builtins.match "^[[:space:]]*(.*[^[:space:]])[[:space:]]*$" s;
  in
    if m == null
    then ""
    else head m;
  extractPrepend = iniText:
    foldl' (st: line: let
      sec = builtins.match "^[[:space:]]*\\[([^][]+)][[:space:]]*(;.*)?$" line;
      prep =
        if st.g
        then builtins.match "^[[:space:]]*auto_prepend_file[[:space:]]*=[[:space:]]*(.*)$" line
        else null;
    in
      if sec != null
      then
        st
        // {
          g = builtins.match "^(path|host)[[:space:]]*=.*$" (toLower (trim (head sec))) == null;
          lines = st.lines ++ [line];
        }
      else if prep != null
      then let
        rhs = head prep;
        q = hasPrefix "\"" rhs || hasPrefix "'" rhs;
        m =
          if hasPrefix "\"" rhs
          then builtins.match "^\"([^\"]*)\"[[:space:]]*(;.*)?$" rhs
          else if hasPrefix "'" rhs
          then builtins.match "^'([^']*)'[[:space:]]*(;.*)?$" rhs
          else null;
        v =
          if m != null
          then head m
          else trim (head (builtins.match "^([^;]*)(;.*)?$" rhs));
      in
        if (q && m == null) || (!q && (hasInfix "\"" v || hasInfix "'" v))
        then throw "Invalid auto_prepend_file: ${line}"
        else
          st
          // {
            n = st.n + 1;
            files =
              if v == "" || toLower v == "none"
              then []
              else [
                {
                  path = v;
                  expandEnv = !hasPrefix "'" rhs;
                }
              ];
          }
      else st // {lines = st.lines ++ [line];}) {
      g = true;
      n = 0;
      files = [];
      lines = [];
    } (splitString "\n" iniText);

  sharedEnvPrepend = pkgs.writeText "chips-cli-php-shared-env.php" ''
    <?php
    (function () {
    $r = getenv('CHIPS_CLI_PHP_UNSET_KEYS', true);
    if ($r === false || $r === ''') $r = $_ENV['CHIPS_CLI_PHP_UNSET_KEYS'] ?? $_SERVER['CHIPS_CLI_PHP_UNSET_KEYS'] ?? ''';
    $u = [];
    foreach (array_filter(explode(',', $r)) as $k) { if (preg_match('/^[A-Za-z_][A-Za-z0-9_]*$/', $k) === 1) { $u[$k] = true; putenv($k); unset($_ENV[$k], $_SERVER[$k]); } }
    foreach (json_decode('${escPhp (builtins.toJSON (mapAttrs (_: valStr) effectiveShared))}', true) as $k => $v) {
        if (isset($u[$k])) continue;
        $g = getenv($k, true); $val = ($g !== false) ? $g : $v;
        $_ENV[$k] ??= $val; $_SERVER[$k] ??= $val; if ($g === false) putenv("$k=$v");
    }
    })();
  '';

  renderReq = e:
    if e.expandEnv && builtins.match ".*\\$\\{[A-Za-z_][A-Za-z0-9_]*\\}.*" e.path != null
    then ''require_once preg_replace_callback('/\$\{([A-Za-z_][A-Za-z0-9_]*)\}/', static fn($m) => in_array($m[1], ['CHIPS_PHP_UNSET_KEYS','CHIPS_CLI_PHP_UNSET_KEYS'], true) ? $m[0] : ((($v = getenv($m[1], true)) === false) ? $m[0] : $v), '${escPhp e.path}');''
    else "require_once '${escPhp e.path}';";

  mkPhpEnv = tag: rawIni: extensions: let
    ex = extractPrepend rawIni;
    stripped = concatStringsSep "\n" ex.lines;
    needShared = sharedEnv != {} || cliUnset != [] || builtins.any (e: e.expandEnv && (hasInfix "\${CHIPS_PHP_UNSET_KEYS}" e.path || hasInfix "\${CHIPS_CLI_PHP_UNSET_KEYS}" e.path)) ex.files;
    combined = pkgs.writeText "chips-cli-php-prepend-${tag}.php" "<?php\n${optionalString (sharedEnv != {} || cliUnset != []) "require_once '${escPhp "${sharedEnvPrepend}"}';\n"}${concatMapStringsSep "\n" renderReq ex.files}";
  in
    cfg.pkg.buildEnv {
      inherit extensions;
      extraConfig =
        if !needShared && ex.n == 1 && ex.files != []
        then rawIni
        else if !needShared && ex.files == []
        then stripped
        else "auto_prepend_file=${combined}\n${stripped}";
    };

  builtPhpEnv = mkPhpEnv "default" cfg.extraConfig cfg.extensions;
  phpDebugEnv = mkPhpEnv "xdebug" "${cfg.extraConfig}\nxdebug.mode=debug\nxdebug.start_with_request=yes\n${cfg.xdebug.extraConfig}" (a: cfg.extensions a ++ [cfg.pkg.extensions.xdebug]);
  phpSpxEnv = mkPhpEnv "spx" "${cfg.extraConfig}\nspx.http_enabled=1\nspx.http_key=\"dev\"\nspx.http_ip_whitelist=\"${config.project.address}\"\n${cfg.spx.extraConfig}" (a: cfg.extensions a ++ [cfg.pkg.extensions.spx]);
  phpBin = "${builtPhpEnv}/bin/php";
  composerBin = "${builtPhpEnv.packages.composer}/bin/composer";
  chipsSyncCmd = "${pkgs.chips-sync or (pkgs.callPackage ../../../sync {})}/bin/chips-sync";
  wdPrefix = optionalString (cfg.workingDirectory != null) "${cfg.workingDirectory}/";
  h = builtins.hashString "sha256" "${builtPhpEnv}";
  ver = cfg.pkg.version or "8";
  ideaManifest = pkgs.writeText "idea-workspace-php.json" (builtins.toJSON {
    workspaceFile = "${wdPrefix}.idea/workspace.xml";
    phpFile = "${wdPrefix}.idea/php.xml";
    rust = null;
    php = {
      inherit phpBin composerBin;
      phpVersion = ver;
      interpreterId = "${builtins.substring 0 8 h}-${builtins.substring 8 4 h}-${builtins.substring 12 4 h}-${builtins.substring 16 4 h}-${builtins.substring 20 12 h}";
      interpreterName = "Project PHP ${ver} (${builtins.substring 0 8 h})";
    };
  });

  mkHook = glob: t: staged:
    {
      glob = mkDefault glob;
      run = mkDefault "${task} ${t}${optionalString staged " -- {staged_files}"}";
      root = mkDefault cfg.workingDirectory;
    }
    // optionalAttrs staged {stage_fixed = true;};
  csFile = cfg.php-cs-fixer.filename;
  magoCmd = "${cfg.mago.pkg}/bin/mago --config ${cfg.mago.filename}";
  mkLinter = name: fmtCmd: chkCmds: preFile: comp: let
    deps = optionals comp ["install-composer"];
    pre = ["test -f ${preFile}"];
  in {
    fmt = optional (fmtCmd != null) "format-${name}";
    chk = ["check-${name}"];
    tasks = optionalAttrs (fmtCmd != null) {"format-${name}" = mkT [fmtCmd] "Format PHP with ${name}" pre deps;} // {"check-${name}" = mkT chkCmds "Check PHP with ${name}" pre deps;};
    hooks = optionalAttrs (fmtCmd != null) {pre-commit.commands."format-${name}" = mkHook "*.php" "format-${name}" true;} // {pre-push.commands."check-${name}" = mkHook "*.php" "check-${name}" false;};
  };
  linters = {
    php-cs-fixer = mkLinter "php-cs-fixer" "${phpBin} ./vendor/bin/php-cs-fixer fix --config ${csFile} {{.CLI_ARGS}}" ["${phpBin} ./vendor/bin/php-cs-fixer fix --config ${csFile} --dry-run {{.CLI_ARGS}}"] csFile true;
    phpstan = mkLinter "phpstan" null ["${phpBin} ./vendor/phpstan/phpstan/phpstan.phar --memory-limit=4G analyse"] "phpstan.neon" true;
    psalm = mkLinter "psalm" null ["${phpBin} ./vendor/bin/psalm --config=psalm.xml --memory-limit=8G"] "psalm.xml" true;
    mago = mkLinter "mago" "${magoCmd} format {{.CLI_ARGS}}" ["${magoCmd} format --check" "${magoCmd} lint"] cfg.mago.filename false;
  };
in {
  options.programs.php = with types; {
    enable = mkEnableOption "PHP support";
    pkg = mkOpt package config.toolchains.php.package;
    workingDirectory = mkOpt (nullOr str) (
      if config.dir.project != null && config.dir.project != "/dev/null"
      then config.dir.project
      else null
    );
    env = mkRO builtPhpEnv;
    extensions = mkOpt (functionTo (listOf package)) config.toolchains.php.extensions;
    extraConfig = mkOpt lines config.toolchains.php.extraConfig;
    phpEnv = mkOpt (attrsOf (oneOf [str int bool])) {};
    enableTasks = mkOpt bool true;
    enableHooks = mkOpt bool false;
    linters = mkOpt (listOf (enum ["php-cs-fixer" "phpstan" "psalm" "mago"])) ["php-cs-fixer" "phpstan" "psalm"];
    php-cs-fixer = {
      filename = mkOpt str ".php-cs-fixer.dist.php";
      addToGitIgnore = mkOpt bool false;
    };
    mago = {
      pkg = mkOpt package pkgs.mago;
      filename = mkOpt str "mago.toml";
    };
    xdebug = {
      env = mkRO phpDebugEnv;
      extraConfig = mkOpt lines "";
    };
    spx = {
      env = mkRO phpSpxEnv;
      extraConfig = mkOpt lines "";
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      assertions = let
        bad = filter (k: !isValidKey k) (attrNames cfg.phpEnv);
        res = filter (k: elem k ["CHIPS_PHP_UNSET_KEYS" "CHIPS_CLI_PHP_UNSET_KEYS"]) (attrNames cfg.phpEnv);
      in [
        {
          assertion = bad == [];
          message = "programs.php.phpEnv invalid keys: ${concatStringsSep ", " bad}";
        }
        {
          assertion = res == [];
          message = "programs.php.phpEnv reserved keys: ${concatStringsSep ", " res}";
        }
      ];
      devShell = {
        env = mapAttrs (_: v: mkOverride 900 (valStr v)) (filterAttrs (_: v: valStr v != "") cfg.phpEnv) // optionalAttrs (cliUnset != [] && !(cfg.phpEnv ? CHIPS_CLI_PHP_UNSET_KEYS)) {CHIPS_CLI_PHP_UNSET_KEYS = mkOverride 900 (concatStringsSep "," cliUnset);};
        pathAdditions = ["${wdPrefix}vendor/bin"];
        contents = [
          (writeBashBin "flamegraph-php" ''${cfg.pkg}/bin/php ${pkgs.flamegraph.src}/stackcollapse-xdebug.php "$1" | ${pkgs.flamegraph}/bin/flamegraph.pl > "$2"'')
          (writeBashBin "php-xdebug" "${cliExports}\nexec ${phpDebugEnv}/bin/php \"$@\"")
          (writeBashBin "php-spx" ''
            ${cliExports}
            export SPX_ENABLED=''${SPX_ENABLED:-1} SPX_REPORT=''${SPX_REPORT:-full}
            exec ${phpSpxEnv}/bin/php "$@"
          '')
          builtPhpEnv
          builtPhpEnv.packages.composer
        ];
        hooks = {
          php-idea-workspace = {
            phase = "files";
            script = ''[ -e ${escapeShellArg "${wdPrefix}.idea/workspace.xml"} ] && [ -e ${escapeShellArg "${wdPrefix}.idea/php.xml"} ] && ${chipsSyncCmd} idea-workspace --manifest ${escapeShellArg "${ideaManifest}"} || true'';
          };
          php-gitignore = mkIf cfg.php-cs-fixer.addToGitIgnore {
            phase = "files";
            script = ''if ex="$(${pkgs.git}/bin/git rev-parse --git-path info/exclude 2>/dev/null)"; then mkdir -p "$(dirname "$ex")"; touch "$ex"; ${pkgs.gnugrep}/bin/grep -Fqx ${escapeShellArg csFile} "$ex" || printf '%s\n' ${escapeShellArg csFile} >> "$ex"; fi'';
          };
          php-unset-env = mkIf (cliUnset != [] || !(cfg.phpEnv ? CHIPS_CLI_PHP_UNSET_KEYS)) {
            phase = "activate";
            when = "always";
            script =
              if cliUnset != []
              then concatMapStringsSep "\n" (k: "unset ${k}") cliUnset
              else "unset CHIPS_CLI_PHP_UNSET_KEYS";
          };
        };
      };
    }
    (mkIf cfg.enableTasks {
      programs.taskfile.enable = mkDefault true;
      programs.taskfile.config.tasks =
        {
          install-composer =
            mkT ["${composerBin} install"] "Install Composer Dependencies" [] []
            // {
              generates = ["vendor/composer/installed.json" "vendor/autoload.php"];
              sources = ["composer.json" "composer.lock"];
            };
          update-composer = mkT ["${composerBin} update"] "Update Composer Dependencies" [] [];
          check-composer =
            mkT ["${composerBin} validate --strict --no-check-all"] "Check Composer Lock File" ["test -f composer.json"] []
            // {
              generates = ["composer.lock"];
              sources = ["composer.json"];
            };
          check.deps = concatMap (n: linters.${n}.chk) cfg.linters ++ ["check-composer"];
          format.deps = concatMap (n: linters.${n}.fmt) cfg.linters;
          install.deps = ["install-composer"];
          update.deps = ["update-composer"];
        }
        // foldl' (acc: n: acc // linters.${n}.tasks) {} cfg.linters;
    })
    (mkIf cfg.enableHooks {programs.lefthook.config = mkMerge ([{pre-push.commands.check-composer = mkHook "composer.{json,lock}" "check-composer" false;}] ++ map (n: linters.${n}.hooks) cfg.linters);})
    (mkIf config.programs.zed.enable (mkMerge [
      {
        programs.zed.settings = {
          languages.PHP.language_servers = ["phpantom" "!intelephense" "!phpactor" "!phpsense" "!phptools" "..."];
          lsp.phpantom.binary.path = "${pkgs.phpantom-lsp}/bin/phpantom_lsp";
        };
        devShell.contents = [pkgs.phpantom-lsp];
      }
      (mkIf (elem "mago" cfg.linters) {
        programs.zed.settings.languages.PHP.formatter.external = {
          command = "${pkgs.writeShellScriptBin "zed-mago" "${optionalString (cfg.workingDirectory != null) "cd ${escapeShellArg cfg.workingDirectory}\n"}exec ${cfg.mago.pkg}/bin/mago \"$@\""}/bin/zed-mago";
          arguments = ["format" "--stdin-input"];
        };
      })
    ]))
  ]);
}
