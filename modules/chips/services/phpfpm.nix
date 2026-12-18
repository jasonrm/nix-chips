{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (import ./_helpers.nix lib) ifThen opt;
  inherit (lib) any concatMapStringsSep concatStringsSep elem escape escapeShellArg filter filterAttrs flatten generators hasPrefix isAttrs isString listToAttrs mapAttrs' mapAttrsToList mkDefault mkEnableOption mkIf mkOption nameValuePair optionalAttrs optionalString replaceString types unique;

  cfg = config.services.phpfpm;
  runtimeDir = "${config.dir.data}/phpfpm";
  reserved = ["CHIPS_PHP_UNSET_KEYS" "CHIPS_CLI_PHP_UNSET_KEYS"];
  isRes = k: elem k reserved;

  fmtVal = q: v: ifThen (true == v) "yes" (ifThen (false == v) "no" (ifThen (isString v) ''"${replaceString "\n" ''" PHP_EOL "'' (escape q v)}"'' (toString v)));
  toStr = fmtVal ["\"" "\\"];
  toEnvStr = fmtVal ["\"" "\\" "$"];
  toKV = generators.toKeyValue {mkKeyValue = generators.mkKeyValueDefault {} " = ";};
  toIni = v: ifThen (isString v) v (toKV (filterAttrs (_: x: x != null) v));
  poolIni = p: ifThen (isAttrs cfg.phpOptions && isAttrs p.phpOptions) (toIni (cfg.phpOptions // p.phpOptions)) ((optionalString (toIni cfg.phpOptions != "") (toIni cfg.phpOptions + "\n")) + toIni p.phpOptions);

  phpIni = pool: p:
    pkgs.runCommand "php-${pool}.ini" {
      inherit (p) phpPackage;
      phpOptions = poolIni p;
      preferLocalBuild = true;
      __structuredAttrs = true;
    }
    ''
      if [ -f "$phpPackage/lib/php.ini" ]; then
        cat "$phpPackage/lib/php.ini" > "$out"
      elif [ -f "$phpPackage/etc/php.ini" ]; then
        cat "$phpPackage/etc/php.ini" > "$out"
      fi
      printf "\n%s\n" "$phpOptions" >> "$out"
    '';

  fpmCmd = pool: p:
    pkgs.writeShellScript "phpfpm-${pool}" ''
      # Skip the wrapper's default scan of the package ini we already merged.
      # Keep any additional scan directories explicitly supplied by the caller.
      export PHP_INI_SCAN_DIR="''${PHP_INI_SCAN_DIR-}"
      exec ${p.phpPackage}/bin/php-fpm -F -c ${phpIni pool p} --fpm-config "$@"
    '';

  fpmCfgText = pool: p: includeEnv: let
    raw = cfg.extraPhpEnv // (p.phpEnv or {});
    empties = builtins.attrNames (filterAttrs (_: v: v == "") raw);
    nonEmpty = filterAttrs (_: v: v != "") raw;
    env = nonEmpty // optionalAttrs (empties != [] && !(nonEmpty ? CHIPS_PHP_UNSET_KEYS)) {CHIPS_PHP_UNSET_KEYS = concatStringsSep "," empties;};
  in ''
    [global]
    ${concatStringsSep "\n" (mapAttrsToList (n: v: "${n} = ${toStr v}") cfg.settings)}
    ${optionalString (cfg.extraConfig != null) cfg.extraConfig}
    [${pool}]
    ${concatStringsSep "\n" (mapAttrsToList (n: v: "${n} = ${toStr v}") (filterAttrs (_: v: v != "") p.settings))}
    ${optionalString includeEnv (concatStringsSep "\n" (mapAttrsToList (n: v: "env[${n}] = ${toEnvStr v}") env))}
    ${optionalString (p.extraConfig != null) p.extraConfig}
  '';

  envWrapper = pool: p: let
    baseCfg = pkgs.writeText "phpfpm-${pool}-base.conf" (fpmCfgText pool p false);
    peLines = concatStringsSep "\n" (mapAttrsToList (n: v: "env[${n}] = ${toEnvStr v}") (filterAttrs (_: v: v != "") p.phpEnv));
    exScript = concatStringsSep "\n" (mapAttrsToList (n: v: ifThen (v == "") ''[ -z "''${ef[${escapeShellArg n}]+x}" ] && um[${escapeShellArg n}]=1'' ''[ -z "''${ef[${escapeShellArg n}]+x}" ] && { ex[${escapeShellArg n}]=1; printf '%s\n' ${escapeShellArg "env[${n}] = ${toEnvStr v}"} >> "$tc"; }'') (filterAttrs (k: _: !(p.phpEnv ? ${k})) cfg.extraPhpEnv));
    inh = filter (n: builtins.match "[A-Za-z_][A-Za-z0-9_]*" n != null && !(isRes n)) (unique p.inheritEnv);
  in
    pkgs.writeShellScript "phpfpm-env-${pool}" ''
      set -euo pipefail
      declare -A m=() sk=() ef=() ex=() um=()
      while IFS= read -r -d "" e; do [[ "$e" == *=* ]] && m["''${e%%=*}"]="''${e#*=}"; done < <(${pkgs.coreutils}/bin/env -0)
      emit() { local v="$2"; v="''${v//\\/\\\\}"; v="''${v//\"/\\\"}"; v="''${v//\$/\\\$}"; v="''${v//$'\n'/\" PHP_EOL \"}"; printf 'env[%s] = "%s"\n' "$1" "$v" >> "$tc"; }
      umask 077; rd=${escapeShellArg runtimeDir}; rc="$rd/phpfpm-${pool}.conf"
      ${pkgs.coreutils}/bin/mkdir -p "$rd" && ${pkgs.coreutils}/bin/chmod 700 "$rd"
      tc="$(${pkgs.coreutils}/bin/mktemp "$rc.tmp.XXXXXX")" te=""
      trap '${pkgs.coreutils}/bin/rm -f "$tc" "$te"' EXIT
      ${pkgs.coreutils}/bin/cp ${baseCfg} "$tc" && ${pkgs.coreutils}/bin/chmod 600 "$tc"
      printf '\n%s\n' ${escapeShellArg peLines} >> "$tc"
      ${concatMapStringsSep "\n" (n: "sk[${escapeShellArg n}]=1") (builtins.attrNames p.phpEnv)}
      ${concatMapStringsSep "\n" (n: "um[${escapeShellArg n}]=1") (builtins.attrNames (filterAttrs (_: v: v == "") p.phpEnv))}
      ${optionalString (p.envFiles != []) ''
        te="$(${pkgs.coreutils}/bin/mktemp "$rd/phpfpm-${pool}.env.tmp.XXXXXX")"
        ${pkgs.coreutils}/bin/env -i ${pkgs.bash}/bin/bash -c 'set -e; unset PWD OLDPWD _ PATH; for f in "$@"; do [[ "$f" != */* ]] && f="./$f"; [ -f "$f" ] && { set -a; { source "$f"; } >&2; set +a; }; done; exec ${pkgs.coreutils}/bin/env -u SHLVL -0' _ ${concatMapStringsSep " " (f: escapeShellArg (toString f)) p.envFiles} > "$te"
        while IFS= read -r -d "" e; do
          [[ "$e" == *=* ]] || continue; k="''${e%%=*}"; v="''${e#*=}"
          [[ "$k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && [[ "$k" != CHIPS_PHP_UNSET_KEYS && "$k" != CHIPS_CLI_PHP_UNSET_KEYS ]] || continue
          ef["$k"]=1; [ -n "''${sk[$k]+x}" ] && continue
          if [ -z "$v" ]; then um["$k"]=1; else emit "$k" "$v"; fi
        done < "$te"
      ''}
      ${exScript}
      for k in ${concatMapStringsSep " " escapeShellArg inh}; do [ -z "''${sk[$k]+x}" ] && [ -z "''${ef[$k]+x}" ] && [ -z "''${um[$k]+x}" ] && [ -z "''${ex[$k]+x}" ] && [ -n "''${m[$k]-}" ] && emit "$k" "''${m[$k]}"; done
      [ "''${#um[@]}" -gt 0 ] && [ -z "''${sk[CHIPS_PHP_UNSET_KEYS]+x}" ] && { ul=("''${!um[@]}"); printf 'env[CHIPS_PHP_UNSET_KEYS] = "%s"\n' "$(IFS=,; printf '%s' "''${ul[*]}")" >> "$tc"; }
      ${pkgs.coreutils}/bin/mv -fT "$tc" "$rc"; ${pkgs.coreutils}/bin/rm -f "$te"; trap - EXIT
      ua=(-u CHIPS_PHP_UNSET_KEYS -u CHIPS_CLI_PHP_UNSET_KEYS); for uk in "''${!um[@]}"; do ua+=(-u "$uk"); done
      exec ${pkgs.coreutils}/bin/env "''${ua[@]}" ${fpmCmd pool p} "$rc"
    '';

  hasRuntime = any (p: p.envFiles != [] || p.inheritEnv != []) (builtins.attrValues cfg.pools);
  sockDirs = unique (mapAttrsToList (_: o: builtins.dirOf o.socket) (filterAttrs (_: o: hasPrefix "/" o.socket) cfg.pools));
  badKeys = map (k: "extraPhpEnv.${k}") (filter isRes (builtins.attrNames cfg.extraPhpEnv)) ++ flatten (mapAttrsToList (p: o: map (k: "pools.${p}.phpEnv.${k}") (filter isRes (builtins.attrNames o.phpEnv)) ++ map (k: "pools.${p}.inheritEnv.${k}") (filter isRes o.inheritEnv)) cfg.pools);
  valMap = types.attrsOf (types.oneOf [types.str types.int types.bool]);
  iniType = types.either types.lines (types.attrsOf (types.nullOr (types.oneOf [types.bool types.int types.float types.str])));
in {
  options.services.phpfpm = with types; {
    enable = mkEnableOption "PHP-FPM";
    phpPackage = opt package pkgs.php;
    settings = opt valMap {};
    extraConfig = opt (nullOr lines) null;
    phpOptions = opt iniType {};
    extraPhpEnv = opt valMap {};
    pools = opt (attrsOf (submodule ({
      name,
      config,
      ...
    }: {
      options = {
        socket = mkOption {
          type = str;
          readOnly = true;
        };
        listen = opt str "";
        phpPackage = opt package cfg.phpPackage;
        phpOptions = opt iniType {};
        phpEnv = opt valMap {};
        envFiles = opt (listOf (either path str)) [];
        inheritEnv = opt (listOf str) [];
        user = opt str "";
        group = opt str "";
        settings = opt valMap {};
        extraConfig = opt (nullOr lines) null;
      };
      config = {
        socket = ifThen (config.listen == "") "${runtimeDir}/${name}.sock" config.listen;
        settings = {listen = mkDefault config.socket;} // optionalAttrs (config.user != "") {user = mkDefault config.user;} // optionalAttrs (config.group != "") {group = mkDefault config.group;};
      };
    }))) {};
  };

  config = mkIf (cfg.enable || cfg.pools != {}) {
    services.phpfpm.settings.error_log = mkDefault "/dev/stderr";
    assertions = [
      {
        assertion = badKeys == [];
        message = "services.phpfpm must not use reserved internal key(s): ${concatStringsSep ", " badKeys}";
      }
    ];
    project.directories = listToAttrs (map (d: nameValuePair d {mode = mkDefault (ifThen (d == runtimeDir && hasRuntime) "0700" "0755");}) sockDirs);
    programs.supervisord.programs = mapAttrs' (pool: p: let
      empties = builtins.attrNames (filterAttrs (_: v: v == "") (cfg.extraPhpEnv // (p.phpEnv or {})));
    in
      nameValuePair "phpfpm-${pool}" {
        command =
          ifThen (p.envFiles != [] || p.inheritEnv != []) "${envWrapper pool p}"
          "${pkgs.coreutils}/bin/env -u CHIPS_PHP_UNSET_KEYS -u CHIPS_CLI_PHP_UNSET_KEYS ${concatMapStringsSep " " (k: "-u ${escapeShellArg k}") empties} ${fpmCmd pool p} ${pkgs.writeText "phpfpm-${pool}.conf" (fpmCfgText pool p true)}";
      })
    cfg.pools;
  };
}
