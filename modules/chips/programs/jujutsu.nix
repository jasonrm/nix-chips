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
  wsRoot =
    if config.workspace.root != null && config.workspace.root != "/dev/null"
    then config.workspace.root
    else null;
  mkOpt = type: default: mkOption {inherit type default;};
in {
  options.programs.jujutsu = with types; {
    enable = mkEnableOption "Jujutsu support";
    pkg = mkOpt package pkgs.jujutsu;
    settings = mkOpt format.type {};
    enableFormatting = mkOpt bool true;
    jjui = {
      enable = mkEnableOption "jjui TUI";
      pkg = mkOpt package pkgs.jjui;
      targets = mkOpt (listOf str) ["."];
      settings = mkOpt format.type {};
    };
  };

  config = mkIf cfg.enable {
    programs.jujutsu.settings = {
      "$schema" = mkDefault "https://jj-vcs.github.io/jj/latest/config-schema.json";
      revset-aliases."trunk()" = mkDefault "master@origin";
      fix.tools = mkIf cfg.enableFormatting {
        format-nix = {
          command = ["${pkgs.alejandra}/bin/alejandra" "--quiet"];
          patterns = ["glob:'**/*.nix'"];
        };
        format-json = {
          command = ["${pkgs.jq}/bin/jq" "--indent" "2" "."];
          patterns = ["glob:'**/*.json'"];
        };
      };
    };
    project.files.".jjui/config.toml" = mkIf (cfg.jjui.enable && cfg.jjui.settings != {} && cfg.jjui.targets != []) {
      inherit (cfg.jjui) targets;
      strategy = "merge";
      format = "toml";
      source = format.generate "jjui-config.toml" cfg.jjui.settings;
    };
    devShell = {
      contents = [cfg.pkg] ++ optional cfg.jjui.enable cfg.jjui.pkg;
      hooks.jujutsu = {
        phase = "files";
        script = ''
          jj_base=""
          if [ -e .jj/repo ]; then jj_base="."${optionalString (wsRoot != null) "; elif [ -e ${escapeShellArg "${wsRoot}/.jj/repo"} ]; then jj_base=${escapeShellArg wsRoot}"}; fi
          if [ -n "$jj_base" ]; then
            jj_repo="$jj_base/.jj/repo"
            if [ -f "$jj_repo" ]; then jj_repo="$(cat "$jj_repo")"; case "$jj_repo" in /*) ;; *) jj_repo="$jj_base/.jj/$jj_repo" ;; esac; fi
            if [ -d "$jj_repo" ]; then mkdir -p "$jj_repo/conf.d"; ln -sf ${escapeShellArg "${settingsFile}"} "$jj_repo/conf.d/50-chips.toml"; fi
          fi
        '';
      };
    };
  };
}
