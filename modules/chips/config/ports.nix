{
  lib,
  config,
  ...
}: let
  inherit (lib) concatLists concatMap concatMapStringsSep imap0 mapAttrs mapAttrsToList mkOption types;
  wild = ["0.0.0.0" "::"];
  conflicts = concatLists (mapAttrsToList (p: entries: let
    xs = imap0 (idx: e: e // {inherit idx;}) entries;
  in
    concatMap (a:
      concatMap (
        b:
          lib.optional (a.idx < b.idx && (a.host == b.host || builtins.elem a.host wild || builtins.elem b.host wild))
          "Port ${p}: '${a.name}' (${a.owner} on ${a.host}) vs '${b.name}' (${b.owner} on ${b.host})"
      )
      xs)
    xs) (builtins.groupBy (a: toString a.port) (mapAttrsToList (name: a: a // {inherit name;}) config.ports.allocations)));
in {
  options.ports =
    mapAttrs (_: default:
      mkOption {
        type = types.port;
        inherit default;
      }) {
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
    }
    // {
      allocations = mkOption {
        default = {};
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
      };
    };
  config.assertions = [
    {
      assertion = conflicts == [];
      message = "Port conflicts:\n${concatMapStringsSep "\n" (c: "  - ${c}") conflicts}";
    }
  ];
}
