{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (import ./_helpers.nix lib) opt;
  cfg = config.services.mailpit;
in {
  options.services.mailpit = with lib.types; {
    enable = lib.mkEnableOption "Mailpit";
    package = opt package pkgs.mailpit;
    bindAddress = opt str config.project.address;
    smtpPort = opt port config.ports.mailpitSmtp;
    httpPort = opt port config.ports.mailpitHttp;
    hostname = opt str "mail.${config.project.domainSuffix}";
  };
  config = lib.mkIf cfg.enable {
    services.managed.mailpit = {
      enable = true;
      command = "${lib.getExe cfg.package} --smtp ${cfg.bindAddress}:${toString cfg.smtpPort} --listen ${cfg.bindAddress}:${toString cfg.httpPort}";
      ports = {
        smtp = cfg.smtpPort;
        http = cfg.httpPort;
      };
      readiness.tcp = "${cfg.bindAddress}:${toString cfg.smtpPort}";
      routes = [
        {
          host = cfg.hostname;
          port = "http";
          adminLink = true;
        }
      ];
      runtimeEnv = {
        MAIL_HOST = cfg.bindAddress;
        MAIL_PORT = toString cfg.smtpPort;
        MAIL_MAILER = "smtp";
      };
    };
    devShell.contents = [cfg.package];
  };
}
