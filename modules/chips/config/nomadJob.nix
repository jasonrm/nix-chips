args @ {
  system,
  pkgs,
  lib,
  config,
  options,
  ...
}:
with lib; let
  targetPkgs = args.targetPkgs or pkgs;
  deploy =
    args.deploy
    or {
      env = "default";
      namespace = "default";
      baseDomain = "preview.example.com";
      src = null;
      targetSystem = "x86_64-linux";
      rev = "";
    };
  cfg = config.nomadJobs;

  secondsToNs = s: s * 1000000000;
  envKeyRegex = "[A-Za-z_][A-Za-z0-9_]*";
  isValidEnvKey = k: builtins.match envKeyRegex k != null;

  compactAttrs = attrs: filterAttrs (_: v: v != null) attrs;

  # Strip Nix string context recursively before JSON serialization.
  stripContext = v:
    if isDerivation v
    then builtins.unsafeDiscardStringContext v.outPath
    else if isString v
    then builtins.unsafeDiscardStringContext v
    else if isPath v
    then builtins.unsafeDiscardStringContext (toString v)
    else if isList v
    then map stripContext v
    else if isAttrs v
    then mapAttrs (_: stripContext) v
    else v;

  # Recursively harvest Nix string context and derivation objects from a value.
  harvestValue = v:
    if isDerivation v
    then let
      drvPath = builtins.unsafeDiscardStringContext v.drvPath;
      outPath = builtins.unsafeDiscardStringContext v.outPath;
      isNoarch = (v.allowedReferences or null) == [] || (v.allowedRequisites or null) == [];
    in {
      drvs = [
        {
          inherit drvPath outPath isNoarch;
          ref = outPath;
          outputs = v.outputs or ["out"];
          system = v.system or null;
          raw = v;
          isKnownDrv = true;
        }
      ];
      paths = [];
    }
    else if isString v
    then let
      ctx = builtins.getContext v;
      names = builtins.attrNames ctx;
      drvNames = builtins.filter (k: !(ctx.${k}.path or false) && hasSuffix ".drv" k) names;
      pathNames = builtins.filter (k: ctx.${k}.path or false) names;
    in {
      drvs =
        map (k: let
          drvPath = builtins.unsafeDiscardStringContext k;
        in {
          inherit drvPath;
          outPath = null;
          ref = drvPath;
          outputs = ctx.${k}.outputs or ["out"];
          system = null;
          isNoarch = false;
          raw = null;
          isKnownDrv = false;
        })
        drvNames;
      paths = map (k: {storePath = builtins.unsafeDiscardStringContext k;}) pathNames;
    }
    else if isPath v
    then harvestValue "${v}"
    else if isList v
    then let
      children = map harvestValue v;
    in {
      drvs = concatMap (c: c.drvs) children;
      paths = concatMap (c: c.paths) children;
    }
    else if isAttrs v
    then let
      children = mapAttrsToList (_: harvestValue) v;
    in {
      drvs = concatMap (c: c.drvs) children;
      paths = concatMap (c: c.paths) children;
    }
    else {
      drvs = [];
      paths = [];
    };

  describePackage = pkg:
    if isDerivation pkg
    then {
      ref = builtins.unsafeDiscardStringContext (toString pkg);
      drvPath = builtins.unsafeDiscardStringContext pkg.drvPath;
      storePath = builtins.unsafeDiscardStringContext pkg.outPath;
      outputs = pkg.outputs or ["out"];
      system = pkg.system or null;
      isDerivation = true;
    }
    else {
      ref = builtins.unsafeDiscardStringContext (toString pkg);
      drvPath = null;
      storePath = null;
      outputs = [];
      system = null;
      isDerivation = false;
    };

  # Compute deterministic port using pure Nix SHA-256 + lib.fromHexString.
  computeDeterministicPort = envSlug: portName: ds: let
    seed =
      if ds.seed != null
      then ds.seed
      else if ds.stride > 1 || ds.offset > 0
      then envSlug
      else "${envSlug}:${portName}";
    hash = builtins.hashString "sha256" seed;
    rawInt = lib.fromHexString (builtins.substring 0 8 hash);
    slot = lib.mod rawInt ds.slots;
  in
    ds.base + slot * ds.stride + ds.offset;

  # Render safe double-quoted dotenv lines in Nomad consul-template syntax.
  # Avoids Go `toJSON` HTML escaping (\u0026) while safely escaping \, ", $, \r, \n.
  renderDotenvValueExpr = valueExpr: ''{{ ${valueExpr} | replaceAll "\\" "\\\\" | replaceAll "\"" "\\\"" | replaceAll "$" "\\$" | replaceAll "\r" "\\r" | replaceAll "\n" "\\n" }}'';

  renderNomadVarDotenvTemplate = varPath: keys:
    if keys == null
    then ''
      {{- with nomadVar "${varPath}" -}}
      {{- range .Tuples }}
      {{ .K }}="${renderDotenvValueExpr ".V"}"
      {{- end }}
      {{- end }}
    ''
    else let
      keyFilter = concatMapStringsSep " " (k: "(eq .K \"${k}\")") keys;
    in ''
      {{- with nomadVar "${varPath}" -}}
      {{- range .Tuples }}
      {{- if or ${keyFilter} }}
      {{ .K }}="${renderDotenvValueExpr ".V"}"
      {{- end }}
      {{- end }}
      {{- end }}
    '';

  normalizeSecretDest = dest:
    if hasPrefix "secrets/" dest || hasPrefix "local/" dest
    then dest
    else "secrets/${dest}";

  deterministicStaticSubmodule = types.submodule {
    options = {
      seed = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Seed string hashed with SHA-256 (defaults to deploy.env for multi-port stride, or `<deploy.env>:<portName>`).";
      };
      base = mkOption {
        type = types.port;
        default = 13000;
        description = "Base port of the deterministic slot range.";
      };
      slots = mkOption {
        type = types.ints.positive;
        default = 2300;
        description = "Number of deterministic slots.";
      };
      stride = mkOption {
        type = types.ints.positive;
        default = 1;
        description = "Number of contiguous ports reserved per slot.";
      };
      offset = mkOption {
        type = types.ints.unsigned;
        default = 0;
        description = "Zero-based port offset within the slot (must be < stride).";
      };
    };
  };

  portSubmodule = types.submodule {
    options = {
      static = mkOption {
        type = types.nullOr types.port;
        default = null;
        description = "Static host port to reserve. Leave null for a dynamic port.";
      };
      deterministicStatic = mkOption {
        type = types.nullOr deterministicStaticSubmodule;
        default = null;
        description = "Deterministically compute a static port via SHA-256 + lib.fromHexString.";
      };
      to = mkOption {
        type = types.nullOr types.port;
        default = null;
        description = "Container/mapped target port (used in bridge mode or port mapping).";
      };
    };
  };

  routeSubmodule = types.submodule {
    options = {
      host = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Exact hostname to route to this service (emits urlprefix-<host>/).";
      };
      hostSuffix = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Hostname suffix to route to this service (e.g. .eng-4120.preview.example.com; emits urlprefix-suffix-<suffix>/).";
      };
      path = mkOption {
        type = types.str;
        default = "/";
        description = "URL path prefix for the route tag.";
      };
    };
  };

  checkSubmodule = types.submodule {
    options = {
      name = mkOption {
        type = types.str;
        default = "health";
        description = "Check name.";
      };
      type = mkOption {
        type = types.enum ["http" "tcp"];
        default = "http";
        description = "Nomad service check type.";
      };
      path = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "HTTP check path (required when type = \"http\").";
      };
      port = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Port label to check; defaults to the parent service's port.";
      };
      intervalSeconds = mkOption {
        type = types.ints.positive;
        default = 10;
        description = "Check interval in seconds.";
      };
      timeoutSeconds = mkOption {
        type = types.ints.positive;
        default = 2;
        description = "Check timeout in seconds.";
      };
      headers = mkOption {
        type = types.attrsOf (types.listOf types.str);
        default = {};
        description = "Optional HTTP headers sent with HTTP checks.";
      };
    };
  };

  serviceSubmodule = types.submodule ({name, ...}: {
    options = {
      name = mkOption {
        type = types.str;
        default = name;
        description = "Nomad service name.";
      };
      port = mkOption {
        type = types.str;
        description = "Port label from the task group's network.ports.";
      };
      provider = mkOption {
        type = types.enum ["nomad" "consul"];
        default = "nomad";
        description = "Service discovery provider.";
      };
      addressMode = mkOption {
        type = types.nullOr (types.enum ["auto" "host" "driver" "alloc"]);
        default = null;
        description = "Nomad service address mode.";
      };
      address = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Explicit service registration address.";
      };
      routes = mkOption {
        type = types.listOf routeSubmodule;
        default = [];
        description = "Structured HAProxy/ingress routes translated into Nomad service tags.";
      };
      tlsDomains = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "TLS SAN domains (including wildcards) emitted as tls-domain-<domain> tags for HAProxy ACME.";
      };
      tags = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "Additional raw Nomad service tags.";
      };
      checks = mkOption {
        type = types.listOf checkSubmodule;
        default = [];
        description = "Nomad service health checks.";
      };
    };
  });

  templateSubmodule = types.submodule {
    options = {
      destination = mkOption {
        type = types.str;
        description = "Destination path relative to the task allocation directory (e.g. local/nginx.conf or secrets/.env).";
      };
      data = mkOption {
        type = types.str;
        description = "Inline consul-template / Nomad template contents.";
      };
      changeMode = mkOption {
        type = types.enum ["restart" "signal" "noop"];
        default = "restart";
        description = "Action taken when the rendered template changes.";
      };
      changeSignal = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Signal sent when changeMode = \"signal\" (e.g. SIGHUP).";
      };
      env = mkOption {
        type = types.bool;
        default = false;
        description = "Load rendered KEY=VALUE lines into the task environment.";
      };
      perms = mkOption {
        type = types.str;
        default = "0644";
        description = "File mode for the rendered file.";
      };
    };
  };

  secretEnvSpecSubmodule = types.submodule {
    options = {
      path = mkOption {
        type = types.str;
        description = "Nomad Variable path (e.g. nomad/jobs/demo).";
      };
      keys = mkOption {
        type = types.nullOr (types.listOf types.str);
        default = null;
        description = "Optional subset of keys to emit; null exports all tuples.";
      };
      env = mkOption {
        type = types.bool;
        default = false;
        description = "Load rendered KEY=VALUE lines into the task environment.";
      };
      perms = mkOption {
        type = types.str;
        default = "0600";
        description = "File permissions for the rendered secret file.";
      };
      changeMode = mkOption {
        type = types.enum ["restart" "signal" "noop"];
        default = "restart";
        description = "Action taken when Nomad Variable values change.";
      };
      changeSignal = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Signal sent when changeMode = \"signal\".";
      };
    };
  };

  envFromVarSpecSubmodule = types.submodule {
    options = {
      path = mkOption {
        type = types.str;
        description = "Nomad Variable path loaded into the task environment.";
      };
      keys = mkOption {
        type = types.nullOr (types.listOf types.str);
        default = null;
        description = "Optional subset of keys to export into task env; null exports all tuples.";
      };
      destination = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Optional destination template path (defaults to secrets/vars-<n>.env).";
      };
      changeMode = mkOption {
        type = types.enum ["restart" "signal" "noop"];
        default = "restart";
        description = "Action taken when Nomad Variable values change.";
      };
      changeSignal = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Signal sent when changeMode = \"signal\".";
      };
    };
  };

  serviceEndpointSubmodule = types.submodule {
    options = {
      service = mkOption {
        type = types.str;
        description = "Nomad service name to resolve via `nomadService`.";
      };
      scheme = mkOption {
        type = types.str;
        default = "http";
        description = "URL scheme prefix when `format` is null (use \"\" for bare host:port).";
      };
      path = mkOption {
        type = types.str;
        default = "";
        description = "URL path/query suffix appended after port when `format` is null.";
      };
      format = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Custom Go-template value expression (e.g. \"http://{{ .Address }}:{{ .Port }}/api\").";
      };
      changeMode = mkOption {
        type = types.enum ["restart" "signal" "noop"];
        default = "restart";
        description = "Action taken when resolved service endpoints change.";
      };
      changeSignal = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Signal sent when changeMode = \"signal\".";
      };
    };
  };

  volumeMountSubmodule = types.submodule {
    options = {
      volume = mkOption {
        type = types.str;
        description = "Group volume name.";
      };
      destination = mkOption {
        type = types.str;
        description = "Mount destination inside the task.";
      };
      readOnly = mkOption {
        type = types.bool;
        default = false;
        description = "Mount read-only.";
      };
    };
  };

  taskSubmodule = types.submodule {
    options = {
      driver = mkOption {
        type = types.str;
        default = "nix";
        description = "Nomad task driver (defaults to nomad-driver-nix).";
      };
      user = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Unix user to run the task as.";
      };
      packages = mkOption {
        type = types.listOf (types.either types.package types.str);
        default = [];
        description = "Nix packages (derivations or flake refs such as #haproxy) installed into the task profile.";
      };
      nixpkgs = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Override nixpkgs flake ref for #-prefixed packages in nomad-driver-nix.";
      };
      command = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Executable command to run (must be on PATH from packages or absolute path). Mutually exclusive with `script`.";
      };
      script = mkOption {
        type = types.nullOr types.lines;
        default = null;
        description = "Inline bash script wrapped with `set -euo pipefail` using targetPkgs.bash and targetPkgs.coreutils. Mutually exclusive with `command`.";
      };
      args = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "Arguments passed to command (or positional script args when `script` is used).";
      };
      bind = mkOption {
        type = types.attrsOf types.str;
        default = {};
        description = "Read-write host -> container bind mounts for nomad-driver-nix.";
      };
      bindReadOnly = mkOption {
        type = types.attrsOf types.str;
        default = {};
        description = "Read-only host -> container bind mounts for nomad-driver-nix.";
      };
      capAdd = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "Additional Linux capabilities for nomad-driver-nix.";
      };
      capDrop = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "Dropped Linux capabilities for nomad-driver-nix.";
      };
      pidMode = mkOption {
        type = types.nullOr (types.enum ["private" "host"]);
        default = null;
        description = "Linux PID namespace isolation mode.";
      };
      ipcMode = mkOption {
        type = types.nullOr (types.enum ["private" "host"]);
        default = null;
        description = "Linux IPC namespace isolation mode.";
      };
      sandbox = mkOption {
        type = types.nullOr types.bool;
        default = null;
        description = "Optional nomad-driver-nix sandbox flag.";
      };
      extraConfig = mkOption {
        type = types.attrs;
        default = {};
        description = "Additional driver-specific config keys merged into Task.Config.";
      };
      env = mkOption {
        type = types.attrsOf types.str;
        default = {};
        description = "Environment variables passed to the task.";
      };
      templates = mkOption {
        type = types.listOf templateSubmodule;
        default = [];
        description = "Nomad template stanzas.";
      };
      secretEnv = mkOption {
        type = types.attrsOf (types.either types.str secretEnvSpecSubmodule);
        default = {};
        description = "Map of destination path (e.g. `secrets/.env`) -> Nomad Variable path or spec generating safe dotenv templates.";
      };
      envFromVars = mkOption {
        type = types.listOf (types.either types.str envFromVarSpecSubmodule);
        default = [];
        description = "Nomad Variable paths (or specs) automatically rendered into `secrets/*.env` with `env = true`.";
      };
      serviceEndpoints = mkOption {
        type = types.attrsOf (types.either types.str serviceEndpointSubmodule);
        default = {};
        description = "Map of env var name -> Nomad service name or endpoint spec rendered via `nomadService` into `local/endpoints.env`.";
      };
      volumeMounts = mkOption {
        type = types.listOf volumeMountSubmodule;
        default = [];
        description = "Volume mounts referencing task group volumes.";
      };
      resources = {
        cpu = mkOption {
          type = types.ints.positive;
          default = 200;
          description = "CPU reservation in MHz.";
        };
        memory = mkOption {
          type = types.ints.positive;
          default = 256;
          description = "Memory reservation in MB.";
        };
        memoryMax = mkOption {
          type = types.nullOr types.ints.positive;
          default = null;
          description = "Optional memory oversubscription cap in MB.";
        };
      };
      lifecycle = mkOption {
        type = types.nullOr (types.submodule {
          options = {
            hook = mkOption {
              type = types.enum ["prestart" "poststart" "poststop"];
              description = "Lifecycle hook phase.";
            };
            sidecar = mkOption {
              type = types.bool;
              default = false;
              description = "Keep running alongside main tasks.";
            };
          };
        });
        default = null;
        description = "Optional Nomad task lifecycle hook.";
      };
      killTimeoutSeconds = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        description = "Graceful stop timeout in seconds.";
      };
      killSignal = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Signal used to stop the task.";
      };
    };

    config = {
      driver = mkIf (cfg.defaults.task.driver != null) (mkDefault cfg.defaults.task.driver);
      user = mkIf (cfg.defaults.task.user != null) (mkDefault cfg.defaults.task.user);
      nixpkgs = mkIf (cfg.defaults.task.nixpkgs != null) (mkDefault cfg.defaults.task.nixpkgs);
      env = mapAttrs (_: mkDefault) cfg.defaults.task.env;
      resources = {
        cpu = mkIf (cfg.defaults.task.resources.cpu != null) (mkDefault cfg.defaults.task.resources.cpu);
        memory = mkIf (cfg.defaults.task.resources.memory != null) (mkDefault cfg.defaults.task.resources.memory);
        memoryMax = mkIf (cfg.defaults.task.resources.memoryMax != null) (mkDefault cfg.defaults.task.resources.memoryMax);
      };
    };
  };

  volumeSubmodule = types.submodule ({name, ...}: {
    options = {
      name = mkOption {
        type = types.str;
        default = name;
        description = "Volume alias referenced by task volumeMounts.";
      };
      type = mkOption {
        type = types.enum ["host" "csi"];
        default = "host";
        description = "Nomad volume type.";
      };
      source = mkOption {
        type = types.str;
        description = "Nomad host volume or CSI volume source name.";
      };
      readOnly = mkOption {
        type = types.bool;
        default = false;
        description = "Attach volume read-only.";
      };
      accessMode = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Optional volume access mode (e.g. single-node-single-writer).";
      };
      attachmentMode = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Optional volume attachment mode (e.g. file-system).";
      };
    };
  });

  updatePolicySubmodule = types.submodule {
    options = {
      maxParallel = mkOption {
        type = types.ints.unsigned;
        default = 1;
      };
      healthCheck = mkOption {
        type = types.enum ["checks" "task_states" "manual"];
        default = "checks";
      };
      minHealthyTimeSeconds = mkOption {
        type = types.ints.positive;
        default = 5;
      };
      healthyDeadlineSeconds = mkOption {
        type = types.ints.positive;
        default = 180;
      };
      progressDeadlineSeconds = mkOption {
        type = types.ints.positive;
        default = 300;
      };
      autoRevert = mkOption {
        type = types.bool;
        default = true;
      };
    };
  };

  restartPolicySubmodule = types.submodule {
    options = {
      attempts = mkOption {
        type = types.ints.positive;
        default = 2;
      };
      intervalSeconds = mkOption {
        type = types.ints.positive;
        default = 300;
      };
      delaySeconds = mkOption {
        type = types.ints.unsigned;
        default = 15;
      };
      mode = mkOption {
        type = types.enum ["delay" "fail"];
        default = "fail";
      };
    };
  };

  mkGroupSubmodule = jobType:
    types.submodule {
      options = {
        count = mkOption {
          type = types.ints.unsigned;
          default = 1;
          description = "Desired allocation count.";
        };
        allocDirs = mkOption {
          type = types.listOf types.str;
          default = [];
          description = "Allocation directories created automatically by an injected `init-dirs` prestart task.";
        };
        network = {
          mode = mkOption {
            type = types.enum ["host" "bridge" "none"];
            default = "host";
            description = "Task group network mode.";
          };
          ports = mkOption {
            type = types.attrsOf portSubmodule;
            default = {};
            description = "Named ports allocated for the task group.";
          };
        };
        update = mkOption {
          type = types.nullOr updatePolicySubmodule;
          default =
            if jobType == "batch"
            then null
            else {
              maxParallel = 1;
              healthCheck = "checks";
              minHealthyTimeSeconds = 5;
              healthyDeadlineSeconds = 180;
              progressDeadlineSeconds = 300;
              autoRevert = true;
            };
          description = "Rolling update policy (automatically null for batch jobs).";
        };
        restart = mkOption {
          type = types.nullOr restartPolicySubmodule;
          default = null;
          description = "Optional task group restart policy.";
        };
        volumes = mkOption {
          type = types.attrsOf volumeSubmodule;
          default = {};
          description = "Volumes attached to the task group.";
        };
        services = mkOption {
          type = types.attrsOf serviceSubmodule;
          default = {};
          description = "Nomad services exposed by the task group.";
        };
        tasks = mkOption {
          type = types.attrsOf taskSubmodule;
          default = {};
          description = "Tasks executed inside the task group.";
        };
      };

      config = {
        network.mode = mkIf (cfg.defaults.group.network.mode != null) (mkDefault cfg.defaults.group.network.mode);
        update =
          mkIf (jobType != "batch" && cfg.defaults.group.update != null)
          (mkDefault cfg.defaults.group.update);
        restart = mkIf (cfg.defaults.group.restart != null) (mkDefault cfg.defaults.group.restart);
      };
    };

  ageFileType = types.either types.path types.str;

  variableBindingSubmodule = types.submodule {
    options = {
      source = mkOption {
        type = ageFileType;
        description = "Path to an Arcanum-encrypted .env.age file (ciphertext only; never decrypted during Nix eval).";
      };
      key = mkOption {
        type = types.strMatching envKeyRegex;
        description = "Variable key to extract from the decrypted .env file.";
      };
    };
  };

  variableSubmodule = types.submodule ({
    name,
    config,
    ...
  }: {
    options = {
      path = mkOption {
        type = types.str;
        default = name;
        description = "Nomad Variable path (e.g. nomad/jobs/<job-name> or nomad/jobs).";
      };
      baseFile = mkOption {
        type = types.nullOr ageFileType;
        default = null;
        description = "Optional Arcanum .env.age file whose KEY=VALUE pairs form the base Nomad Variable items.";
      };
      envFiles = mkOption {
        type = types.listOf ageFileType;
        default = [];
        description = "Additional Arcanum .env.age files merged in order into the Nomad Variable items.";
      };
      rawFiles = mkOption {
        type = types.attrsOf ageFileType;
        default = {};
        description = "Map of Nomad Variable item name -> Arcanum .age ciphertext file whose raw decrypted content is stored under that key.";
      };
      fromFile = mkOption {
        type = types.nullOr ageFileType;
        default = null;
        description = "Arcanum .env.age file from which `pick` keys are extracted into `bindings`.";
      };
      pick = mkOption {
        type = types.attrsOf (types.strMatching envKeyRegex);
        default = {};
        description = "Map of output Nomad Variable key -> source key inside `fromFile` (expanded into `bindings`).";
      };
      bindings = mkOption {
        type = types.attrsOf variableBindingSubmodule;
        default = {};
        description = "Map of output Nomad Variable item name -> { source = <.env.age>; key = \"...\"; }.";
      };
      staticItems = mkOption {
        type = types.attrsOf types.str;
        default = {};
        description = "Non-secret string items merged last into the Nomad Variable (e.g. hostnames or flags). Never put secrets here.";
      };
      purgeOnRemove = mkOption {
        type = types.bool;
        default = false;
        description = "Delete this Nomad Variable when `deploy rm` removes the job.";
      };
    };

    config = mkIf (config.fromFile != null && config.pick != {}) {
      bindings = mapAttrs (_: srcKey:
        mkDefault {
          source = config.fromFile;
          key = srcKey;
        })
      config.pick;
    };
  });

  constraintSubmodule = types.submodule {
    options = {
      attribute = mkOption {
        type = types.str;
        description = "Left-hand Nomad node attribute (e.g. \${node.unique.name}).";
      };
      operator = mkOption {
        type = types.str;
        default = "=";
        description = "Nomad constraint operand.";
      };
      value = mkOption {
        type = types.str;
        description = "Right-hand constraint value.";
      };
    };
  };

  urlSubmodule = types.submodule {
    options = {
      label = mkOption {
        type = types.str;
        description = "Short display label (e.g. Web, API, Logs).";
      };
      url = mkOption {
        type = types.str;
        description = "Full clickable URL.";
      };
    };
  };

  defaultsSubmodule = types.submodule {
    options = {
      namespace = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Default Nomad namespace for all jobs.";
      };
      region = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Default Nomad region for all jobs.";
      };
      datacenters = mkOption {
        type = types.nullOr (types.listOf types.str);
        default = null;
        description = "Default Nomad datacenters for all jobs.";
      };
      type = mkOption {
        type = types.nullOr (types.enum ["service" "batch" "system"]);
        default = null;
        description = "Default Nomad job type for all jobs.";
      };
      envScoped = mkOption {
        type = types.nullOr types.bool;
        default = null;
        description = "Default envScoped setting for all jobs.";
      };
      targetHost = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Default targetHost SSH Nix store URI for all jobs.";
      };
      targetSystem = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Default targetSystem for all jobs.";
      };
      constraints = mkOption {
        type = types.listOf constraintSubmodule;
        default = [];
        description = "Default placement constraints for all jobs.";
      };
      meta = mkOption {
        type = types.attrsOf types.str;
        default = {};
        description = "Default Job.Meta entries merged into every job.";
      };
      localArtifacts = mkOption {
        type = types.attrsOf types.package;
        default = {};
        description = "Default local artifacts merged into every job.";
      };
      variables = mkOption {
        type = types.attrsOf variableSubmodule;
        default = {};
        description = "Default Nomad Variables merged into every job.";
      };
      group = {
        network.mode = mkOption {
          type = types.nullOr (types.enum ["host" "bridge" "none"]);
          default = null;
          description = "Default task group network mode.";
        };
        update = mkOption {
          type = types.nullOr updatePolicySubmodule;
          default = null;
          description = "Default rolling update policy for non-batch jobs.";
        };
        restart = mkOption {
          type = types.nullOr restartPolicySubmodule;
          default = null;
          description = "Default task group restart policy.";
        };
      };
      task = {
        driver = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Default Nomad task driver.";
        };
        user = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Default Unix user for all tasks.";
        };
        nixpkgs = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Default nixpkgs flake ref for #-prefixed packages.";
        };
        env = mkOption {
          type = types.attrsOf types.str;
          default = {};
          description = "Default environment variables merged into every task.";
        };
        resources = {
          cpu = mkOption {
            type = types.nullOr types.ints.positive;
            default = null;
            description = "Default task CPU reservation in MHz.";
          };
          memory = mkOption {
            type = types.nullOr types.ints.positive;
            default = null;
            description = "Default task memory reservation in MB.";
          };
          memoryMax = mkOption {
            type = types.nullOr types.ints.positive;
            default = null;
            description = "Default task memoryMax in MB.";
          };
        };
      };
    };
  };

  jobSubmodule = types.submodule ({
    name,
    config,
    ...
  }: {
    options = {
      app = mkOption {
        type = types.str;
        default = name;
        description = "Logical application name used for metadata and default job naming.";
      };
      envScoped = mkOption {
        type = types.bool;
        default = true;
        description = "When true, append -<deploy.env> to the default jobName for per-branch previews.";
      };
      jobName = mkOption {
        type = types.str;
        default =
          if config.envScoped
          then "${config.app}-${deploy.env}"
          else config.app;
        description = "Nomad Job ID and Name.";
      };
      namespace = mkOption {
        type = types.str;
        default = deploy.namespace;
        description = "Target Nomad namespace (overridden by --namespace or NOMAD_NAMESPACE).";
      };
      region = mkOption {
        type = types.str;
        default = "global";
        description = "Target Nomad region.";
      };
      datacenters = mkOption {
        type = types.listOf types.str;
        default = ["dc1"];
        description = "Target Nomad datacenters.";
      };
      type = mkOption {
        type = types.enum ["service" "batch" "system"];
        default = "service";
        description = "Nomad job scheduler type.";
      };
      targetHost = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "SSH Nix store URI for copying local artifacts and building targetSystem derivations (e.g. ssh-ng://build-host).";
      };
      targetSystem = mkOption {
        type = types.str;
        default = deploy.targetSystem;
        description = "Target Linux system architecture of the Nomad client nodes.";
      };
      constraints = mkOption {
        type = types.listOf constraintSubmodule;
        default = [];
        description = "Job-level Nomad placement constraints.";
      };
      meta = mkOption {
        type = types.attrsOf types.str;
        default = {};
        description = "Additional Job.Meta key-value pairs (chips_* keys are reserved).";
      };
      urls = mkOption {
        type = types.listOf urlSubmodule;
        default = [];
        description = "Primary user-facing URLs printed after deploy and recorded in Job.Meta for `deploy ls` / `deploy open`.";
      };
      mkBuild = mkOption {
        type = types.nullOr (types.functionTo types.attrs);
        default = null;
        description = "Function `(src: { ... })` building local artifacts when a source tree is supplied via `deploy.src` or `withContext`.";
      };
      build = mkOption {
        type = types.attrsOf types.package;
        readOnly = true;
        default =
          if config.mkBuild != null && deploy.src != null
          then config.mkBuild deploy.src
          else {};
        description = "Evaluated build outputs from `mkBuild` when `deploy.src` is provided.";
      };
      localArtifacts = mkOption {
        type = types.attrsOf types.package;
        default = {};
        description = "Platform-independent derivations built locally on the developer host and copied to targetHost via `nix copy`.";
      };
      variables = mkOption {
        type = types.attrsOf variableSubmodule;
        default = {};
        description = "Arcanum-backed Nomad Variables synced before submitting the job (plaintext never enters /nix/store).";
      };
      groups = mkOption {
        type = types.attrsOf (mkGroupSubmodule config.type);
        default = {};
        description = "Nomad task groups.";
      };
    };

    config = {
      namespace = mkIf (cfg.defaults.namespace != null) (mkDefault cfg.defaults.namespace);
      region = mkIf (cfg.defaults.region != null) (mkDefault cfg.defaults.region);
      datacenters = mkIf (cfg.defaults.datacenters != null) (mkDefault cfg.defaults.datacenters);
      type = mkIf (cfg.defaults.type != null) (mkDefault cfg.defaults.type);
      envScoped = mkIf (cfg.defaults.envScoped != null) (mkDefault cfg.defaults.envScoped);
      targetHost = mkIf (cfg.defaults.targetHost != null) (mkDefault cfg.defaults.targetHost);
      targetSystem = mkIf (cfg.defaults.targetSystem != null) (mkDefault cfg.defaults.targetSystem);
      constraints = mkIf (cfg.defaults.constraints != []) (mkDefault cfg.defaults.constraints);
      meta = mapAttrs (_: mkDefault) cfg.defaults.meta;
      localArtifacts = mapAttrs (_: mkDefault) cfg.defaults.localArtifacts;
      variables = mapAttrs (_: v:
        mkDefault {
          inherit (v) path baseFile envFiles rawFiles fromFile pick bindings staticItems purgeOnRemove;
        })
      cfg.defaults.variables;
    };
  });

  renderRouteTag = route: let
    suffix =
      if hasPrefix "/" route.path
      then route.path
      else "/${route.path}";
  in
    if route.host != null
    then "urlprefix-${route.host}${suffix}"
    else "urlprefix-suffix-${route.hostSuffix}${suffix}";

  renderService = _: svc: let
    routeTags = map renderRouteTag svc.routes;
    tlsTags = map (d: "tls-domain-${d}") svc.tlsDomains;
    allTags = routeTags ++ tlsTags ++ svc.tags;
  in
    compactAttrs {
      Name = svc.name;
      PortLabel = svc.port;
      Provider = svc.provider;
      AddressMode = svc.addressMode;
      Address = svc.address;
      Tags =
        if allTags != []
        then allTags
        else null;
      Checks =
        if svc.checks != []
        then
          map (chk:
            compactAttrs {
              Name = chk.name;
              Type = chk.type;
              Path = chk.path;
              PortLabel =
                if chk.port != null
                then chk.port
                else svc.port;
              Interval = secondsToNs chk.intervalSeconds;
              Timeout = secondsToNs chk.timeoutSeconds;
              Header =
                if chk.headers != {}
                then chk.headers
                else null;
            })
          svc.checks
        else null;
    };

  expandTaskTemplates = task: let
    secretEnvTemplates =
      mapAttrsToList (dest: specOrPath: let
        spec =
          if isString specOrPath
          then {
            path = specOrPath;
            keys = null;
            env = false;
            perms = "0600";
            changeMode = "restart";
            changeSignal = null;
          }
          else specOrPath;
      in {
        destination = normalizeSecretDest dest;
        data = renderNomadVarDotenvTemplate spec.path spec.keys;
        inherit (spec) changeMode changeSignal env perms;
      })
      task.secretEnv;

    envFromVarTemplates =
      imap0 (idx: specOrPath: let
        spec =
          if isString specOrPath
          then {
            path = specOrPath;
            keys = null;
            destination = null;
            changeMode = "restart";
            changeSignal = null;
          }
          else specOrPath;
      in {
        destination =
          if spec.destination != null
          then spec.destination
          else "secrets/vars-${toString idx}.env";
        data = renderNomadVarDotenvTemplate spec.path spec.keys;
        inherit (spec) changeMode changeSignal;
        env = true;
        perms = "0600";
      })
      task.envFromVars;

    endpointTemplates =
      if task.serviceEndpoints == {}
      then []
      else let
        lines =
          mapAttrsToList (envVar: specOrSvc: let
            spec =
              if isString specOrSvc
              then {
                service = specOrSvc;
                scheme = "http";
                path = "";
                format = null;
                changeMode = "restart";
                changeSignal = null;
              }
              else specOrSvc;
            expr =
              if spec.format != null
              then spec.format
              else if spec.scheme != ""
              then "${spec.scheme}://{{ .Address }}:{{ .Port }}${spec.path}"
              else "{{ .Address }}:{{ .Port }}${spec.path}";
          in ''
            {{- range nomadService "${spec.service}" }}
            ${envVar}="${expr}"
            {{- end }}
          '')
          task.serviceEndpoints;
        firstSpec = let
          firstVal = head (attrValues task.serviceEndpoints);
        in
          if isString firstVal
          then {
            changeMode = "restart";
            changeSignal = null;
          }
          else firstVal;
      in [
        {
          destination = "local/endpoints.env";
          data = concatStrings lines;
          changeMode = firstSpec.changeMode;
          changeSignal = firstSpec.changeSignal;
          env = true;
          perms = "0644";
        }
      ];
  in
    task.templates ++ secretEnvTemplates ++ envFromVarTemplates ++ endpointTemplates;

  renderTask = name: task: let
    allTemplates = expandTaskTemplates task;
    effectiveCommand =
      if task.script != null
      then "bash"
      else task.command;
    effectiveArgs =
      if task.script != null
      then
        ["-euo" "pipefail" "-c" task.script]
        ++ optionals (task.args != []) (["bash"] ++ task.args)
      else task.args;
    effectivePackages =
      if task.script != null
      then task.packages ++ [targetPkgs.bash targetPkgs.coreutils]
      else task.packages;

    # Harvest derivations and store paths across ALL task fields.
    harvested = harvestValue {
      packages = effectivePackages;
      script = task.script;
      command = effectiveCommand;
      args = effectiveArgs;
      env = task.env;
      templates = allTemplates;
      extraConfig = task.extraConfig;
    };

    # Strip string context for driver package refs (deduped while preserving order).
    rawPkgRefs = map (pkg: builtins.unsafeDiscardStringContext (toString pkg)) effectivePackages;
    dedupPkgRefs = foldl' (acc: r:
      if elem r acc
      then acc
      else acc ++ [r]) []
    rawPkgRefs;

    bindList = mapAttrsToList (host: container: {${host} = container;}) task.bind;
    bindRoList = mapAttrsToList (host: container: {${host} = container;}) task.bindReadOnly;
    nixDriverConfig = stripContext (
      compactAttrs {
        command = effectiveCommand;
        args =
          if effectiveArgs != []
          then effectiveArgs
          else null;
        packages =
          if dedupPkgRefs != []
          then dedupPkgRefs
          else null;
        nixpkgs = task.nixpkgs;
        bind =
          if bindList != []
          then bindList
          else null;
        bind_read_only =
          if bindRoList != []
          then bindRoList
          else null;
        cap_add =
          if task.capAdd != []
          then task.capAdd
          else null;
        cap_drop =
          if task.capDrop != []
          then task.capDrop
          else null;
        pid_mode = task.pidMode;
        ipc_mode = task.ipcMode;
        sandbox = task.sandbox;
      }
      // task.extraConfig
    );
  in {
    inherit allTemplates;
    harvestedDrvs = harvested.drvs;
    harvestedPaths = harvested.paths;
    rendered = stripContext (compactAttrs {
      Name = name;
      Driver = task.driver;
      User = task.user;
      Config = nixDriverConfig;
      Env =
        if task.env != {}
        then task.env
        else null;
      Templates =
        if allTemplates != []
        then
          map (tmpl:
            compactAttrs {
              DestPath = tmpl.destination;
              EmbeddedTmpl = tmpl.data;
              ChangeMode = tmpl.changeMode;
              ChangeSignal = tmpl.changeSignal;
              Envvars = tmpl.env;
              Perms = tmpl.perms;
            })
          allTemplates
        else null;
      VolumeMounts =
        if task.volumeMounts != []
        then
          map (vm: {
            Volume = vm.volume;
            Destination = vm.destination;
            ReadOnly = vm.readOnly;
          })
          task.volumeMounts
        else null;
      Resources = compactAttrs {
        CPU = task.resources.cpu;
        MemoryMB = task.resources.memory;
        MemoryMaxMB = task.resources.memoryMax;
      };
      Lifecycle =
        if task.lifecycle != null
        then {
          Hook = task.lifecycle.hook;
          Sidecar = task.lifecycle.sidecar;
        }
        else null;
      KillTimeout =
        if task.killTimeoutSeconds != null
        then secondsToNs task.killTimeoutSeconds
        else null;
      KillSignal = task.killSignal;
    });
  };

  renderGroup = envSlug: name: grp: let
    portEntries =
      mapAttrsToList (label: p: let
        resolvedStatic =
          if p.static != null
          then p.static
          else if p.deterministicStatic != null
          then computeDeterministicPort envSlug label p.deterministicStatic
          else null;
      in {
        inherit label p resolvedStatic;
      })
      grp.network.ports;

    reservedPorts = map ({
      label,
      p,
      resolvedStatic,
    }:
      compactAttrs {
        Label = label;
        Value = resolvedStatic;
        To = p.to;
      })
    (builtins.filter ({resolvedStatic, ...}: resolvedStatic != null) portEntries);

    dynamicPorts = map ({
      label,
      p,
      ...
    }:
      compactAttrs {
        Label = label;
        To = p.to;
      })
    (builtins.filter ({resolvedStatic, ...}: resolvedStatic == null) portEntries);

    nonNullTaskUsers =
      builtins.filter (u: u != null) (mapAttrsToList (_: t: t.user) grp.tasks);
    initDirsUser =
      if cfg.defaults.task.user != null
      then cfg.defaults.task.user
      else if nonNullTaskUsers != []
      then head nonNullTaskUsers
      else null;

    initDirsTask = {
      driver = "nix";
      user = initDirsUser;
      packages = [targetPkgs.bash targetPkgs.coreutils];
      nixpkgs = null;
      command = "bash";
      script = null;
      args = [
        "-euo"
        "pipefail"
        "-c"
        "mkdir -p ${escapeShellArgs grp.allocDirs}"
      ];
      bind = {};
      bindReadOnly = {};
      capAdd = [];
      capDrop = [];
      pidMode = null;
      ipcMode = null;
      sandbox = null;
      extraConfig = {};
      env = {};
      templates = [];
      secretEnv = {};
      envFromVars = [];
      serviceEndpoints = {};
      volumeMounts = [];
      resources = {
        cpu = 100;
        memory = 64;
        memoryMax = null;
      };
      lifecycle = {
        hook = "prestart";
        sidecar = false;
      };
      killTimeoutSeconds = null;
      killSignal = null;
    };

    effectiveTasks =
      grp.tasks
      // optionalAttrs (grp.allocDirs != [] && !(grp.tasks ? init-dirs)) {
        init-dirs = initDirsTask;
      };

    renderedTasks = mapAttrsToList renderTask effectiveTasks;
  in {
    inherit portEntries;
    renderedTasksRaw = effectiveTasks;
    renderedTasksInfo = renderedTasks;
    harvestedDrvs = concatMap (t: t.harvestedDrvs) renderedTasks;
    harvestedPaths = concatMap (t: t.harvestedPaths) renderedTasks;
    rendered = stripContext (compactAttrs {
      Name = name;
      Count = grp.count;
      Networks = [
        (compactAttrs {
          Mode = grp.network.mode;
          ReservedPorts =
            if reservedPorts != []
            then reservedPorts
            else null;
          DynamicPorts =
            if dynamicPorts != []
            then dynamicPorts
            else null;
        })
      ];
      Update =
        if grp.update != null
        then {
          MaxParallel = grp.update.maxParallel;
          HealthCheck = grp.update.healthCheck;
          MinHealthyTime = secondsToNs grp.update.minHealthyTimeSeconds;
          HealthyDeadline = secondsToNs grp.update.healthyDeadlineSeconds;
          ProgressDeadline = secondsToNs grp.update.progressDeadlineSeconds;
          AutoRevert = grp.update.autoRevert;
        }
        else null;
      RestartPolicy =
        if grp.restart != null
        then {
          Attempts = grp.restart.attempts;
          Interval = secondsToNs grp.restart.intervalSeconds;
          Delay = secondsToNs grp.restart.delaySeconds;
          Mode = grp.restart.mode;
        }
        else null;
      Volumes =
        if grp.volumes != {}
        then
          mapAttrs (_: vol:
            compactAttrs {
              Name = vol.name;
              Type = vol.type;
              Source = vol.source;
              ReadOnly = vol.readOnly;
              AccessMode = vol.accessMode;
              AttachmentMode = vol.attachmentMode;
            })
          grp.volumes
        else null;
      Services =
        if grp.services != {}
        then mapAttrsToList renderService grp.services
        else null;
      Tasks = map (t: t.rendered) renderedTasks;
    });
  };

  materializeSecretPath = p:
    if builtins.isPath p
    then "${p}"
    else builtins.unsafeDiscardStringContext (toString p);

  renderVariableManifest = _: v: {
    inherit (v) path staticItems purgeOnRemove;
    baseFile =
      if v.baseFile != null
      then materializeSecretPath v.baseFile
      else null;
    envFiles = map materializeSecretPath v.envFiles;
    rawFiles = mapAttrs (_: materializeSecretPath) v.rawFiles;
    bindings =
      mapAttrs (_: b: {
        source = materializeSecretPath b.source;
        inherit (b) key;
      })
      v.bindings;
  };

  # Deduplicate harvested derivation records by drvPath, preferring isKnownDrv = true.
  dedupHarvestedDrvs = drvs:
    builtins.attrValues (
      foldl' (acc: e: let
        prev = acc.${e.drvPath} or null;
      in
        if prev == null || ((e.isKnownDrv or false) && !(prev.isKnownDrv or false))
        then acc // {${e.drvPath} = e;}
        else acc)
      {}
      drvs
    );

  dedupPaths = paths:
    builtins.attrValues (
      listToAttrs (map (p: nameValuePair p.storePath p) paths)
    );

  collectJobAssertions = jobAttrName: job: effectiveEnv: effectiveTargetSystem: targetEntries: renderedGroups: let
    protectedMetaKeys = builtins.filter (hasPrefix "chips_") (attrNames job.meta);

    groupAssertions = concatLists (mapAttrsToList (gName: grp: let
      renderedGrp = findFirst (rg: rg.rendered.Name == gName) null renderedGroups;
      portEntries =
        if renderedGrp != null
        then renderedGrp.portEntries
        else [];
      staticValues =
        map (pe: pe.resolvedStatic) (builtins.filter (pe: pe.resolvedStatic != null) portEntries);
      hasDupStaticPorts = length staticValues != length (unique staticValues);

      portAssertions = concatLists (mapAttrsToList (pName: p:
        [
          {
            assertion = !(p.static != null && p.deterministicStatic != null);
            message = "nomadJobs.jobs.${jobAttrName}.groups.${gName}.network.ports.${pName}: cannot set both `static` and `deterministicStatic`.";
          }
        ]
        ++ optionals (p.deterministicStatic != null) (let
          ds = p.deterministicStatic;
          computed = computeDeterministicPort effectiveEnv pName ds;
        in [
          {
            assertion = ds.offset < ds.stride;
            message = "nomadJobs.jobs.${jobAttrName}.groups.${gName}.network.ports.${pName}.deterministicStatic: `offset` (${toString ds.offset}) must be < `stride` (${toString ds.stride}).";
          }
          {
            assertion = computed >= 1 && computed <= 65535;
            message = "nomadJobs.jobs.${jobAttrName}.groups.${gName}.network.ports.${pName}.deterministicStatic: computed port ${toString computed} is outside 1..65535.";
          }
        ]))
      grp.network.ports);

      serviceAssertions = concatLists (mapAttrsToList (sName: svc:
        [
          {
            assertion = grp.network.ports ? ${svc.port};
            message = "nomadJobs.jobs.${jobAttrName}.groups.${gName}.services.${sName}: references unknown port `${svc.port}`.";
          }
        ]
        ++ imap0 (rIdx: route: {
          assertion = (route.host != null) != (route.hostSuffix != null);
          message = "nomadJobs.jobs.${jobAttrName}.groups.${gName}.services.${sName}.routes[${toString rIdx}]: must specify exactly one of `host` or `hostSuffix`.";
        })
        svc.routes
        ++ concatLists (imap0 (cIdx: chk: let
            chkPort =
              if chk.port != null
              then chk.port
              else svc.port;
          in [
            {
              assertion = grp.network.ports ? ${chkPort};
              message = "nomadJobs.jobs.${jobAttrName}.groups.${gName}.services.${sName}.checks[${toString cIdx}]: references unknown port `${chkPort}`.";
            }
            {
              assertion = chk.type != "http" || (chk.path != null && chk.path != "");
              message = "nomadJobs.jobs.${jobAttrName}.groups.${gName}.services.${sName}.checks[${toString cIdx}]: HTTP check requires non-empty `path`.";
            }
          ])
          svc.checks))
      grp.services);

      taskAssertions = concatLists (mapAttrsToList (tName: task: let
        allTemplates = expandTaskTemplates task;
      in
        [
          {
            assertion = (task.command != null) != (task.script != null);
            message = "nomadJobs.jobs.${jobAttrName}.groups.${gName}.tasks.${tName}: must specify exactly one of `command` or `script`.";
          }
        ]
        ++ imap0 (vIdx: vm: {
          assertion = grp.volumes ? ${vm.volume};
          message = "nomadJobs.jobs.${jobAttrName}.groups.${gName}.tasks.${tName}.volumeMounts[${toString vIdx}]: references unknown group volume `${vm.volume}`.";
        })
        task.volumeMounts
        ++ imap0 (tmIdx: tmpl: {
          assertion = tmpl.changeMode != "signal" || (tmpl.changeSignal != null && tmpl.changeSignal != "");
          message = "nomadJobs.jobs.${jobAttrName}.groups.${gName}.tasks.${tName}.templates[${toString tmIdx}]: `changeMode = \"signal\"` requires non-empty `changeSignal`.";
        })
        allTemplates
        ++ map (k: {
          assertion = isValidEnvKey k;
          message = "nomadJobs.jobs.${jobAttrName}.groups.${gName}.tasks.${tName}.serviceEndpoints: invalid environment variable name `${k}`.";
        }) (attrNames task.serviceEndpoints))
      grp.tasks);
    in
      [
        {
          assertion = job.type != "batch" || grp.update == null;
          message = "nomadJobs.jobs.${jobAttrName}.groups.${gName}: `batch` jobs must have `update = null`.";
        }
        {
          assertion = !(grp.allocDirs != [] && grp.tasks ? init-dirs);
          message = "nomadJobs.jobs.${jobAttrName}.groups.${gName}: cannot specify both `allocDirs` and an explicit `tasks.init-dirs` task.";
        }
        {
          assertion = all (d: d != "") grp.allocDirs;
          message = "nomadJobs.jobs.${jobAttrName}.groups.${gName}.allocDirs: entries must be non-empty paths.";
        }
        {
          assertion = !hasDupStaticPorts;
          message = "nomadJobs.jobs.${jobAttrName}.groups.${gName}.network.ports: duplicate static port allocation in group.";
        }
      ]
      ++ portAssertions
      ++ serviceAssertions
      ++ taskAssertions)
    job.groups);

    variableAssertions =
      mapAttrsToList (vName: v: {
        assertion = v.pick == {} || v.fromFile != null;
        message = "nomadJobs.jobs.${jobAttrName}.variables.${vName}: `pick` requires `fromFile` to be set.";
      })
      job.variables;

    targetSystemAssertions =
      map (e: {
        assertion = !(e.isKnownDrv && e.system != null) || e.system == effectiveTargetSystem;
        message = "nomadJobs.jobs.${jobAttrName}: derivation `${e.drvPath}` has system `${toString e.system}` which does not match job.targetSystem `${effectiveTargetSystem}` (use targetPkgs or mark platform-independent bundles in localArtifacts / allowedReferences = []).";
      })
      targetEntries;
  in
    [
      {
        assertion = protectedMetaKeys == [];
        message = "nomadJobs.jobs.${jobAttrName}.meta: `chips_*` keys are reserved (${concatStringsSep ", " protectedMetaKeys}).";
      }
    ]
    ++ groupAssertions
    ++ variableAssertions
    ++ targetSystemAssertions;

  renderJob = jobAttrName: job: let
    mkOutput = ctx: let
      effectiveEnv = ctx.env;
      effectiveNamespace =
        if job.namespace == deploy.namespace
        then ctx.namespace
        else job.namespace;
      effectiveTargetSystem =
        if job.targetSystem == deploy.targetSystem
        then ctx.targetSystem
        else job.targetSystem;
      effectiveRev = ctx.rev;
      effectiveJobName =
        if job.envScoped && job.jobName == "${job.app}-${deploy.env}"
        then "${job.app}-${effectiveEnv}"
        else job.jobName;
      effectiveBuild =
        if job.mkBuild != null && ctx.src != null
        then job.mkBuild ctx.src
        else {};
      effectiveLocalArtifacts = job.localArtifacts // effectiveBuild;

      renderedGroups = mapAttrsToList (renderGroup effectiveEnv) job.groups;
      harvestedDrvs = dedupHarvestedDrvs (concatMap (g: g.harvestedDrvs) renderedGroups);
      harvestedPaths = dedupPaths (concatMap (g: g.harvestedPaths) renderedGroups);

      localArtifactDescs = mapAttrs (_: describePackage) effectiveLocalArtifacts;
      explicitLocalDrvPaths =
        builtins.filter (p: p != null) (map (d: d.drvPath) (attrValues localArtifactDescs));

      # Classify harvested derivations into local/noarch vs targetSystem entries.
      autoNoarchDrvs =
        builtins.filter
        (e: e.isKnownDrv && e.isNoarch && !(elem e.drvPath explicitLocalDrvPaths))
        harvestedDrvs;
      localDrvPaths =
        explicitLocalDrvPaths ++ map (e: e.drvPath) autoNoarchDrvs;

      localDerivations =
        (builtins.filter (d: d.drvPath != null) (mapAttrsToList (_: d: d // {isNoarch = false;}) localArtifactDescs))
        ++ (map (e: {
            ref = e.ref;
            drvPath = e.drvPath;
            storePath = e.outPath;
            outputs = e.outputs;
            system = e.system;
            isDerivation = true;
            isNoarch = true;
          })
          autoNoarchDrvs);
      dedupLocalDerivations = dedupHarvestedDrvs localDerivations;

      targetEntries =
        builtins.filter
        (e: !(elem e.drvPath localDrvPaths))
        harvestedDrvs;

      targetPackageKey = e: builtins.substring 0 12 (builtins.hashString "sha256" e.drvPath);
      targetDerivations =
        map (e: {
          attr = targetPackageKey e;
          ref = e.ref;
          drvPath = e.drvPath;
          storePath = e.outPath;
          outputs = e.outputs;
          system = e.system;
          isDerivation = true;
        })
        targetEntries;
      targetPackages =
        listToAttrs (map (e: nameValuePair (targetPackageKey e) e.raw) (builtins.filter (e: e.raw != null) targetEntries));

      purgeVars =
        map (v: v.path) (builtins.filter (v: v.purgeOnRemove) (attrValues job.variables));
      urlsJson = builtins.toJSON (stripContext job.urls);
      jobMeta =
        {
          chips_managed = "true";
          chips_job = jobAttrName;
          chips_app = job.app;
          chips_env = effectiveEnv;
          chips_urls = urlsJson;
          chips_purge_vars = builtins.toJSON purgeVars;
        }
        // optionalAttrs (effectiveRev != "") {
          chips_rev = effectiveRev;
        }
        // stripContext job.meta;

      nomadJobPayload = stripContext {
        Job = compactAttrs {
          ID = effectiveJobName;
          Name = effectiveJobName;
          Namespace = effectiveNamespace;
          Region = job.region;
          Datacenters = job.datacenters;
          Type = job.type;
          Meta = jobMeta;
          Constraints =
            if job.constraints != []
            then
              map (c: {
                LTarget = c.attribute;
                Operand = c.operator;
                RTarget = c.value;
              })
              job.constraints
            else null;
          TaskGroups = map (g: g.rendered) renderedGroups;
        };
      };

      meta = stripContext {
        app = job.app;
        jobAttr = jobAttrName;
        env = effectiveEnv;
        envScoped = job.envScoped;
        jobName = effectiveJobName;
        namespace = effectiveNamespace;
        region = job.region;
        targetHost = job.targetHost;
        targetSystem = effectiveTargetSystem;
        hostSystem = system;
        rev = effectiveRev;
        urls = job.urls;
        localArtifacts = localArtifactDescs;
        localDerivations = dedupLocalDerivations;
        localPaths = harvestedPaths;
        inherit targetDerivations;
        variables = mapAttrsToList renderVariableManifest job.variables;
        job = nomadJobPayload;
      };

      jobAssertions = collectJobAssertions jobAttrName job effectiveEnv effectiveTargetSystem targetEntries renderedGroups;
      failedAssertions =
        map (a: a.message) (builtins.filter (a: !a.assertion) jobAssertions);
      enforced = value:
        if failedAssertions != []
        then throw "\nFailed nomadJobs assertions:\n${concatMapStringsSep "\n" (m: "- ${m}") failedAssertions}"
        else value;
    in {
      meta = enforced meta;
      targetPackages = enforced targetPackages;
      localArtifacts = enforced effectiveLocalArtifacts;
      jobJson = enforced (pkgs.writeText "${effectiveJobName}.nomad.json" (builtins.toJSON nomadJobPayload));
      metaJson = enforced (pkgs.writeText "${effectiveJobName}.deploy-meta.json" (builtins.toJSON meta));
      withContext = override: mkOutput (ctx // override);
    };
  in
    mkOutput deploy;

  allAssertions = flatten (mapAttrsToList (jobAttrName: job: let
    renderedGroups = mapAttrsToList (renderGroup deploy.env) job.groups;
    harvestedDrvs = dedupHarvestedDrvs (concatMap (g: g.harvestedDrvs) renderedGroups);
    effectiveBuild =
      if job.mkBuild != null && deploy.src != null
      then job.mkBuild deploy.src
      else {};
    effectiveLocalArtifacts = job.localArtifacts // effectiveBuild;
    localArtifactDescs = mapAttrs (_: describePackage) effectiveLocalArtifacts;
    explicitLocalDrvPaths =
      builtins.filter (p: p != null) (map (d: d.drvPath) (attrValues localArtifactDescs));
    autoNoarchDrvs =
      builtins.filter
      (e: e.isKnownDrv && e.isNoarch && !(elem e.drvPath explicitLocalDrvPaths))
      harvestedDrvs;
    localDrvPaths = explicitLocalDrvPaths ++ map (e: e.drvPath) autoNoarchDrvs;
    targetEntries = builtins.filter (e: !(elem e.drvPath localDrvPaths)) harvestedDrvs;
  in
    collectJobAssertions jobAttrName job deploy.env job.targetSystem targetEntries renderedGroups)
  cfg.jobs);
in {
  options = with types; {
    nomadJobs = {
      defaults = mkOption {
        type = defaultsSubmodule;
        default = {};
        description = "Cluster and job defaults merged via mkDefault into every nomadJobs.jobs.<name>.";
      };

      jobs = mkOption {
        type = attrsOf jobSubmodule;
        default = {};
        description = "Declarative Nomad job specifications targeting nomad-driver-nix.";
      };

      output = mkOption {
        type = attrsOf attrs;
        readOnly = true;
        description = "Evaluated Nomad job artifacts ({ meta, jobJson, metaJson, localArtifacts, withContext }) per job name.";
      };
    };
  };

  config =
    {
      nomadJobs.output = mapAttrs renderJob cfg.jobs;
    }
    // optionalAttrs (options ? assertions) {
      assertions = allAssertions;
    };
}
