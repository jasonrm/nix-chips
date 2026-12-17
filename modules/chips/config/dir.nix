{
  lib,
  pkgs,
  config,
  options,
  ...
}: let
  inherit (lib) mapAttrsToList mkIf mkMerge mkOption optionalAttrs optionalString types unique;
  cfg = config.dir;
  wsCfg = config.workspace;

  hasProjectDirs = options ? project && options.project ? directories;
  hasProjectFiles = options ? project && options.project ? files;

  jjWorkspaceDirs =
    if wsCfg.allowJjWorkspaces && wsCfg.root != null
    then
      unique (
        [
          "${builtins.dirOf wsCfg.root}/.jj-workspaces"
          "${wsCfg.root}/.jj-workspaces"
        ]
        ++ mapAttrsToList (
          _: rel:
            if rel == "." || rel == ""
            then "${wsCfg.root}/.jj-workspaces"
            else "${wsCfg.root}/${rel}/.jj-workspaces"
        )
        wsCfg.repositories
      )
    else [];
in {
  imports = [];

  options = with types; {
    dir = {
      project = mkOption {
        type = nullOr str;
        default = null;
        description = "Absolute path to the project root directory, or null for bare shells.";
      };

      data = mkOption {
        type = str;
        default =
          if cfg.project != null
          then "${cfg.project}/.chips"
          else ".chips";
        description = "Directory for mutable nix-chips runtime state, stamps, and backups.";
      };

      log = mkOption {
        type = str;
        default = "${cfg.data}/logs";
        description = "Directory for service and process logs.";
      };
    };

    workspace = {
      root = mkOption {
        type = nullOr str;
        default = cfg.project;
        description = "Root directory for multi-repository workspaces.";
      };

      repositories = mkOption {
        type = attrsOf str;
        default = {};
        description = "Map of logical repository names to workspace-relative paths.";
      };

      allowJjWorkspaces = mkOption {
        type = bool;
        default = false;
        description = "Automatically allow sibling .jj-workspaces directories in devShell.allowedProjectDirectories.";
      };
    };
  };

  config = mkMerge [
    {
      assertions = [
        {
          assertion = cfg.project != "/dev/null";
          message = ''dir.project must not be "/dev/null"; use null (the default) when no project directory is set.'';
        }
      ];

      devShell.allowedProjectDirectories = jjWorkspaceDirs;
    }
    (mkIf (cfg.project != null) (mkMerge [
      {
        devShell.env = {
          NIX_CHIPS_DIR_PROJECT = cfg.project;
          NIX_CHIPS_DIR_DATA = cfg.data;
          NIX_CHIPS_DIR_LOG = cfg.log;
        };
      }
      (optionalAttrs hasProjectDirs {
        project.directories = {
          "${cfg.data}" = {mode = "0755";};
          "${cfg.log}" = {mode = "0755";};
        };
      })
      (optionalAttrs hasProjectFiles {
        project.files.".gitignore" = {
          base = "data";
          strategy = "copy";
          text = "*\n";
        };
      })
      (optionalAttrs (!hasProjectDirs || !hasProjectFiles) {
        devShell.hooks.dir-init = {
          phase = "dirs";
          script =
            optionalString (!hasProjectDirs) ''
              ${pkgs.coreutils}/bin/mkdir -p -m 0755 ${lib.escapeShellArg cfg.data} ${lib.escapeShellArg cfg.log}
            ''
            + optionalString (!hasProjectFiles) ''
              ${pkgs.coreutils}/bin/mkdir -p -m 0755 ${lib.escapeShellArg cfg.data}
              printf '*\n' > ${lib.escapeShellArg "${cfg.data}/.gitignore"}
            '';
        };
      })
    ]))
  ];
}
