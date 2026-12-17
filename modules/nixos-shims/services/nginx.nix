{
  pkgs,
  modulesPath,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
in {
  imports = [(modulesPath + "/services/web-servers/nginx/default.nix")];

  options = {
    security = {
      acme.certs = mkOption {
        type = types.attrsOf types.anything;
        default = {};
      };
      pki.caBundle = mkOption {
        type = types.str;
        default = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      };
    };

    networking.enableIPv6 = mkOption {
      type = types.bool;
      default = true;
    };

    users = {
      users = mkOption {
        type = types.lazyAttrsOf types.anything;
        default = {};
      };
      groups = mkOption {
        type = types.lazyAttrsOf types.anything;
        default = {};
      };
    };

    ids = {
      uids.nginx = mkOption {
        type = types.int;
        default = 60;
      };
      gids.nginx = mkOption {
        type = types.int;
        default = 60;
      };
    };

    boot = {
      kernelPackages = mkOption {
        type = types.attrs;
        default = {
          kernel.version = "6.12";
        };
      };
      kernelModules = mkOption {
        type = types.listOf types.str;
        default = [];
      };
    };

    systemd = {
      package = mkOption {
        type = types.package;
        default = pkgs.hello;
      };
      services = mkOption {
        type = types.attrsOf (types.submodule {
          freeformType = types.attrsOf types.anything;
          options = {
            wantedBy = mkOption {
              type = types.listOf types.str;
              default = [];
            };
            before = mkOption {
              type = types.listOf types.str;
              default = [];
            };
            after = mkOption {
              type = types.listOf types.str;
              default = [];
            };
            environment = mkOption {
              type = types.attrsOf types.str;
              default = {};
            };
            serviceConfig = mkOption {
              type = types.attrsOf types.anything;
              default = {};
            };
          };
        });
        default = {};
      };
      tmpfiles.rules = mkOption {
        type = types.listOf types.str;
        default = [];
      };
    };

    services.logrotate.settings = mkOption {
      type = types.lazyAttrsOf types.anything;
      default = {};
    };

    environment.etc = mkOption {
      type = types.lazyAttrsOf types.anything;
      default = {};
    };
  };
}
