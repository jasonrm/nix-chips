{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.project;

  loopbackRegex = "^127\\.(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\\.(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\\.(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])$";
  domainSuffixRegex = "^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$";

  # Deterministic per-project IP in 127.0.0.0/8, derived from project.name.
  # Avoids 127.0.0.0 and 127.0.0.1 by clamping the last octet to [2, 254].
  hashedAddress = name: let
    hash = builtins.hashString "sha256" name;
    byteAt = i: lib.fromHexString (builtins.substring (i * 2) 2 hash);
    last = lib.mod (byteAt 2) 253 + 2;
  in "127.${toString (byteAt 0)}.${toString (byteAt 1)}.${toString last}";
in {
  imports = [];

  options = with types; {
    project = {
      name = mkOption {
        type = str;
        default = "";
      };
      domainSuffix = mkOption {
        type = str;
        default = "bitnix.dev";
      };
      proxy = mkOption {
        type = enum ["haproxy" "traefik" "none"];
        default = "haproxy";
        description = "Reverse proxy backend used for local development routing.";
      };
      address = mkOption {
        type = str;
        default =
          if cfg.name == ""
          then "127.0.0.1"
          else hashedAddress cfg.name;
        defaultText = "deterministic hash of project.name within 127.0.0.0/8, or 127.0.0.1 when project.name is unset";
        description = "Loopback address for this project. Must be in 127.0.0.0/8. Defaults to a deterministic hash of project.name so each project gets a unique loopback alias.";
      };
    };
  };

  config = {
    assertions = [
      {
        assertion = builtins.match loopbackRegex cfg.address != null;
        message = "project.address must be a valid IPv4 address in the 127.0.0.0/8 range, got: ${cfg.address}";
      }
      {
        assertion = builtins.match domainSuffixRegex cfg.domainSuffix != null;
        message = "project.domainSuffix must be a valid lowercase DNS suffix (labels of [a-z0-9-]), got: ${cfg.domainSuffix}";
      }
    ];

    devShell.env = {
      DOMAIN_SUFFIX = cfg.domainSuffix;
      LOOPBACK_ADDRESS = cfg.address;
    };
  };
}
