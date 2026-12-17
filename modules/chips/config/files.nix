{lib, ...}: let
  inherit (lib) mkOption types;
in {
  options.project = with types; {
    directories = mkOption {
      type = attrsOf (submodule {
        options.mode = mkOption {
          type = str;
          default = "0755";
        };
      });
      default = {};
    };

    shims = mkOption {
      type = attrsOf (either package path);
      default = {};
    };

    files = mkOption {
      type = attrsOf (submodule {
        options = {
          base = mkOption {
            type = enum ["project" "data"];
            default = "project";
          };
          targets = mkOption {
            type = listOf str;
            default = ["."];
          };
          strategy = mkOption {
            type = enum ["symlink" "copy" "merge" "jsonPatch" "dirSync"];
          };
          format = mkOption {
            type = enum ["raw" "json" "jsonc" "toml" "yaml"];
            default = "raw";
          };
          source = mkOption {
            type = nullOr (either path package);
            default = null;
          };
          text = mkOption {
            type = nullOr lines;
            default = null;
          };
          patch = mkOption {
            type = nullOr attrs;
            default = null;
          };
          mode = mkOption {
            type = nullOr str;
            default = null;
          };
          backup = mkOption {
            type = enum ["dataDir" "sibling" "none"];
            default = "dataDir";
          };
          gitIgnore = mkOption {
            type = bool;
            default = false;
          };
          onError = mkOption {
            type = enum ["fail" "warn"];
            default = "fail";
          };
        };
      });
      default = {};
    };

    retireFiles = mkOption {
      type = listOf (submodule {
        options = {
          path = mkOption {type = str;};
          sha256 = mkOption {type = strMatching "[0-9a-fA-F]{64}";};
        };
      });
      default = [];
    };
  };
}
