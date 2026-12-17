{
  pkgs,
  lib,
  config,
  ...
}: let
  inherit (lib) escapeShellArg mkDefault mkEnableOption mkIf mkOption optional optionalString types;
  cfg = config.programs.jujutsu;

  format = pkgs.formats.toml {};
  settingsFile = format.generate "jujutsu-config.toml" cfg.settings;
  jjuiSettingsFile = format.generate "jjui-config.toml" cfg.jjui.settings;

  workspaceRoot =
    if config.workspace.root != null && config.workspace.root != "/dev/null"
    then config.workspace.root
    else null;
in {
  options.programs.jujutsu = with types; {
    enable = mkEnableOption "Jujutsu support";

    pkg = mkOption {
      type = package;
      default = pkgs.jujutsu;
      description = "Jujutsu package provisioned in the devShell.";
    };

    settings = mkOption {
      type = format.type;
      default = {};
      description = "Project-level Jujutsu configuration written to .jj/repo/conf.d/50-chips.toml.";
    };

    enableFormatting = mkOption {
      type = bool;
      default = true;
      description = "Enable formatting fix tools.";
    };

    jjui = {
      enable = mkEnableOption "jjui TUI and .jjui/config.toml support";
      pkg = mkOption {
        type = package;
        default = pkgs.jjui;
        description = "jjui package provisioned in the devShell.";
      };
      targets = mkOption {
        type = listOf str;
        default = ["."];
        description = "Relative target directories receiving .jjui/config.toml via project.files.";
      };
      settings = mkOption {
        type = format.type;
        default = {};
        description = "TOML configuration written to .jjui/config.toml.";
      };
    };
  };

  config = mkIf cfg.enable {
    programs.jujutsu.settings = {
      "$schema" = mkDefault "https://jj-vcs.github.io/jj/latest/config-schema.json";
      revset-aliases."trunk()" = mkDefault "master@origin";
      fix.tools = mkIf cfg.enableFormatting {
        "format-nix" = {
          command = [
            "${pkgs.alejandra}/bin/alejandra"
            "--quiet"
          ];
          patterns = ["glob:'**/*.nix'"];
        };
        "format-json" = {
          command = [
            "${pkgs.jq}/bin/jq"
            "--indent"
            "2"
            "."
          ];
          patterns = ["glob:'**/*.json'"];
        };
      };
    };

    project.files.".jjui/config.toml" = mkIf (cfg.jjui.enable && cfg.jjui.settings != {} && cfg.jjui.targets != []) {
      inherit (cfg.jjui) targets;
      strategy = "merge";
      format = "toml";
      source = jjuiSettingsFile;
    };

    devShell = {
      contents = [cfg.pkg] ++ optional cfg.jjui.enable cfg.jjui.pkg;
      hooks.jujutsu = {
        phase = "files";
        script = ''
          jj_base=""
          if [ -e .jj/repo ]; then
            jj_base="."
          ${optionalString (workspaceRoot != null) ''
            elif [ -e ${escapeShellArg "${workspaceRoot}/.jj/repo"} ]; then
              jj_base=${escapeShellArg workspaceRoot}
          ''}
          fi
          if [ -n "$jj_base" ]; then
            jj_repo=""
            if [ -d "$jj_base/.jj/repo" ]; then
              jj_repo="$jj_base/.jj/repo"
            elif [ -f "$jj_base/.jj/repo" ]; then
              jj_repo="$(cat "$jj_base/.jj/repo")"
              case "$jj_repo" in
                /*) ;;
                *) jj_repo="$jj_base/.jj/$jj_repo" ;;
              esac
            fi
            if [ -n "$jj_repo" ] && [ -d "$jj_repo" ]; then
              mkdir -p "$jj_repo/conf.d"
              ln -sf ${escapeShellArg "${settingsFile}"} "$jj_repo/conf.d/50-chips.toml"
            fi
          fi
        '';
      };
    };
  };
}
