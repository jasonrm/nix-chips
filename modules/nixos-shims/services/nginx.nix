{
  pkgs,
  modulesPath,
  lib,
  ...
}: let
  opt = type: default: lib.mkOption {inherit type default;};
in {
  imports = [(modulesPath + "/services/web-servers/nginx/default.nix")];
  options = with lib.types; {
    security = {
      acme.certs = opt (attrsOf anything) {};
      pki.caBundle = opt str "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
    };
    networking.enableIPv6 = opt bool true;
    users = {
      users = opt (lazyAttrsOf anything) {};
      groups = opt (lazyAttrsOf anything) {};
    };
    ids = {
      uids.nginx = opt int 60;
      gids.nginx = opt int 60;
    };
    boot = {
      kernelPackages = opt attrs {kernel.version = "6.12";};
      kernelModules = opt (listOf str) [];
    };
    systemd = {
      package = opt package pkgs.hello;
      tmpfiles.rules = opt (listOf str) [];
      services = opt (attrsOf (submodule {
        freeformType = attrsOf anything;
        options = {
          wantedBy = opt (listOf str) [];
          before = opt (listOf str) [];
          after = opt (listOf str) [];
          environment = opt (attrsOf str) {};
          serviceConfig = opt (attrsOf anything) {};
        };
      })) {};
    };
    services.logrotate.settings = opt (lazyAttrsOf anything) {};
    environment.etc = opt (lazyAttrsOf anything) {};
  };
}
