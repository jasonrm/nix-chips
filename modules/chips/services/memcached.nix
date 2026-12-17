{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit
    (lib)
    getExe
    mkEnableOption
    mkIf
    mkOption
    mkPackageOption
    types
    ;

  cfg = config.services.memcached;
in {
  options = {
    services.memcached = {
      enable = mkEnableOption "enable memcached";
      package = mkPackageOption pkgs "memcached" {};
      host = mkOption {
        type = types.str;
        default = config.project.address;
      };
      port = mkOption {
        type = types.port;
        default = config.ports.memcached;
      };
    };
  };

  config = mkIf cfg.enable {
    services.managed.memcached = {
      enable = true;
      command = "${getExe cfg.package} -l ${cfg.host} -p ${toString cfg.port}";
      ports.memcached = cfg.port;
      readiness.tcp = "${cfg.host}:${toString cfg.port}";
      runtimeEnv = {
        MEMCACHED_HOST = cfg.host;
        MEMCACHED_PORT = toString cfg.port;
      };
    };
  };
}
