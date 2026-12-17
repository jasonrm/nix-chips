{
  lib,
  config,
  ...
}: let
  inherit (import ./_helpers.nix lib) ifThen opt urlScheme;
  cfg = config.services.vite;
  enabled = lib.filterAttrs (_: o: o.enable) cfg.instances;
  envKey = n: lib.toUpper (lib.replaceStrings ["-"] ["_"] n);
  nodePkg = ifThen config.toolchains.nodejs.enable config.toolchains.nodejs.package config.programs.nodejs.pkg;
in {
  options.services.vite.instances = opt (lib.types.attrsOf (lib.types.submodule ({name, ...}: let
    o = cfg.instances.${name};
  in {
    options = with lib.types; {
      enable = lib.mkEnableOption "Vite instance ${name}";
      package = opt package nodePkg;
      domains = opt (listOf str) ["${name}.${config.project.domainSuffix}"];
      port = opt port 5173;
      baseURI = opt str "${urlScheme config}://${ifThen (config.project.proxy == "none") "${config.project.address}:${toString o.port}" (lib.head o.domains)}";
    };
  }))) {};

  config = lib.mkIf (enabled != {}) {
    services.managed = lib.mapAttrs' (n: o: let
      k = envKey n;
    in
      lib.nameValuePair "vite-${n}" {
        enable = true;
        command = "${o.package}/bin/node ./node_modules/vite/bin/vite.js dev --strictPort --host ${config.project.address} --port ${toString o.port}";
        workingDirectory = config.dir.project;
        ports.http = o.port;
        readiness.tcp = "${config.project.address}:${toString o.port}";
        routes =
          map (host: {
            inherit host;
            port = "http";
          })
          o.domains;
        runtimeEnv = {
          "VITE_BASE_URI_${k}" = o.baseURI;
          "RESOURCES_BASE_URI_${k}" = o.baseURI;
        };
      })
    enabled;
    devShell.env = lib.mkMerge (lib.mapAttrsToList (n: o: let
        k = envKey n;
      in {
        "VITE_PORT_${k}" = lib.mkDefault (toString o.port);
        "VITE_DOMAIN_${k}" = lib.mkDefault (lib.head o.domains);
      })
      enabled);
  };
}
