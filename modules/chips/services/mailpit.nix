{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) getExe mkEnableOption mkIf mkOption types;

  cfg = config.services.mailpit;
in {
  options.services.mailpit = with types; {
    enable = mkEnableOption "Mailpit";
    package = mkOption {
      type = package;
      default = pkgs.mailpit;
      description = "Mailpit package to run.";
    };
    bindAddress = mkOption {
      type = str;
      default = config.project.address;
      description = "Address Mailpit SMTP and HTTP servers bind to.";
    };
    smtpPort = mkOption {
      type = port;
      default = config.ports.mailpitSmtp;
      description = "SMTP listen port.";
    };
    httpPort = mkOption {
      type = port;
      default = config.ports.mailpitHttp;
      description = "HTTP UI/API listen port.";
    };
    hostname = mkOption {
      type = str;
      default = "mail.${config.project.domainSuffix}";
      description = "Hostname routed to the Mailpit web UI.";
    };
  };

  config = mkIf cfg.enable {
    services.managed.mailpit = {
      enable = true;
      command = "${getExe cfg.package} --smtp ${cfg.bindAddress}:${toString cfg.smtpPort} --listen ${cfg.bindAddress}:${toString cfg.httpPort}";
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
