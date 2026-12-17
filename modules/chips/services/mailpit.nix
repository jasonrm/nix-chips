{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkEnableOption mkOption types;
in {
  options.services.mailpit = with types; {
    enable = mkEnableOption "Mailpit";
    package = mkOption {
      type = package;
      default = pkgs.mailpit;
    };
    bindAddress = mkOption {
      type = str;
      default = config.project.address;
    };
    smtpPort = mkOption {
      type = port;
      default = config.ports.mailpitSmtp;
    };
    httpPort = mkOption {
      type = port;
      default = config.ports.mailpitHttp;
    };
    hostname = mkOption {
      type = str;
      default = "mailpit.${config.project.domainSuffix}";
    };
  };
}
