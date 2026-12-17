{
  lib,
  config,
  ...
}: let
  inherit (lib) attrValues concatLists concatStringsSep genAttrs listToAttrs mapAttrs mapAttrsToList mkDefault mkIf mkMerge mkOption mkOverride types unique zipAttrs;
  cfg = config.project.profiles;
  metaCfg = config.project.metaProfiles;
  supervisord = "${config.programs.supervisord.output}/bin/supervisord";
  allProfiles = mapAttrs (_: vals: unique (concatLists vals)) (zipAttrs [cfg metaCfg]);
in {
  options = with types; {
    project.profiles = mkOption {
      type = attrsOf (listOf str);
      default = {};
      description = ''
        Named groups of supervisord programs that start and stop together.
        Modules add their programs to a profile; members default to
        `autostart = false` unless explicitly overridden.
        `task dev` boots only the core (non-profile) services; profiles are
        started on demand via `task dev:<profile>`, the admin dashboard,
        or `supervisord ctl`.
      '';
    };
    project.metaProfiles = mkOption {
      type = attrsOf (listOf str);
      default = {};
      internal = true;
      description = ''
        Meta-profile name -> member programs, collected from
        `programs.supervisord.metaProfiles`. Tag programs where they are
        defined instead of setting this directly.
      '';
    };
    programs.supervisord.metaProfiles = mkOption {
      type = attrsOf (listOf str);
      default = {};
      example = {webpack = ["ff-reports"];};
      description = ''
        Program name -> workflows (meta-profiles) it belongs to; declare
        next to the program definition. Meta-profiles overlap freely and
        do not create supervisord groups; each gets `task dev:<name>`
        tasks and a start/stop row on the admin page.
      '';
    };
  };

  config = mkMerge [
    {
      project.metaProfiles = zipAttrs (concatLists (mapAttrsToList
        (name: metas: map (meta: {${meta} = name;}) metas)
        config.programs.supervisord.metaProfiles));
    }
    (mkIf (cfg != {}) {
      programs.supervisord.groups = cfg;
      programs.supervisord.programs = genAttrs (concatLists (attrValues cfg)) (_: {
        autostart = mkOverride 1400 false;
      });
    })
    (mkIf (config.programs.supervisord.enable && (cfg != {} || metaCfg != {})) {
      programs.taskfile.enable = mkDefault true;
      programs.taskfile.config.tasks =
        {
          "dev:status" = {
            desc = "Show status of all supervised programs";
            cmds = ["${supervisord} ctl status"];
          };
        }
        // listToAttrs (concatLists (mapAttrsToList (profile: members: [
            {
              name = "dev:${profile}";
              value = {
                desc = "Start ${profile} profile (${concatStringsSep ", " members})";
                cmds = ["${supervisord} ctl start ${concatStringsSep " " members}"];
              };
            }
            {
              name = "dev:${profile}:stop";
              value = {
                desc = "Stop ${profile} profile";
                cmds = ["${supervisord} ctl stop ${concatStringsSep " " members}"];
              };
            }
          ])
          allProfiles));
    })
  ];
}
