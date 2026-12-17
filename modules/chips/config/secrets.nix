{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkEnableOption mkOption types;
in {
  options.secrets = with types; {
    enable = mkEnableOption "first-class encrypted secrets management";

    destinationDirectory = mkOption {
      type = str;
      default = "${config.dir.data}/secrets";
    };

    sources = mkOption {
      type = attrsOf path;
      default = {};
    };

    decryptCommand = mkOption {
      type = nullOr str;
      default = null;
    };

    collections = mkOption {
      type = attrsOf (submodule {
        options = {
          source = mkOption {type = str;};
          export = mkOption {
            type = bool;
            default = false;
          };
          requiredKeys = mkOption {
            type = listOf str;
            default = [];
          };
          optionalKeyGroups = mkOption {
            type = listOf (listOf str);
            default = [];
          };
          recipients = mkOption {
            type = listOf str;
            default = [];
          };
        };
      });
      default = {};
    };

    composedEnv = mkOption {
      type = attrsOf (submodule {
        options = {
          dest = mkOption {type = str;};
          baseFile = mkOption {
            type = nullOr str;
            default = null;
          };
          basePath = mkOption {
            type = nullOr path;
            default = null;
          };
          bindings = mkOption {
            type = attrsOf (submodule {
              options = {
                from = mkOption {type = str;};
                key = mkOption {type = strMatching "[A-Za-z_][A-Za-z0-9_]*";};
                optional = mkOption {
                  type = bool;
                  default = false;
                };
              };
            });
            default = {};
          };
          mode = mkOption {
            type = str;
            default = "0600";
          };
        };
      });
      default = {};
    };

    sourceTree = mkOption {
      type = package;
      readOnly = true;
    };
  };

  config.secrets.sourceTree = pkgs.linkFarm "secrets-source-tree-stub" [];
}
