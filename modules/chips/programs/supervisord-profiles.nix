{
  lib,
  config,
  ...
}: let
  inherit (lib) attrValues concatLists concatStringsSep genAttrs listToAttrs mapAttrs mapAttrsToList mkDefault mkIf mkMerge mkOption mkOverride types unique zipAttrs;
  cfg = config.project.profiles;
  metaCfg = config.project.metaProfiles;
  sup = "${config.programs.supervisord.output}/bin/supervisord";
  allProfiles = mapAttrs (_: vals: unique (concatLists vals)) (zipAttrs [cfg metaCfg]);
  mkOpt = type: default: mkOption {inherit type default;};
in {
  options = with types; {
    project.profiles = mkOpt (attrsOf (listOf str)) {};
    project.metaProfiles = mkOption {
      type = attrsOf (listOf str);
      default = {};
      internal = true;
    };
    programs.supervisord.metaProfiles = mkOpt (attrsOf (listOf str)) {};
  };

  config = mkMerge [
    {
      project.metaProfiles = zipAttrs (concatLists (mapAttrsToList (n: ms: map (m: {${m} = n;}) ms) config.programs.supervisord.metaProfiles));
    }
    (mkIf (cfg != {}) {
      programs.supervisord.groups = cfg;
      programs.supervisord.programs = genAttrs (concatLists (attrValues cfg)) (_: {autostart = mkOverride 1400 false;});
    })
    (mkIf (config.programs.supervisord.enable && (cfg != {} || metaCfg != {})) {
      programs.taskfile.enable = mkDefault true;
      programs.taskfile.config.tasks =
        {
          "dev:status" = {
            desc = "Show status of all supervised programs";
            cmds = ["${sup} ctl status"];
          };
        }
        // listToAttrs (concatLists (mapAttrsToList (p: ms: [
            {
              name = "dev:${p}";
              value = {
                desc = "Start ${p} profile (${concatStringsSep ", " ms})";
                cmds = ["${sup} ctl start ${concatStringsSep " " ms}"];
              };
            }
            {
              name = "dev:${p}:stop";
              value = {
                desc = "Stop ${p} profile";
                cmds = ["${sup} ctl stop ${concatStringsSep " " ms}"];
              };
            }
          ])
          allProfiles));
    })
  ];
}
