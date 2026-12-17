{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (import ./_helpers.nix lib) dirs0755 ifThen opt;
  inherit (lib) concatMapStringsSep concatStringsSep escapeShellArg filter head isString mapAttrsToList mkDefault optional optionalString replaceStrings;
  cfg = config.services.garage;
  toml = pkgs.formats.toml {};
  conf = toml.generate "garage.toml" cfg.settings;
  bin = "${cfg.package}/bin/garage";
  s3Host = "${config.project.address}:${toString config.ports.garageS3}";
  s3Region = cfg.settings.s3_api.s3_region;
  escXml = replaceStrings ["&" "<" ">" "\"" "'"] ["&amp;" "&lt;" "&gt;" "&quot;" "&apos;"];

  garageCli = pkgs.writeShellScriptBin "garage" ''
    ${optionalString (cfg.environmentFile != null) ''[ -f ${escapeShellArg cfg.environmentFile} ] && { set -a; . ${escapeShellArg cfg.environmentFile}; set +a; }''}
    exec ${bin} -c ${conf} "$@"
  '';

  putCors = pkgs.writeShellScript "garage-put-cors" ''
    set -euo pipefail; b="$1" xml="$2" kid="$3" ksec="$4"
    d="$(${pkgs.coreutils}/bin/date -u +%Y%m%d)" ts="$(${pkgs.coreutils}/bin/date -u +%Y%m%dT%H%M%SZ)"
    hex() { ${pkgs.coreutils}/bin/od -An -tx1 | ${pkgs.coreutils}/bin/tr -d ' \n'; }
    hmac() { printf '%b' "$2" | ${pkgs.openssl}/bin/openssl dgst -sha256 -mac HMAC -macopt "hexkey:$1" -binary | hex; }
    md5="$(${pkgs.openssl}/bin/openssl dgst -md5 -binary "$xml" | ${pkgs.coreutils}/bin/base64 | ${pkgs.coreutils}/bin/tr -d '\n')"
    sha="$(${pkgs.openssl}/bin/openssl dgst -sha256 -binary "$xml" | hex)"
    sh="content-md5;host;x-amz-content-sha256;x-amz-date"; scope="$d/${s3Region}/s3/aws4_request"
    rh="$(printf '%b' "PUT\n/$b\ncors=\ncontent-md5:$md5\nhost:${s3Host}\nx-amz-content-sha256:$sha\nx-amz-date:$ts\n\n$sh\n$sha" | ${pkgs.openssl}/bin/openssl dgst -sha256 -binary | hex)"
    k="$(hmac "$(hmac "$(hmac "$(hmac "$(printf '%s' "AWS4$ksec" | hex)" "$d")" "${s3Region}")" "s3")" "aws4_request")"
    sig="$(hmac "$k" "AWS4-HMAC-SHA256\n$ts\n$scope\n$rh")"
    ${pkgs.curl}/bin/curl -fsS -X PUT "http://${s3Host}/$b?cors" -H "Content-MD5: $md5" -H "Host: ${s3Host}" -H "x-amz-content-sha256: $sha" -H "x-amz-date: $ts" -H "Authorization: AWS4-HMAC-SHA256 Credential=$kid/$scope, SignedHeaders=$sh, Signature=$sig" -H "Content-Type: application/xml" --data-binary "@$xml"
  '';

  corsCmd = n: b: let
    owners = filter (k: k.owner) b.keys;
    tag = t: xs: concatMapStringsSep "" (x: "<${t}>${escXml x}</${t}>") xs;
    xml = pkgs.writeText "garage-cors-${n}.xml" "<CORSConfiguration><CORSRule>${tag "AllowedOrigin" b.cors.allowedOrigins}${tag "AllowedMethod" b.cors.allowedMethods}${tag "AllowedHeader" b.cors.allowedHeaders}${tag "ExposeHeader" b.cors.exposeHeaders}<MaxAgeSeconds>${toString b.cors.maxAgeSeconds}</MaxAgeSeconds></CORSRule></CORSConfiguration>";
  in
    ifThen (b.cors == null) "" (ifThen (owners == []) (throw "services.garage.buckets.${n}.cors requires an owner key.") "${putCors} ${escapeShellArg b.name} ${xml} ${escapeShellArg (head owners).id} ${escapeShellArg (head owners).secret}");

  bucketCmds = n: b: ''
    garage bucket create ${escapeShellArg b.name} 2>/dev/null || true
    ${concatMapStringsSep "\n" (k: "garage key import --yes -n ${escapeShellArg k.name} ${escapeShellArg k.id} ${escapeShellArg k.secret} 2>/dev/null || true\ngarage bucket allow ${optionalString k.read "--read "}${optionalString k.write "--write "}${optionalString k.owner "--owner "}${escapeShellArg b.name} --key ${escapeShellArg k.id}") b.keys}
    ${optionalString b.website "garage bucket website --allow ${escapeShellArg b.name}"}
    ${corsCmd n b}
  '';

  garageInit = pkgs.writeShellScriptBin "garage-init" ''
    set -euo pipefail; garage() { ${garageCli}/bin/garage "$@"; }
    if garage status | ${pkgs.gnugrep}/bin/grep -q "NO ROLE ASSIGNED"; then
      garage layout assign -z dc1 -c 1G "$(garage node id -q | ${pkgs.coreutils}/bin/cut -d@ -f1)"
      v="$(garage layout show | ${pkgs.gnugrep}/bin/grep -oiE 'version[: ]+[0-9]+' | ${pkgs.gnugrep}/bin/grep -oE '[0-9]+' | head -n1)"
      garage layout apply --version "$((v + 1))"
    fi
    ${concatStringsSep "\n" (mapAttrsToList bucketCmds cfg.buckets)}
    ${optionalString (cfg.initScript != null) cfg.initScript}
  '';

  keyType = with lib.types;
    submodule {
      options = {
        id = lib.mkOption {type = str;};
        secret = lib.mkOption {type = str;};
        name = opt str "dev";
        read = opt bool true;
        write = opt bool true;
        owner = opt bool false;
      };
    };
  corsType = with lib.types;
    submodule {
      options = {
        allowedOrigins = lib.mkOption {type = listOf str;};
        allowedMethods = opt (listOf str) ["GET" "PUT" "HEAD"];
        allowedHeaders = opt (listOf str) ["*"];
        exposeHeaders = opt (listOf str) [];
        maxAgeSeconds = opt int 3600;
      };
    };
in {
  options.services.garage = with lib.types; {
    enable = lib.mkEnableOption "Garage Object Storage";
    package = opt package pkgs.garage_2;
    logLevel = opt (enum ["error" "warn" "info" "debug" "trace"]) "info";
    extraEnvironment = opt (attrsOf str) {};
    environmentFile = opt (nullOr str) null;
    initScript = opt (nullOr lines) null;
    settings = opt (submodule {
      freeformType = toml.type;
      options = {
        metadata_dir = opt str "${config.dir.data}/garage/meta";
        data_dir = opt (either str (listOf attrs)) "${config.dir.data}/garage/data";
      };
    }) {};
    s3PublicHost = opt str "s3.${config.project.domainSuffix}";
    adminPublicHost = opt str "garage-admin.${config.project.domainSuffix}";
    s3PublicEndpoint = opt str "https://${cfg.s3PublicHost}";
    buckets = opt (attrsOf (submodule ({name, ...}: {
      options = {
        name = opt str name;
        website = opt bool false;
        keys = opt (listOf keyType) [];
        cors = opt (nullOr corsType) null;
      };
    }))) {};
  };

  config = lib.mkIf cfg.enable {
    services.garage.settings = {
      replication_factor = mkDefault 1;
      rpc_secret = mkDefault "1799bccfd7411eddcf9ebd316bc1f5287ad12a68094e1c6ac6abde7e6feae1ec";
      rpc_bind_addr = mkDefault "${config.project.address}:${toString config.ports.garageRpc}";
      rpc_public_addr = mkDefault "${config.project.address}:${toString config.ports.garageRpc}";
      s3_api = {
        s3_region = mkDefault "garage";
        api_bind_addr = mkDefault "${config.project.address}:${toString config.ports.garageS3}";
        root_domain = mkDefault ".s3.garage.${config.project.domainSuffix}";
      };
      s3_web = {
        bind_addr = mkDefault "${config.project.address}:${toString config.ports.garageWeb}";
        root_domain = mkDefault ".web.garage.${config.project.domainSuffix}";
        index = mkDefault "index.html";
      };
      admin = {
        api_bind_addr = mkDefault "${config.project.address}:${toString config.ports.garageAdmin}";
        admin_token = mkDefault "garage-dev-admin-token";
      };
    };
    devShell.contents = [garageCli garageInit];
    services.managed.garage = {
      enable = true;
      command = "${bin} -c ${conf} server";
      dirs = dirs0755 ([cfg.settings.metadata_dir] ++ optional (isString cfg.settings.data_dir) cfg.settings.data_dir);
      ports = {
        s3 = config.ports.garageS3;
        rpc = config.ports.garageRpc;
        web = config.ports.garageWeb;
        admin = config.ports.garageAdmin;
      };
      readiness.tcp = s3Host;
      env = {RUST_LOG = "garage=${cfg.logLevel}";} // cfg.extraEnvironment;
      envFiles = optional (cfg.environmentFile != null) cfg.environmentFile;
      routes = [
        {
          host = cfg.s3PublicHost;
          port = "s3";
          adminLink = {
            name = "S3";
            path = "/";
          };
        }
        {
          host = cfg.adminPublicHost;
          port = "admin";
        }
      ];
      runtimeEnv = {
        AWS_ENDPOINT_URL_S3 = "http://${s3Host}";
        AWS_DEFAULT_REGION = s3Region;
      };
    };
    programs.taskfile.config.tasks.garage-init = {
      desc = "Provision Garage layout, buckets, keys, website, and CORS";
      cmds = ["${garageInit}/bin/garage-init"];
    };
  };
}
