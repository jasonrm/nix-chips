{
  lib,
  config,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.project;
  o = "(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])";
  hashed = name: let
    h = builtins.hashString "sha256" name;
    b = i: lib.fromHexString (builtins.substring (i * 2) 2 h);
  in "127.${toString (b 0)}.${toString (b 1)}.${toString (lib.mod (b 2) 253 + 2)}";
  mkOpt = type: default: mkOption {inherit type default;};
in {
  options.project = with types; {
    name = mkOpt str "";
    domainSuffix = mkOpt str "bitnix.dev";
    proxy = mkOpt (enum ["haproxy" "traefik" "none"]) "haproxy";
    address = mkOption {
      type = str;
      default =
        if cfg.name == ""
        then "127.0.0.1"
        else hashed cfg.name;
      defaultText = "deterministic hash of project.name in 127.0.0.0/8, or 127.0.0.1";
    };
  };
  config = {
    assertions = [
      {
        assertion = builtins.match "^127\\.${o}\\.${o}\\.${o}$" cfg.address != null;
        message = "project.address must be in 127.0.0.0/8, got: ${cfg.address}";
      }
      {
        assertion = builtins.match "^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$" cfg.domainSuffix != null;
        message = "project.domainSuffix must be a valid lowercase DNS suffix, got: ${cfg.domainSuffix}";
      }
    ];
    devShell.env = {
      DOMAIN_SUFFIX = cfg.domainSuffix;
      LOOPBACK_ADDRESS = cfg.address;
    };
  };
}
