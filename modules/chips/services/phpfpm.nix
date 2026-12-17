{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit
    (lib)
    any
    concatMapStringsSep
    concatStringsSep
    elem
    escape
    escapeShellArg
    filter
    filterAttrs
    flatten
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
  reservedEnvKeys = ["CHIPS_PHP_UNSET_KEYS" "CHIPS_CLI_PHP_UNSET_KEYS"];
  reservedExtraPhpEnvKeys = filter (k: elem k reservedEnvKeys) (builtins.attrNames cfg.extraPhpEnv);
  reservedPoolPhpEnvEntries = flatten (
    mapAttrsToList (
      pool: poolOpts:
        map (k: "services.phpfpm.pools.${pool}.phpEnv.${builtins.toJSON k}") (
          filter (k: elem k reservedEnvKeys) (builtins.attrNames poolOpts.phpEnv)
        )
    )
    cfg.pools
  );
  reservedPoolInheritEnvEntries = flatten (
    mapAttrsToList (
      pool: poolOpts:
        map (k: "services.phpfpm.pools.${pool}.inheritEnv.${builtins.toJSON k}") (
          filter (k: elem k reservedEnvKeys) poolOpts.inheritEnv
        )
    )
    cfg.pools
  );

  toStr = value:
    if true == value
    then "yes"
    else if false == value
    then "no"
    else if isString value
    then ''"${replaceString "\n" ''" PHP_EOL "'' (escape ["\"" "\\"] value)}"''
    else toString value;

  toEnvStr = value:
    if true == value
    then "yes"
    else if false == value
    then "no"
    else if isString value
    then ''"${replaceString "\n" ''" PHP_EOL "'' (escape ["\"" "\\" "$"] value)}"''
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
        if [ -f "$phpPackage/lib/php.ini" ]; then
          cat "$phpPackage/lib/php.ini"
        elif [ -f "$phpPackage/etc/php.ini" ]; then
          cat "$phpPackage/etc/php.ini"
        fi
        printf "\n%s\n" "$phpOptions"
      ) > $out
    '';

  fpmCfgText = pool: poolOpts: includeEnv: let
    poolSettings = filterAttrs (_: v: v != "") poolOpts.settings;
    rawPoolEnv = cfg.extraPhpEnv // (poolOpts.phpEnv or {});
    emptyPoolEnvKeys = builtins.attrNames (filterAttrs (_: v: v == "") rawPoolEnv);
    nonEmptyPoolEnv = filterAttrs (_: v: v != "") rawPoolEnv;
    poolEnv =
      nonEmptyPoolEnv
      // optionalAttrs (emptyPoolEnvKeys != [] && !(nonEmptyPoolEnv ? CHIPS_PHP_UNSET_KEYS)) {
        CHIPS_PHP_UNSET_KEYS = concatStringsSep "," emptyPoolEnvKeys;
      };
  in ''
    [global]
    ${concatStringsSep "\n" (mapAttrsToList (n: v: "${n} = ${toStr v}") cfg.settings)}
    ${optionalString (cfg.extraConfig != null) cfg.extraConfig}

    [${pool}]
    ${concatStringsSep "\n" (mapAttrsToList (n: v: "${n} = ${toStr v}") poolSettings)}
    ${optionalString includeEnv (concatStringsSep "\n" (mapAttrsToList (n: v: "env[${n}] = ${toEnvStr v}") poolEnv))}
    ${optionalString (poolOpts.extraConfig != null) poolOpts.extraConfig}
  '';

  fpmCfgFile = pool: poolOpts:
    pkgs.writeText "phpfpm-${pool}.conf" (fpmCfgText pool poolOpts true);

  fpmBaseCfgFile = pool: poolOpts:
    pkgs.writeText "phpfpm-${pool}-base.conf" (fpmCfgText pool poolOpts false);

  phpfpmEnvWrapper = pool: poolOpts: let
    baseCfg = fpmBaseCfgFile pool poolOpts;
    iniFile = phpIni pool poolOpts;
    phpEnvEmptyKeys = builtins.attrNames (filterAttrs (_: v: v == "") poolOpts.phpEnv);
    phpEnvLines = concatStringsSep "\n" (
      mapAttrsToList (n: v: "env[${n}] = ${toEnvStr v}") (filterAttrs (_: v: v != "") poolOpts.phpEnv)
    );
    extraEnvAssignments = concatStringsSep "\n" (
      mapAttrsToList (
        n: v:
          if v == ""
          then ''
            if [ -z "''${__chips_seen_env_file[${escapeShellArg n}]+x}" ]; then
              __chips_unset_keys_map[${escapeShellArg n}]=1
            fi
          ''
          else ''
            if [ -z "''${__chips_seen_env_file[${escapeShellArg n}]+x}" ]; then
              __chips_seen_extra_env[${escapeShellArg n}]=1
              printf '%s\n' ${escapeShellArg "env[${n}] = ${toEnvStr v}"} >> "$__chips_tmp_conf"
            fi
          ''
      ) (filterAttrs (k: _: !(poolOpts.phpEnv ? ${k})) cfg.extraPhpEnv)
    );
    inheritEnvAssignments = concatMapStringsSep "\n" (
      n: ''
        if [ -z "''${__chips_skip_php_env[${escapeShellArg n}]+x}" ] && [ -z "''${__chips_seen_env_file[${escapeShellArg n}]+x}" ] && [ -z "''${__chips_unset_keys_map[${escapeShellArg n}]+x}" ] && [ -z "''${__chips_seen_extra_env[${escapeShellArg n}]+x}" ]; then
          __chips_val="''${__chips_master_env[${escapeShellArg n}]-}"
          if [ -n "$__chips_val" ]; then
            __chips_escaped="$__chips_val"
            __chips_escaped="''${__chips_escaped//\\/\\\\}"
            __chips_escaped="''${__chips_escaped//\"/\\\"}"
            __chips_escaped="''${__chips_escaped//\$/\\\$}"
            __chips_escaped="''${__chips_escaped//$'\n'/\" PHP_EOL \"}"
            printf 'env[%s] = "%s"\n' ${escapeShellArg n} "$__chips_escaped" >> "$__chips_tmp_conf"
          fi
        fi
      ''
    ) (filter (n: builtins.match "[A-Za-z_][A-Za-z0-9_]*" n != null && !(elem n reservedEnvKeys)) (unique poolOpts.inheritEnv));
    skipPhpEnvEntries = concatMapStringsSep "\n" (
      n: "__chips_skip_php_env[${escapeShellArg n}]=1"
    ) (builtins.attrNames poolOpts.phpEnv);
    seedUnsetEntries =
      concatMapStringsSep "\n" (
        n: "__chips_unset_keys_map[${escapeShellArg n}]=1"
      )
      phpEnvEmptyKeys;
    envFileArgs = concatMapStringsSep " " (f: escapeShellArg (toString f)) poolOpts.envFiles;
  in
    pkgs.writeShellScript "phpfpm-env-${pool}" ''
      set -euo pipefail

      declare -A __chips_master_env=()
      while IFS= read -r -d "" __chips_entry; do
        [[ "$__chips_entry" == *=* ]] || continue
        __chips_k="''${__chips_entry%%=*}"
        __chips_v="''${__chips_entry#*=}"
        __chips_master_env["$__chips_k"]="$__chips_v"
      done < <(${pkgs.coreutils}/bin/env -0)
      unset __chips_entry __chips_k __chips_v

      __chips_runtime_dir=${escapeShellArg runtimeDir}
      __chips_runtime_parent="$(${pkgs.coreutils}/bin/dirname "$__chips_runtime_dir")"
      __chips_runtime_conf="$__chips_runtime_dir/phpfpm-${pool}.conf"

      __chips_assert_no_symlink() {
        local __chips_p="$1"
        local __chips_label="$2"
        if [ -L "$__chips_p" ]; then
          echo "phpfpm: refusing symlink $__chips_label: $__chips_p" >&2
          exit 1
        fi
      }

      __chips_assert_no_symlink "$__chips_runtime_dir" "runtimeDir"
      __chips_assert_no_symlink "$__chips_runtime_parent" "runtimeDir parent"
      if [ -e "$__chips_runtime_dir" ] && [ ! -d "$__chips_runtime_dir" ]; then
        echo "phpfpm: runtimeDir exists and is not a directory: $__chips_runtime_dir" >&2
        exit 1
      fi

      ${pkgs.coreutils}/bin/mkdir -p "$__chips_runtime_parent"
      __chips_canon_parent="$(${pkgs.coreutils}/bin/realpath "$__chips_runtime_parent")"
      umask 077
      ${pkgs.coreutils}/bin/mkdir -p "$__chips_runtime_dir"
      __chips_assert_no_symlink "$__chips_runtime_dir" "runtimeDir"
      __chips_canon_dir="$(${pkgs.coreutils}/bin/realpath "$__chips_runtime_dir")"
      if [ "$__chips_canon_dir" != "$__chips_canon_parent/$(${pkgs.coreutils}/bin/basename "$__chips_runtime_dir")" ]; then
        echo "phpfpm: runtimeDir canonical path mismatch ($__chips_canon_dir != $__chips_canon_parent/$(${pkgs.coreutils}/bin/basename "$__chips_runtime_dir"))" >&2
        exit 1
      fi
      ${pkgs.coreutils}/bin/chmod 700 "$__chips_runtime_dir"

      __chips_assert_no_symlink "$__chips_runtime_conf" "runtime config"
      if [ -e "$__chips_runtime_conf" ] && [ ! -f "$__chips_runtime_conf" ]; then
        echo "phpfpm: runtime config exists and is not a regular file: $__chips_runtime_conf" >&2
        exit 1
      fi

      __chips_tmp_conf="$(${pkgs.coreutils}/bin/mktemp "$__chips_runtime_dir/phpfpm-${pool}.conf.tmp.XXXXXX")"
      __chips_tmp_env=""
      trap '${pkgs.coreutils}/bin/rm -f "$__chips_tmp_conf" "$__chips_tmp_env"' EXIT

      ${pkgs.coreutils}/bin/cp ${baseCfg} "$__chips_tmp_conf"
      ${pkgs.coreutils}/bin/chmod 600 "$__chips_tmp_conf"
      printf '\n' >> "$__chips_tmp_conf"

      ${optionalString (phpEnvLines != "") ''
        printf '%s\n' ${escapeShellArg phpEnvLines} >> "$__chips_tmp_conf"
      ''}

      declare -A __chips_skip_php_env=()
      ${skipPhpEnvEntries}
      declare -A __chips_seen_env_file=()
      declare -A __chips_seen_extra_env=()
      declare -A __chips_unset_keys_map=()
      ${seedUnsetEntries}

      ${optionalString (poolOpts.envFiles != []) ''
        __chips_tmp_env="$(${pkgs.coreutils}/bin/mktemp "$__chips_runtime_dir/phpfpm-${pool}.env.tmp.XXXXXX")"
        ${pkgs.coreutils}/bin/env -i ${pkgs.bash}/bin/bash -c '
          set -e
          unset PWD OLDPWD _ PATH
          while [ "$#" -gt 0 ]; do
            if [[ "$1" != */* ]]; then
              if [ -f "./$1" ]; then
                set -a
                { source "./$1"; } >&2
                set +a
              fi
            elif [ -f "$1" ]; then
              set -a
              { source "$1"; } >&2
              set +a
            fi
            shift
          done
          exec ${pkgs.coreutils}/bin/env -u SHLVL -0
        ' _ ${envFileArgs} > "$__chips_tmp_env"

        while IFS= read -r -d "" __chips_entry; do
          [[ "$__chips_entry" == *=* ]] || continue
          __chips_key="''${__chips_entry%%=*}"
          __chips_val="''${__chips_entry#*=}"
          [[ "$__chips_key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
          [[ "$__chips_key" == CHIPS_PHP_UNSET_KEYS || "$__chips_key" == CHIPS_CLI_PHP_UNSET_KEYS ]] && continue
          __chips_seen_env_file["$__chips_key"]=1
          if [ -n "''${__chips_skip_php_env[$__chips_key]+x}" ]; then
            continue
          fi
          if [ -z "$__chips_val" ]; then
            __chips_unset_keys_map["$__chips_key"]=1
            continue
          fi
          __chips_escaped="$__chips_val"
          __chips_escaped="''${__chips_escaped//\\/\\\\}"
          __chips_escaped="''${__chips_escaped//\"/\\\"}"
          __chips_escaped="''${__chips_escaped//\$/\\\$}"
          __chips_escaped="''${__chips_escaped//$'\n'/\" PHP_EOL \"}"
          printf 'env[%s] = "%s"\n' "$__chips_key" "$__chips_escaped" >> "$__chips_tmp_conf"
        done < "$__chips_tmp_env"
      ''}

      ${extraEnvAssignments}
      ${inheritEnvAssignments}

      if [ "''${#__chips_unset_keys_map[@]}" -gt 0 ] && [ -z "''${__chips_skip_php_env[CHIPS_PHP_UNSET_KEYS]+x}" ]; then
        __chips_unset_keys_list=("''${!__chips_unset_keys_map[@]}")
        __chips_unset_keys_csv="$(
          IFS=,
          printf '%s' "''${__chips_unset_keys_list[*]}"
        )"
        printf 'env[CHIPS_PHP_UNSET_KEYS] = "%s"\n' "$__chips_unset_keys_csv" >> "$__chips_tmp_conf"
      fi

      ${pkgs.coreutils}/bin/mv -fT "$__chips_tmp_conf" "$__chips_runtime_conf"
      ${pkgs.coreutils}/bin/rm -f "$__chips_tmp_env"
      trap - EXIT

      __chips_env_unset_args=(-u CHIPS_PHP_UNSET_KEYS -u CHIPS_CLI_PHP_UNSET_KEYS)
      if [ "''${#__chips_unset_keys_map[@]}" -gt 0 ]; then
        for __chips_uk in "''${!__chips_unset_keys_map[@]}"; do
          __chips_env_unset_args+=(-u "$__chips_uk")
        done
      fi

      exec ${pkgs.coreutils}/bin/env "''${__chips_env_unset_args[@]}" ${poolOpts.phpPackage}/bin/php-fpm -F -c ${iniFile} --fpm-config "$__chips_runtime_conf"
    '';

  phpfpmUnsetWrapper = pool: poolOpts: emptyKeys:
    pkgs.writeShellScript "phpfpm-unset-${pool}" ''
      exec ${pkgs.coreutils}/bin/env -u CHIPS_PHP_UNSET_KEYS -u CHIPS_CLI_PHP_UNSET_KEYS ${concatMapStringsSep " " (k: "-u ${escapeShellArg k}") emptyKeys} ${poolOpts.phpPackage}/bin/php-fpm -F -c ${phpIni pool poolOpts} --fpm-config ${fpmCfgFile pool poolOpts}
    '';

  hasRuntimeConf = any (poolOpts: poolOpts.envFiles != [] || poolOpts.inheritEnv != []) (builtins.attrValues cfg.pools);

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

          envFiles = mkOption {
            type = listOf (either path str);
            default = [];
            description = "Environment files sourced into the pool's PHP worker environment.";
          };

          inheritEnv = mkOption {
            type = listOf str;
            default = [];
            description = "Host environment variable names inherited from the FPM master process when non-empty and not overridden.";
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
    assertions = [
      {
        assertion = reservedExtraPhpEnvKeys == [];
        message = "services.phpfpm.extraPhpEnv must not set reserved internal key(s): ${concatStringsSep ", " reservedExtraPhpEnvKeys}";
      }
      {
        assertion = reservedPoolPhpEnvEntries == [];
        message = "services.phpfpm pool phpEnv must not set reserved internal key(s): ${concatStringsSep ", " reservedPoolPhpEnvEntries}";
      }
      {
        assertion = reservedPoolInheritEnvEntries == [];
        message = "services.phpfpm pool inheritEnv must not include reserved internal key(s): ${concatStringsSep ", " reservedPoolInheritEnvEntries}";
      }
    ];

    project.directories = listToAttrs (
      map (
        dir:
          nameValuePair dir {
            mode = mkDefault (
              if dir == runtimeDir && hasRuntimeConf
              then "0700"
              else "0755"
            );
          }
      )
      socketDirs
    );

    programs.supervisord.programs =
      mapAttrs' (
        pool: poolOpts: let
          rawPoolEnv = cfg.extraPhpEnv // (poolOpts.phpEnv or {});
          emptyPoolEnvKeys = builtins.attrNames (filterAttrs (_: v: v == "") rawPoolEnv);
        in
          nameValuePair "phpfpm-${pool}" {
            command =
              if poolOpts.envFiles != [] || poolOpts.inheritEnv != []
              then "${phpfpmEnvWrapper pool poolOpts}"
              else if emptyPoolEnvKeys != []
              then "${phpfpmUnsetWrapper pool poolOpts emptyPoolEnvKeys}"
              else "${pkgs.coreutils}/bin/env -u CHIPS_PHP_UNSET_KEYS -u CHIPS_CLI_PHP_UNSET_KEYS ${poolOpts.phpPackage}/bin/php-fpm -F -c ${phpIni pool poolOpts} --fpm-config ${fpmCfgFile pool poolOpts}";
          }
      )
      cfg.pools;
  };
}
