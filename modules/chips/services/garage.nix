{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit
    (lib)
    concatMapStringsSep
    concatStringsSep
    escapeShellArg
    filter
    head
    isString
    mapAttrsToList
    mkDefault
    mkEnableOption
    mkIf
    mkMerge
    mkOption
    optional
    optionalAttrs
    optionalString
    replaceStrings
    types
    ;

  cfg = config.services.garage;

  toml = pkgs.formats.toml {};
  configFile = toml.generate "garage.toml" cfg.settings;

  garageBin = "${cfg.package}/bin/garage";

  s3Host = "${config.project.address}:${toString config.ports.garageS3}";
  s3Endpoint = "http://${s3Host}";
  s3Region = cfg.settings.s3_api.s3_region;

  garageCli = pkgs.writeShellScriptBin "garage" ''
    set -a
    ${optionalString (cfg.environmentFile != null) ''
      [ -f ${escapeShellArg cfg.environmentFile} ] && . ${escapeShellArg cfg.environmentFile}
    ''}
    set +a
    exec ${garageBin} -c ${configFile} "$@"
  '';

  corsKeyOf = bucket: let
    owners = filter (key: key.owner) bucket.keys;
  in
    if owners == []
    then null
    else head owners;

  escapeXml = replaceStrings ["&" "<" ">" "\"" "'"] ["&amp;" "&lt;" "&gt;" "&quot;" "&apos;"];

  corsXmlFile = name: bucket:
    pkgs.writeText "garage-cors-${name}.xml" ''
      <CORSConfiguration>
        <CORSRule>
          ${concatMapStringsSep "\n" (o: "<AllowedOrigin>${escapeXml o}</AllowedOrigin>") bucket.cors.allowedOrigins}
          ${concatMapStringsSep "\n" (m: "<AllowedMethod>${escapeXml m}</AllowedMethod>") bucket.cors.allowedMethods}
          ${concatMapStringsSep "\n" (h: "<AllowedHeader>${escapeXml h}</AllowedHeader>") bucket.cors.allowedHeaders}
          ${concatMapStringsSep "\n" (h: "<ExposeHeader>${escapeXml h}</ExposeHeader>") bucket.cors.exposeHeaders}
          <MaxAgeSeconds>${toString bucket.cors.maxAgeSeconds}</MaxAgeSeconds>
        </CORSRule>
      </CORSConfiguration>
    '';

  grantCommands = bucket:
    concatMapStringsSep "\n" (key: ''
      garage key import --yes -n ${escapeShellArg key.name} ${escapeShellArg key.id} ${escapeShellArg key.secret} 2>/dev/null \
        || echo "garage: key ${key.id} already imported"
      garage bucket allow ${optionalString key.read "--read "}${optionalString key.write "--write "}${optionalString key.owner "--owner "}${escapeShellArg bucket.name} --key ${escapeShellArg key.id}
    '')
    bucket.keys;

  putCorsScript = pkgs.writeShellScript "garage-put-cors" ''
    set -euo pipefail
    bucket="$1"
    xml_file="$2"
    key_id="$3"
    key_secret="$4"

    date_stamp="$(${pkgs.coreutils}/bin/date -u +%Y%m%d)"
    amz_date="$(${pkgs.coreutils}/bin/date -u +%Y%m%dT%H%M%SZ)"
    content_md5="$(${pkgs.openssl}/bin/openssl dgst -md5 -binary "$xml_file" | ${pkgs.coreutils}/bin/base64 | ${pkgs.coreutils}/bin/tr -d '\n')"
    payload_hash="$(${pkgs.openssl}/bin/openssl dgst -sha256 -binary "$xml_file" | ${pkgs.coreutils}/bin/od -An -tx1 | ${pkgs.coreutils}/bin/tr -d ' \n')"

    canonical_headers="content-md5:''${content_md5}\nhost:${s3Host}\nx-amz-content-sha256:''${payload_hash}\nx-amz-date:''${amz_date}\n"
    signed_headers="content-md5;host;x-amz-content-sha256;x-amz-date"
    canonical_request="PUT\n/''${bucket}\ncors=\n''${canonical_headers}\n''${signed_headers}\n''${payload_hash}"
    req_hash="$(printf '%b' "$canonical_request" | ${pkgs.openssl}/bin/openssl dgst -sha256 -binary | ${pkgs.coreutils}/bin/od -An -tx1 | ${pkgs.coreutils}/bin/tr -d ' \n')"

    scope="''${date_stamp}/${s3Region}/s3/aws4_request"
    string_to_sign="AWS4-HMAC-SHA256\n''${amz_date}\n''${scope}\n''${req_hash}"

    hmac_hex() {
      printf '%b' "$2" | ${pkgs.openssl}/bin/openssl dgst -sha256 -mac HMAC -macopt "hexkey:$1" -binary | ${pkgs.coreutils}/bin/od -An -tx1 | ${pkgs.coreutils}/bin/tr -d ' \n'
    }

    k_secret_hex="$(printf '%s' "AWS4''${key_secret}" | ${pkgs.coreutils}/bin/od -An -tx1 | ${pkgs.coreutils}/bin/tr -d ' \n')"
    k_date="$(hmac_hex "$k_secret_hex" "$date_stamp")"
    k_region="$(hmac_hex "$k_date" "${s3Region}")"
    k_service="$(hmac_hex "$k_region" "s3")"
    k_signing="$(hmac_hex "$k_service" "aws4_request")"
    signature="$(hmac_hex "$k_signing" "$string_to_sign")"

    ${pkgs.curl}/bin/curl -fsS -X PUT "${s3Endpoint}/''${bucket}?cors" \
      -H "Content-MD5: ''${content_md5}" \
      -H "Host: ${s3Host}" \
      -H "x-amz-content-sha256: ''${payload_hash}" \
      -H "x-amz-date: ''${amz_date}" \
      -H "Authorization: AWS4-HMAC-SHA256 Credential=''${key_id}/''${scope}, SignedHeaders=''${signed_headers}, Signature=''${signature}" \
      -H "Content-Type: application/xml" \
      --data-binary "@''${xml_file}"
  '';

  corsCommand = name: bucket:
    if bucket.cors == null
    then ""
    else if corsKeyOf bucket == null
    then throw "services.garage.buckets.${name}.cors requires a key with owner = true (PutBucketCors needs owner permission)."
    else let
      key = corsKeyOf bucket;
    in ''
      echo "garage: applying CORS rules to bucket ${bucket.name}"
      ${putCorsScript} ${escapeShellArg bucket.name} ${corsXmlFile name bucket} ${escapeShellArg key.id} ${escapeShellArg key.secret}
    '';

  bucketCommands = name: bucket: ''
    garage bucket create ${escapeShellArg bucket.name} 2>/dev/null \
      || echo "garage: bucket ${bucket.name} already exists"
    ${grantCommands bucket}
    ${optionalString bucket.website "garage bucket website --allow ${escapeShellArg bucket.name}"}
    ${corsCommand name bucket}
  '';

  bucketsInit = pkgs.writeShellScriptBin "garage-buckets-init" ''
    set -euo pipefail
    garage() { ${garageCli}/bin/garage "$@"; }
    ${concatStringsSep "\n" (mapAttrsToList bucketCommands cfg.buckets)}
  '';

  garageInit = pkgs.writeShellScriptBin "garage-init" ''
    set -euo pipefail
    garage() { ${garageCli}/bin/garage "$@"; }
    status_out="$(garage status)"
    if printf '%s\n' "$status_out" | ${pkgs.gnugrep}/bin/grep -q "NO ROLE ASSIGNED"; then
      nodeId="$(garage node id -q | ${pkgs.coreutils}/bin/cut -d@ -f1)"
      garage layout assign -z dc1 -c 1G "$nodeId"
      version="$(garage layout show | ${pkgs.gnugrep}/bin/grep -oiE 'version[: ]+[0-9]+' | ${pkgs.gnugrep}/bin/grep -oE '[0-9]+' | head -n1)"
      garage layout apply --version "$((version + 1))"
    else
      echo "garage: node already has a role assigned, nothing to do"
    fi
    ${optionalString (cfg.buckets != {}) "${bucketsInit}/bin/garage-buckets-init"}
    ${optionalString (cfg.initScript != null) cfg.initScript}
  '';
in {
  options = {
    services.garage = with types; {
      enable = mkEnableOption "Garage Object Storage (S3 compatible)";

      package = mkOption {
        type = package;
        default = pkgs.garage_2;
        defaultText = "pkgs.garage_2";
        description = "Garage package to use.";
      };

      logLevel = mkOption {
        type = enum ["error" "warn" "info" "debug" "trace"];
        default = "info";
        description = "Garage log level (sets RUST_LOG=garage=<level>).";
      };

      extraEnvironment = mkOption {
        type = attrsOf str;
        default = {};
        example = {RUST_BACKTRACE = "1";};
        description = "Extra environment variables to pass to the Garage server.";
      };

      environmentFile = mkOption {
        type = nullOr str;
        default = null;
        description = "Runtime path to an environment file passed to Garage.";
      };

      initScript = mkOption {
        type = nullOr lines;
        default = null;
        description = "Optional shell commands run at the end of garage-init after layout and buckets are provisioned.";
      };

      settings = mkOption {
        description = "Garage configuration, see <https://garagehq.deuxfleurs.fr/documentation/reference-manual/configuration/>.";
        type = submodule {
          freeformType = toml.type;
          options = {
            metadata_dir = mkOption {
              type = str;
              default = "${config.dir.data}/garage/meta";
              description = "Metadata directory, put this on a fast disk if possible.";
            };
            data_dir = mkOption {
              type = either str (listOf attrs);
              default = "${config.dir.data}/garage/data";
              description = "Directory in which Garage stores object data blocks.";
            };
          };
        };
      };

      s3PublicHost = mkOption {
        type = str;
        default = "s3.${config.project.domainSuffix}";
        description = "Public hostname fronting the Garage S3 API.";
      };

      adminPublicHost = mkOption {
        type = str;
        default = "garage-admin.${config.project.domainSuffix}";
        description = "Public hostname fronting the Garage Admin API.";
      };

      s3PublicEndpoint = mkOption {
        type = str;
        default = "https://${cfg.s3PublicHost}";
        defaultText = "https://\${config.services.garage.s3PublicHost}";
        description = "Public HTTPS endpoint for the S3 API.";
      };

      buckets = mkOption {
        default = {};
        description = "Buckets to provision on `garage-init`: create, grant keys, expose as a website, apply CORS.";
        type = attrsOf (submodule ({name, ...}: {
          options = {
            name = mkOption {
              type = str;
              default = name;
              description = "Bucket name (defaults to the attribute name).";
            };
            website = mkOption {
              type = bool;
              default = false;
              description = "Expose the bucket for anonymous reads via the web endpoint.";
            };
            keys = mkOption {
              default = [];
              description = "S3 keys to import and grant on this bucket.";
              type = listOf (submodule {
                options = {
                  id = mkOption {
                    type = str;
                    description = "Access key id (garage format: 'GK' + 24 hex).";
                  };
                  secret = mkOption {
                    type = str;
                    description = "Secret key (garage format: 64 hex).";
                  };
                  name = mkOption {
                    type = str;
                    default = "dev";
                    description = "Human-readable key name in garage.";
                  };
                  read = mkOption {
                    type = bool;
                    default = true;
                  };
                  write = mkOption {
                    type = bool;
                    default = true;
                  };
                  owner = mkOption {
                    type = bool;
                    default = false;
                  };
                };
              });
            };
            cors = mkOption {
              default = null;
              description = "CORS rule applied to the bucket via S3 PutBucketCors. Requires at least one owner key.";
              type = nullOr (submodule {
                options = {
                  allowedOrigins = mkOption {
                    type = listOf str;
                    description = "Origins allowed to call the bucket from a browser.";
                  };
                  allowedMethods = mkOption {
                    type = listOf str;
                    default = ["GET" "PUT" "HEAD"];
                  };
                  allowedHeaders = mkOption {
                    type = listOf str;
                    default = ["*"];
                  };
                  exposeHeaders = mkOption {
                    type = listOf str;
                    default = [];
                  };
                  maxAgeSeconds = mkOption {
                    type = int;
                    default = 3600;
                  };
                };
              });
            };
          };
        }));
      };
    };
  };

  config = mkMerge [
    (mkIf cfg.enable {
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
        command = "${garageBin} -c ${configFile} server";
        dirs =
          {
            ${cfg.settings.metadata_dir}.mode = "0755";
          }
          // optionalAttrs (isString cfg.settings.data_dir) {
            ${cfg.settings.data_dir}.mode = "0755";
          };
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
          AWS_ENDPOINT_URL_S3 = s3Endpoint;
          AWS_DEFAULT_REGION = s3Region;
        };
      };

      programs.taskfile.config.tasks.garage-init = {
        desc = "Provision dev object storage: apply the single-node layout, then create buckets/keys/website/CORS";
        cmds = ["${garageInit}/bin/garage-init"];
      };
    })
  ];
}
