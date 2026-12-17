{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (lib) escapeShellArg filterAttrs mkDefault mkEnableOption mkIf mkOption optionalString types;
  cfg = config.programs.lefthook;

  yamlFormat = pkgs.formats.yaml {};

  pruneCommand = c: filterAttrs (_: v: v != null) c;

  pruneHook = hook: let
    cleaned = filterAttrs (_: v: v != null) hook;
    cmds = filterAttrs (_: c: c.run != null) (hook.commands or {});
  in
    cleaned
    // {
      commands = lib.mapAttrs (_: pruneCommand) cmds;
    };

  prunedConfig =
    cfg.config
    // {
      pre-commit = pruneHook cfg.config.pre-commit;
      pre-push = pruneHook cfg.config.pre-push;
    };

  leftHookConfigFile = yamlFormat.generate "lefthook.yml" prunedConfig;

  lefthookCommand = with types; {
    options = {
      glob = mkOption {
        type = nullOr str;
        default = null;
      };
      run = mkOption {
        type = nullOr str;
        default = null;
      };
      skip = mkOption {
        type = bool;
        default = false;
      };
      root = mkOption {
        type = nullOr str;
        default = null;
      };
      stage_fixed = mkOption {
        type = bool;
        default = false;
      };
    };
  };

  lefthookConfig = with types; {
    options = {
      commands = mkOption {
        type = nullOr (attrsOf (submodule lefthookCommand));
        default = {};
      };
      parallel = mkOption {
        type = nullOr bool;
        default = null;
      };
      piped = mkOption {
        type = nullOr bool;
        default = null;
      };
    };
  };

  lefthookGlobalConfig = with types; {
    options = {
      skip_output = mkOption {
        type = listOf str;
        default = [];
      };
      pre-commit = mkOption {
        type = submodule lefthookConfig;
        default = {};
      };
      pre-push = mkOption {
        type = submodule lefthookConfig;
        default = {};
      };
    };
  };
in {
  options.programs.lefthook = with types; {
    enable = mkEnableOption "lefthook support";
    config = mkOption {
      type = submodule lefthookGlobalConfig;
      default = {};
    };
    filename = mkOption {
      type = str;
      default = "lefthook.yml";
    };
    addToGitIgnore = mkOption {
      type = bool;
      default = false;
    };
  };

  config = mkIf cfg.enable {
    programs.taskfile.enable = mkDefault true;
    programs.taskfile.config.tasks = {
      check-unresolved-conflicts = {
        desc = "Check For Unresolved Git Conflicts";
        cmds = [
          ''
            if ${pkgs.jujutsu}/bin/jj root >/dev/null 2>&1; then
              if ${pkgs.jujutsu}/bin/jj resolve --list 2>/dev/null | ${pkgs.gnugrep}/bin/grep -q .; then
                exit 1
              fi
            else
              ! ${pkgs.ripgrep}/bin/rg "^(<{7}|>{7})( |$)" --with-filename --count {{.CLI_ARGS | default "."}}
            fi
          ''
        ];
      };
      check-gitleaks-detect = {
        desc = "Check For Secrets In Git History";
        cmds = [
          ''
            if [ -f gitleaks-report.json ]; then
              exec ${pkgs.gitleaks}/bin/gitleaks --baseline-path gitleaks-report.json detect -v
            else
              exec ${pkgs.gitleaks}/bin/gitleaks detect -v
            fi
          ''
        ];
      };
      check-gitleaks-protect = {
        desc = "Check For Secrets In Staged Changes";
        cmds = [
          ''
            if [ -f gitleaks-report.json ]; then
              exec ${pkgs.gitleaks}/bin/gitleaks --baseline-path gitleaks-report.json protect --staged -v
            else
              exec ${pkgs.gitleaks}/bin/gitleaks protect --staged -v
            fi
          ''
        ];
      };

      check = {
        deps = ["check-unresolved-conflicts"];
      };
    };

    programs.lefthook.config = {
      skip_output = [
        "meta"
        "execution"
        "execution_out"
      ];
      pre-commit = {
        commands = {
          format-nix = {
            glob = mkDefault "*.nix";
            run = mkDefault "${pkgs.go-task}/bin/task format-nix -- {staged_files}";
            stage_fixed = true;
          };
          jpegtran = {
            glob = mkDefault "*.{jpg,jpeg}";
            run = mkDefault ''
              for FILE in {staged_files}; do
                tmp="$(${pkgs.coreutils}/bin/mktemp "$FILE.XXXXXX")"
                if ${pkgs.libjpeg}/bin/jpegtran -copy none -optimize -progressive -outfile "$tmp" "$FILE"; then
                  ${pkgs.coreutils}/bin/mv "$tmp" "$FILE"
                else
                  ${pkgs.coreutils}/bin/rm -f "$tmp"
                  exit 1
                fi
              done
            '';
            stage_fixed = true;
          };
          oxipng = {
            glob = mkDefault "*.png";
            run = mkDefault "${pkgs.oxipng}/bin/oxipng -o 3 -i 0 --strip safe {staged_files}";
            stage_fixed = true;
          };
          format-json = {
            glob = mkDefault "*.json";
            run = mkDefault "${pkgs.go-task}/bin/task format-json -- {staged_files}";
            stage_fixed = true;
          };
          check-unresolved-conflicts = {
            run = mkDefault "${pkgs.go-task}/bin/task check-unresolved-conflicts -- {staged_files}";
          };
          check-gitleaks-protect = {
            run = mkDefault "${pkgs.go-task}/bin/task check-gitleaks-protect";
          };
        };
        parallel = mkDefault false;
        piped = mkDefault true;
      };
      pre-push = {
        commands = {
          check-gitleaks-detect = {
            run = mkDefault "${pkgs.go-task}/bin/task check-gitleaks-detect";
          };
        };
        parallel = mkDefault true;
      };
    };

    devShell = {
      contents = [pkgs.lefthook];
      hooks.lefthook = {
        phase = "files";
        script =
          ''
            git_hooks_dir="$(${pkgs.git}/bin/git rev-parse --git-path hooks 2>/dev/null || true)"
            if [ "$(readlink ${escapeShellArg cfg.filename} 2>/dev/null || true)" != ${escapeShellArg "${leftHookConfigFile}"} ] || { [ -n "$git_hooks_dir" ] && [ ! -e "$git_hooks_dir/pre-commit" ]; }; then
              ln -sf ${escapeShellArg "${leftHookConfigFile}"} ${escapeShellArg cfg.filename}
              if ${pkgs.git}/bin/git rev-parse --git-dir >/dev/null 2>&1; then
                ${pkgs.lefthook}/bin/lefthook install
              fi
            fi
          ''
          + optionalString cfg.addToGitIgnore ''
            if exclude_file="$(${pkgs.git}/bin/git rev-parse --git-path info/exclude 2>/dev/null)"; then
              mkdir -p "$(dirname "$exclude_file")"
              touch "$exclude_file"
              if ! ${pkgs.gnugrep}/bin/grep -Fqx ${escapeShellArg cfg.filename} "$exclude_file"; then
                printf '%s\n' ${escapeShellArg cfg.filename} >> "$exclude_file"
              fi
            fi
          '';
      };
    };
  };
}
