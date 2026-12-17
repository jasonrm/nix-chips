{lib, ...}: let
  inherit (lib) mkEnableOption mkOption types;
in {
  options.services.managed = mkOption {
    type = types.attrsOf (types.submodule ({
      name,
      config,
      ...
    }: {
      options = with types; {
        enable = mkEnableOption "managed service ${name}";
        command = mkOption {
          type = nullOr (either str (listOf str));
          default = null;
        };
        workingDirectory = mkOption {
          type = nullOr str;
          default = null;
        };
        env = mkOption {
          type = attrsOf str;
          default = {};
        };
        envFiles = mkOption {
          type = listOf (either path str);
          default = [];
        };
        dirs = mkOption {
          type = attrsOf (submodule {
            options.mode = mkOption {
              type = str;
              default = "0755";
            };
          });
          default = {};
        };
        ports = mkOption {
          type = attrsOf port;
          default = {};
        };
        readiness = mkOption {
          type = nullOr (submodule {
            options = {
              tcp = mkOption {
                type = nullOr str;
                default = null;
              };
              http = mkOption {
                type = nullOr str;
                default = null;
              };
              cmd = mkOption {
                type = nullOr str;
                default = null;
              };
              timeout = mkOption {
                type = str;
                default = "120s";
              };
            };
          });
          default = null;
        };
        dependsOn = mkOption {
          type = listOf str;
          default = [];
        };
        restartPolicy = mkOption {
          type = nullOr (submodule {
            options = {
              maxRestarts = mkOption {
                type = ints.positive;
                default = 3;
              };
              windowSeconds = mkOption {
                type = ints.positive;
                default = 60;
              };
              pauseSeconds = mkOption {
                type = ints.unsigned;
                default = 5;
              };
            };
          });
          default = null;
        };
        profiles = mkOption {
          type = listOf str;
          default = [];
        };
        autostart = mkOption {
          type = bool;
          default = config.profiles == [];
        };
        routes = mkOption {
          type = listOf (submodule {
            options = {
              subdomain = mkOption {
                type = nullOr str;
                default = null;
              };
              host = mkOption {
                type = nullOr str;
                default = null;
              };
              port = mkOption {
                type = either str types.port;
              };
              protocol = mkOption {
                type = enum ["http" "https" "tcp"];
                default = "http";
              };
              match = {
                header = mkOption {
                  type = attrsOf str;
                  default = {};
                };
                cookie = mkOption {
                  type = attrsOf str;
                  default = {};
                };
                pathPrefix = mkOption {
                  type = nullOr str;
                  default = null;
                };
              };
              responseHeaders = mkOption {
                type = attrsOf str;
                default = {};
              };
              backendExtraConfig = mkOption {
                type = lines;
                default = "";
              };
              adminLink = mkOption {
                type = nullOr (either bool (submodule {
                  options = {
                    name = mkOption {type = str;};
                    path = mkOption {
                      type = str;
                      default = "/";
                    };
                  };
                }));
                default = null;
              };
            };
          });
          default = [];
        };
        runtimeEnv = mkOption {
          type = attrsOf str;
          default = {};
        };
        supervisord = mkOption {
          type = attrs;
          default = {};
        };
      };
    }));
    default = {};
  };
}
