{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (lib) escapeShellArg filterAttrs mapAttrs mkDefault mkEnableOption mkIf mkOption optionalString types;
  cfg = config.programs.lefthook;
  yamlFormat = pkgs.formats.yaml {};
  mkOpt = type: default: mkOption {inherit type default;};
  pruneHook = h: filterAttrs (_: v: v != null) h // {commands = mapAttrs (_: filterAttrs (_: v: v != null)) (filterAttrs (_: c: c.run != null) (h.commands or {}));};
  cfgFile = yamlFormat.generate "lefthook.yml" (cfg.config
    // {
      pre-commit = pruneHook cfg.config.pre-commit;
      pre-push = pruneHook cfg.config.pre-push;
    });
  hookSub = with types;
    submodule {
      options = {
        commands = mkOpt (nullOr (attrsOf (submodule {
          options = {
            glob = mkOpt (nullOr str) null;
            run = mkOpt (nullOr str) null;
            skip = mkOpt bool false;
            root = mkOpt (nullOr str) null;
            stage_fixed = mkOpt bool false;
          };
        }))) {};
        parallel = mkOpt (nullOr bool) null;
        piped = mkOpt (nullOr bool) null;
      };
    };
  gitleaks = sub: ''if [ -f gitleaks-report.json ]; then exec ${pkgs.gitleaks}/bin/gitleaks --baseline-path gitleaks-report.json ${sub}; else exec ${pkgs.gitleaks}/bin/gitleaks ${sub}; fi'';
  task = "${pkgs.go-task}/bin/task";
  mkFmt = glob: run: {
    glob = mkDefault glob;
    run = mkDefault run;
    stage_fixed = true;
  };
in {
  options.programs.lefthook = with types; {
    enable = mkEnableOption "lefthook support";
    config = mkOpt (submodule {
      options = {
        skip_output = mkOpt (listOf str) [];
        pre-commit = mkOpt hookSub {};
        pre-push = mkOpt hookSub {};
      };
    }) {};
    filename = mkOpt str "lefthook.yml";
    addToGitIgnore = mkOpt bool false;
  };

  config = mkIf cfg.enable {
    programs.taskfile.enable = mkDefault true;
    programs.taskfile.config.tasks = {
      check-unresolved-conflicts = {
        desc = "Check For Unresolved Git Conflicts";
        cmds = [''if ${pkgs.jujutsu}/bin/jj root >/dev/null 2>&1; then ! ${pkgs.jujutsu}/bin/jj resolve --list 2>/dev/null | ${pkgs.gnugrep}/bin/grep -q .; else ! ${pkgs.ripgrep}/bin/rg "^(<{7}|>{7})( |$)" --with-filename --count {{.CLI_ARGS | default "."}}; fi''];
      };
      check-gitleaks-detect = {
        desc = "Check For Secrets In Git History";
        cmds = [(gitleaks "detect -v")];
      };
      check-gitleaks-protect = {
        desc = "Check For Secrets In Staged Changes";
        cmds = [(gitleaks "protect --staged -v")];
      };
      check.deps = ["check-unresolved-conflicts"];
    };
    programs.lefthook.config = {
      skip_output = ["meta" "execution" "execution_out"];
      pre-commit = {
        parallel = mkDefault false;
        piped = mkDefault true;
        commands = {
          format-nix = mkFmt "*.nix" "${task} format-nix -- {staged_files}";
          jpegtran = mkFmt "*.{jpg,jpeg}" ''for F in {staged_files}; do tmp="$(${pkgs.coreutils}/bin/mktemp "$F.XXXXXX")"; if ${pkgs.libjpeg}/bin/jpegtran -copy none -optimize -progressive -outfile "$tmp" "$F"; then ${pkgs.coreutils}/bin/mv "$tmp" "$F"; else ${pkgs.coreutils}/bin/rm -f "$tmp"; exit 1; fi; done'';
          oxipng = mkFmt "*.png" "${pkgs.oxipng}/bin/oxipng -o 3 -i 0 --strip safe {staged_files}";
          format-json = mkFmt "*.json" "${task} format-json -- {staged_files}";
          check-unresolved-conflicts.run = mkDefault "${task} check-unresolved-conflicts -- {staged_files}";
          check-gitleaks-protect.run = mkDefault "${task} check-gitleaks-protect";
        };
      };
      pre-push = {
        parallel = mkDefault true;
        commands.check-gitleaks-detect.run = mkDefault "${task} check-gitleaks-detect";
      };
    };
    devShell = {
      contents = [pkgs.lefthook];
      hooks.lefthook = {
        phase = "files";
        script =
          ''
            git_hooks_dir="$(${pkgs.git}/bin/git rev-parse --git-path hooks 2>/dev/null || true)"
            if [ "$(readlink ${escapeShellArg cfg.filename} 2>/dev/null || true)" != ${escapeShellArg "${cfgFile}"} ] || { [ -n "$git_hooks_dir" ] && [ ! -e "$git_hooks_dir/pre-commit" ]; }; then
              ln -sf ${escapeShellArg "${cfgFile}"} ${escapeShellArg cfg.filename}
              ${pkgs.git}/bin/git rev-parse --git-dir >/dev/null 2>&1 && ${pkgs.lefthook}/bin/lefthook install || true
            fi
          ''
          + optionalString cfg.addToGitIgnore ''
            if ex="$(${pkgs.git}/bin/git rev-parse --git-path info/exclude 2>/dev/null)"; then
              mkdir -p "$(dirname "$ex")"; touch "$ex"
              ${pkgs.gnugrep}/bin/grep -Fqx ${escapeShellArg cfg.filename} "$ex" || printf '%s\n' ${escapeShellArg cfg.filename} >> "$ex"
            fi
          '';
      };
    };
  };
}
