{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (lib) mkOption mapAttrs types;

  defaults = {
    supervisord = 9001;

    nginx = 8080;
    traefik = 8081;
    mysql = 3306;

    redis = 6379;
    memcached = 11211;

    mailpitSmtp = 1025;
    mailpitHttp = 8025;

    http = 80;
    https = 443;
    tomcat = 9191;

    dns = 5354;
    dynamodb = 2010;
    victorialogsHttp = 9428;
    victorialogsSyslogUdp = 5514;

    garageS3 = 3900;
    garageRpc = 3901;
    garageWeb = 3902;
    garageAdmin = 3903;
    # rabbitmq_amqp = 2007;
    # rabbitmq_mgmt = 2011;
    # sphinx = 2012;
    # sphinxQL = 2017;
    # loki_http = 2013;
    # loki_grpc = 2014;
    # promtail = 2015;
    # grafana = 2016;
    # ngrok = 2009;
    # webpack = 2020;
    # supervisord = 2022;
    # vite = 2021;
  };

  mkPortOption = name: port:
    mkOption {
      type = types.int;
      default = port;
    };
in {
  options = {
    ports =
      mapAttrs mkPortOption defaults
      // {
        allocations = mkOption {
          type = types.attrsOf (types.submodule {
            options = {
              port = mkOption {type = types.port;};
              host = mkOption {
                type = types.str;
                default = config.project.address;
              };
              owner = mkOption {type = types.str;};
            };
          });
          default = {};
        };
      };
  };

  config = {
    # TODO: check for port collision
  };
}
