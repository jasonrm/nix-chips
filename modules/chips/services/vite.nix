{
  lib,
  config,
  ...
}: let
  inherit
    (lib)
    filterAttrs
    head
    mapAttrs'
    mkDefault
    mkEnableOption
    mkIf
    mkMerge
    mkOption
    nameValuePair
    replaceStrings
    toUpper
    types
    ;

  cfg = config.services.vite;
  enabledInstances = filterAttrs (_: opts: opts.enable) cfg.instances;

  schema =
    if config.project.proxy == "haproxy" && config.services.haproxy.frontends.https.enable
    then "https"
    else if config.project.proxy == "traefik" && config.services.traefik.enableHttps
    then "https"
    else if config.project.proxy == "none" && config.programs.lego.enable
    then "https"
    else "http";

  defaultNodePackage =
    if config.toolchains.nodejs.enable
    then config.toolchains.nodejs.package
    else config.programs.nodejs.pkg;

  moduleOptions = {name, ...}: let
    opts = cfg.instances.${name};
  in {
    options = with types; {
      enable = mkEnableOption "Enable this Vite instance";

      package = mkOption {
        type = package;
        default = defaultNodePackage;
        description = "Node.js package used to run Vite.";
      };

      domains = mkOption {
        type = listOf str;
        default = ["${name}.${config.project.domainSuffix}"];
        description = "List of domains for this instance.";
      };

      port = mkOption {
        type = port;
        default = 5173;
        description = "Port to run Vite dev server on.";
      };

      baseURI = mkOption {
        type = str;
        default =
          if config.project.proxy == "none"
          then "${schema}://${config.project.address}:${toString opts.port}"
          else "${schema}://${head opts.domains}";
        description = "Base URI for the Vite instance.";
      };
    };
  };
in {
  options = with types; {
    services.vite = {
      instances = mkOption {
        type = attrsOf (submodule moduleOptions);
        default = {};
        description = "Vite instances.";
      };
    };
  };

  config = mkIf (enabledInstances != {}) {
    services.managed =
      mapAttrs' (
        name: opts: let
          sanitizedName = toUpper (replaceStrings ["-"] ["_"] name);
        in
          nameValuePair "vite-${name}" {
            enable = true;
            command = "${opts.package}/bin/node ./node_modules/vite/bin/vite.js dev --strictPort --host ${config.project.address} --port ${toString opts.port}";
            workingDirectory = config.dir.project;
            ports.http = opts.port;
            readiness.tcp = "${config.project.address}:${toString opts.port}";
            routes =
              map (domain: {
                host = domain;
                port = "http";
              })
              opts.domains;
            runtimeEnv = {
              "VITE_BASE_URI_${sanitizedName}" = opts.baseURI;
              "RESOURCES_BASE_URI_${sanitizedName}" = opts.baseURI;
            };
          }
      )
      enabledInstances;

    devShell.env = mkMerge (
      lib.mapAttrsToList (
        name: opts: let
          sanitizedName = toUpper (replaceStrings ["-"] ["_"] name);
        in {
          "VITE_PORT_${sanitizedName}" = mkDefault (toString opts.port);
          "VITE_DOMAIN_${sanitizedName}" = mkDefault (head opts.domains);
        }
      )
      enabledInstances
    );
  };
}
