{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (import ./_helpers.nix lib) opt;
  cfg = config.services.memcached;
in {
  options.services.memcached = with lib.types; {
    enable = lib.mkEnableOption "memcached";
    package = lib.mkPackageOption pkgs "memcached" {};
    host = opt str config.project.address;
    port = opt port config.ports.memcached;
  };
  config = lib.mkIf cfg.enable {
    services.managed.memcached = {
      enable = true;
      command = "${lib.getExe cfg.package} -l ${cfg.host} -p ${toString cfg.port}";
      ports.memcached = cfg.port;
      readiness.tcp = "${cfg.host}:${toString cfg.port}";
      runtimeEnv = {
        MEMCACHED_HOST = cfg.host;
        MEMCACHED_PORT = toString cfg.port;
      };
    };
  };
}
