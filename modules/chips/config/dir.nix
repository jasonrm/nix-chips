{
  lib,
  pkgs,
  config,
  options,
  ...
}: let
  inherit (lib) escapeShellArg mapAttrsToList mkIf mkMerge mkOption optionalAttrs optionalString types unique;
  cfg = config.dir;
  ws = config.workspace;
  hasDirs = options ? project && options.project ? directories;
  hasFiles = options ? project && options.project ? files;
  mkOpt = type: default: mkOption {inherit type default;};
in {
  options = with types; {
    dir = {
      project = mkOpt (nullOr str) null;
      data = mkOpt str "${optionalString (cfg.project != null) "${cfg.project}/"}.chips";
      log = mkOpt str "${cfg.data}/logs";
    };
    workspace = {
      root = mkOpt (nullOr str) cfg.project;
      repositories = mkOpt (attrsOf str) {};
      allowJjWorkspaces = mkOpt bool false;
    };
  };
  config = mkMerge [
    {
      assertions = [
        {
          assertion = cfg.project != "/dev/null";
          message = ''dir.project must not be "/dev/null"; use null when unset.'';
        }
      ];
      devShell.allowedProjectDirectories = lib.optionals (ws.allowJjWorkspaces && ws.root != null) (unique (
        ["${builtins.dirOf ws.root}/.jj-workspaces" "${ws.root}/.jj-workspaces"]
        ++ mapAttrsToList (_: rel: "${ws.root}${optionalString (rel != "." && rel != "") "/${rel}"}/.jj-workspaces") ws.repositories
      ));
    }
    (mkIf (cfg.project != null) {
      devShell.env = {
        NIX_CHIPS_DIR_PROJECT = cfg.project;
        NIX_CHIPS_DIR_DATA = cfg.data;
        NIX_CHIPS_DIR_LOG = cfg.log;
      };
    })
    (optionalAttrs hasDirs (mkIf (cfg.project != null) {
      project.directories = {
        "${cfg.data}".mode = "0755";
        "${cfg.log}".mode = "0755";
      };
    }))
    (optionalAttrs hasFiles (mkIf (cfg.project != null) {
      project.files.".gitignore" = {
        base = "data";
        strategy = "copy";
        text = "*\n";
      };
    }))
    (mkIf (cfg.project != null && (!hasDirs || !hasFiles)) {
      devShell.hooks.dir-init = {
        phase = "dirs";
        script =
          optionalString (!hasDirs) "${pkgs.coreutils}/bin/mkdir -p -m 0755 ${escapeShellArg cfg.data} ${escapeShellArg cfg.log}\n"
          + optionalString (!hasFiles) "${pkgs.coreutils}/bin/mkdir -p -m 0755 ${escapeShellArg cfg.data}\nprintf '*\\n' > ${escapeShellArg "${cfg.data}/.gitignore"}\n";
      };
    })
  ];
}
