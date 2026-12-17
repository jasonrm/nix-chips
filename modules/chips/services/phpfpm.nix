{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit
    (lib)
    concatStringsSep
    escape
    filterAttrs
    generators
    hasPrefix
    isAttrs
    isString
    listToAttrs
    mapAttrs
    mapAttrs'
    mapAttrsToList
    mkDefault
    mkEnableOption
    mkIf
    mkOption
    nameValuePair
    optionalAttrs
    optionalString
    replaceString
    types
    unique
    ;

  cfg = config.services.phpfpm;
  runtimeDir = "${config.dir.data}/phpfpm";

  toStr = value:
    if true == value
    then "yes"
    else if false == value
    then "no"
    else if isString value
    then ''"${replaceString "\n" ''" PHP_EOL "'' (escape ["\"" "\\"] value)}"''
    else toString value;

  toKeyValue = generators.toKeyValue {
    mkKeyValue = generators.mkKeyValueDefault {} " = ";
  };

  toPhpIni = v:
    if isString v
    then v
    else toKeyValue (filterAttrs (_: val: val != null) v);

  poolPhpIni = poolOpts:
    if isAttrs cfg.phpOptions && isAttrs poolOpts.phpOptions
    then toPhpIni (cfg.phpOptions // poolOpts.phpOptions)
    else
      (optionalString (toPhpIni cfg.phpOptions != "") (toPhpIni cfg.phpOptions + "\n"))
      + toPhpIni poolOpts.phpOptions;

  phpIni = pool: poolOpts:
    pkgs.runCommand "php-${pool}.ini" {
      inherit (poolOpts) phpPackage;
      phpOptions = poolPhpIni poolOpts;
      preferLocalBuild = true;
      __structuredAttrs = true;
    } ''
      (
        if [ -f "$phpPackage/etc/php.ini" ]; then
          cat "$phpPackage/etc/php.ini"
        fi
        printf "\n%s\n" "$phpOptions"
      ) > $out
    '';

  fpmCfgFile = pool: poolOpts: let
    poolSettings = filterAttrs (_: v: v != "") poolOpts.settings;
    poolEnv = (poolOpts.phpEnv or {}) // cfg.extraPhpEnv;
  in
    pkgs.writeText "phpfpm-${pool}.conf" ''
      [global]
      ${concatStringsSep "\n" (mapAttrsToList (n: v: "${n} = ${toStr v}") cfg.settings)}
      ${optionalString (cfg.extraConfig != null) cfg.extraConfig}

      [${pool}]
      ${concatStringsSep "\n" (mapAttrsToList (n: v: "${n} = ${toStr v}") poolSettings)}
      ${concatStringsSep "\n" (mapAttrsToList (n: v: "env[${n}] = ${toStr v}") poolEnv)}
      ${optionalString (poolOpts.extraConfig != null) poolOpts.extraConfig}
    '';

  socketDirs = unique (
    mapAttrsToList (_: opts: builtins.dirOf opts.socket) (
      filterAttrs (_: opts: hasPrefix "/" opts.socket) cfg.pools
    )
  );
in {
  imports = [];

  options.services.phpfpm = with types; {
    enable = mkEnableOption "PHP-FPM";

    phpPackage = mkOption {
      type = package;
      default = pkgs.php;
      description = "Default PHP package for pools.";
    };

    settings = mkOption {
      type = attrsOf (oneOf [str int bool]);
      default = {};
      description = "Global PHP-FPM directives.";
    };

    extraConfig = mkOption {
      type = nullOr lines;
      default = null;
      description = "Extra lines appended to the [global] section of php-fpm.conf.";
    };

    phpOptions = mkOption {
      type = either lines (attrsOf (nullOr (oneOf [bool int float str])));
      default = {};
      description = "Global php.ini options applied to all pools.";
    };

    extraPhpEnv = mkOption {
      type = attrsOf (oneOf [str int bool]);
      default = {};
      description = "Environment variables merged into every php-fpm pool configuration.";
    };

    pools = mkOption {
      type = attrsOf (submodule ({
        name,
        config,
        ...
      }: {
        options = {
          socket = mkOption {
            type = str;
            readOnly = true;
            description = "Resolved UNIX socket path or listen address for this pool.";
          };

          listen = mkOption {
            type = str;
            default = "";
            description = "Socket path or TCP address to listen on.";
          };

          phpPackage = mkOption {
            type = package;
            default = cfg.phpPackage;
            description = "PHP package used by this pool.";
          };

          phpOptions = mkOption {
            type = either lines (attrsOf (nullOr (oneOf [bool int float str])));
            default = {};
            description = "Pool-specific php.ini directives.";
          };

          phpEnv = mkOption {
            type = attrsOf (oneOf [str int bool]);
            default = {};
            description = "Environment variables exposed to PHP workers in this pool.";
          };

          user = mkOption {
            type = str;
            default = "";
          };

          group = mkOption {
            type = str;
            default = "";
          };

          settings = mkOption {
            type = attrsOf (oneOf [str int bool]);
            default = {};
            description = "PHP-FPM pool directives.";
          };

          extraConfig = mkOption {
            type = nullOr lines;
            default = null;
          };
        };

        config = {
          socket =
            if config.listen == ""
            then "${runtimeDir}/${name}.sock"
            else config.listen;

          settings =
            {
              listen = mkDefault config.socket;
            }
            // optionalAttrs (config.user != "") {
              user = mkDefault config.user;
            }
            // optionalAttrs (config.group != "") {
              group = mkDefault config.group;
            };
        };
      }));
      default = {};
      description = "PHP-FPM worker pools.";
    };
  };

  config = mkIf (cfg.enable || cfg.pools != {}) {
    project.directories = listToAttrs (
      map (dir: nameValuePair dir {mode = "0755";}) socketDirs
    );

    programs.supervisord.programs =
      mapAttrs' (
        pool: poolOpts:
          nameValuePair "phpfpm-${pool}" {
            command = "${poolOpts.phpPackage}/bin/php-fpm -F -c ${phpIni pool poolOpts} --fpm-config ${fpmCfgFile pool poolOpts}";
          }
      )
      cfg.pools;
  };
}
