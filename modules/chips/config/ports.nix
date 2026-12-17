{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (lib) concatLists concatMap concatMapStringsSep imap0 mapAttrs mapAttrsToList mkOption types;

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
  };

  mkPortOption = _: port:
    mkOption {
      type = types.port;
      default = port;
    };

  allocList = mapAttrsToList (name: a: a // {inherit name;}) config.ports.allocations;
  byPort = builtins.groupBy (a: toString a.port) allocList;
  portConflicts = concatLists (
    mapAttrsToList (
      portStr: entries:
        if builtins.length entries < 2
        then []
        else let
          indexed = imap0 (idx: entry: entry // {inherit idx;}) entries;
        in
          concatLists (
            map (
              a:
                concatMap (
                  b:
                    if
                      a.idx
                      < b.idx
                      && (
                        a.host
                        == b.host
                        || a.host == "0.0.0.0"
                        || b.host == "0.0.0.0"
                        || a.host == "::"
                        || b.host == "::"
                      )
                    then [
                      "Port ${portStr} conflict: '${a.name}' (${a.owner} on ${a.host}) vs '${b.name}' (${b.owner} on ${b.host})"
                    ]
                    else []
                )
                indexed
            )
            indexed
          )
    )
    byPort
  );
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
    assertions = [
      {
        assertion = portConflicts == [];
        message = "Port allocation conflicts detected:\n${concatMapStringsSep "\n" (c: "  - ${c}") portConflicts}";
      }
    ];
  };
}
