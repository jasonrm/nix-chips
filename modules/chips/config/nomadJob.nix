args @ {
  system,
  pkgs,
  lib,
  config,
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

  # Accept either a Nix derivation/store-path or a flake reference string.
  # Record derivations separately so `deploy` knows what to realize locally vs on targetHost.
  describePackage = pkg:
    if isDerivation pkg
    then {
      ref = builtins.unsafeDiscardStringContext (toString pkg);
      drvPath = builtins.unsafeDiscardStringContext pkg.drvPath;
      storePath = builtins.unsafeDiscardStringContext pkg.outPath;
      system = pkg.system or null;
      isDerivation = true;
    }
    else {
      ref = builtins.unsafeDiscardStringContext (toString pkg);
      drvPath = null;
      storePath = null;
      system = null;
      isDerivation = false;
    };

  compactAttrs = attrs: filterAttrs (_: v: v != null) attrs;

  portSubmodule = types.submodule {
    options = {
      static = mkOption {
        type = types.nullOr types.int;
        default = null;
        description = "Static host port to reserve. Leave null for a dynamic port.";
      };
      to = mkOption {
        type = types.nullOr types.int;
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
        type = types.int;
        default = 10;
        description = "Check interval in seconds.";
      };
      timeoutSeconds = mkOption {
        type = types.int;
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
        type = types.str;
        description = "Executable command to run (must be on PATH from packages or absolute path).";
      };
      args = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "Arguments passed to command.";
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
      volumeMounts = mkOption {
        type = types.listOf volumeMountSubmodule;
        default = [];
        description = "Volume mounts referencing task group volumes.";
      };
      resources = {
        cpu = mkOption {
          type = types.int;
          default = 200;
          description = "CPU reservation in MHz.";
        };
        memory = mkOption {
          type = types.int;
          default = 256;
          description = "Memory reservation in MB.";
        };
        memoryMax = mkOption {
          type = types.nullOr types.int;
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
        type = types.nullOr types.int;
        default = null;
        description = "Graceful stop timeout in seconds.";
      };
      killSignal = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Signal used to stop the task.";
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

  groupSubmodule = types.submodule {
    options = {
      count = mkOption {
        type = types.int;
        default = 1;
        description = "Desired allocation count.";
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
        type = types.nullOr (types.submodule {
          options = {
            maxParallel = mkOption {
              type = types.int;
              default = 1;
            };
            healthCheck = mkOption {
              type = types.enum ["checks" "task_states" "manual"];
              default = "checks";
            };
            minHealthyTimeSeconds = mkOption {
              type = types.int;
              default = 5;
            };
            healthyDeadlineSeconds = mkOption {
              type = types.int;
              default = 180;
            };
            progressDeadlineSeconds = mkOption {
              type = types.int;
              default = 300;
            };
            autoRevert = mkOption {
              type = types.bool;
              default = true;
            };
          };
        });
        default = {
          maxParallel = 1;
          healthCheck = "checks";
          minHealthyTimeSeconds = 5;
          healthyDeadlineSeconds = 180;
          progressDeadlineSeconds = 300;
          autoRevert = true;
        };
        description = "Rolling update policy (set to null for batch jobs).";
      };
      restart = mkOption {
        type = types.nullOr (types.submodule {
          options = {
            attempts = mkOption {
              type = types.int;
              default = 2;
            };
            intervalSeconds = mkOption {
              type = types.int;
              default = 300;
            };
            delaySeconds = mkOption {
              type = types.int;
              default = 15;
            };
            mode = mkOption {
              type = types.enum ["delay" "fail"];
              default = "fail";
            };
          };
        });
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
  };

  ageFileType = types.either types.path types.str;

  variableBindingSubmodule = types.submodule {
    options = {
      source = mkOption {
        type = ageFileType;
        description = "Path to an Arcanum-encrypted .env.age file (ciphertext only; never decrypted during Nix eval).";
      };
      key = mkOption {
        type = types.strMatching "[A-Za-z_][A-Za-z0-9_]*";
        description = "Variable key to extract from the decrypted .env file.";
      };
    };
  };

  variableSubmodule = types.submodule ({name, ...}: {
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
        description = "Additional Job.Meta key-value pairs.";
      };
      urls = mkOption {
        type = types.listOf urlSubmodule;
        default = [];
        description = "Primary user-facing URLs printed after deploy and recorded in Job.Meta for `deploy ls` / `deploy open`.";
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
        type = types.attrsOf groupSubmodule;
        default = {};
        description = "Nomad task groups.";
      };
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
    else if route.hostSuffix != null
    then "urlprefix-suffix-${route.hostSuffix}${suffix}"
    else throw "nomadJobs: route must specify either `host` or `hostSuffix`";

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

  renderTask = name: task: let
    pkgEntries =
      map (pkg: {
        raw = pkg;
        desc = describePackage pkg;
      })
      task.packages;
    pkgDescs = map (e: e.desc) pkgEntries;
    bindList = mapAttrsToList (host: container: {${host} = container;}) task.bind;
    bindRoList = mapAttrsToList (host: container: {${host} = container;}) task.bindReadOnly;
    nixDriverConfig =
      compactAttrs {
        command = task.command;
        args =
          if task.args != []
          then task.args
          else null;
        packages =
          if pkgDescs != []
          then map (p: p.ref) pkgDescs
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
      // task.extraConfig;
  in {
    inherit pkgEntries pkgDescs;
    rendered = compactAttrs {
      Name = name;
      Driver = task.driver;
      User = task.user;
      Config = nixDriverConfig;
      Env =
        if task.env != {}
        then task.env
        else null;
      Templates =
        if task.templates != []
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
          task.templates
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
    };
  };

  renderGroup = name: grp: let
    portEntries = mapAttrsToList (label: p: {inherit label p;}) grp.network.ports;
    reservedPorts = map ({
      label,
      p,
    }:
      compactAttrs {
        Label = label;
        Value = p.static;
        To = p.to;
      })
    (builtins.filter ({p, ...}: p.static != null) portEntries);
    dynamicPorts = map ({
      label,
      p,
    }:
      compactAttrs {
        Label = label;
        To = p.to;
      })
    (builtins.filter ({p, ...}: p.static == null) portEntries);
    renderedTasks = mapAttrsToList renderTask grp.tasks;
  in {
    pkgEntries = concatMap (t: t.pkgEntries) renderedTasks;
    pkgDescs = concatMap (t: t.pkgDescs) renderedTasks;
    rendered = compactAttrs {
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
    };
  };

  materializeSecretPath = p:
    if builtins.isPath p
    then "${p}"
    else p;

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

  renderJob = _: job: let
    renderedGroups = mapAttrsToList renderGroup job.groups;
    allPkgEntries = concatMap (g: g.pkgEntries) renderedGroups;
    localArtifactDescs = mapAttrs (_: describePackage) job.localArtifacts;
    localStorePaths = map (d: d.storePath) (attrValues localArtifactDescs);

    # Derivations referenced by tasks that are NOT localArtifacts and target targetSystem.
    targetEntries =
      builtins.filter
      (e: e.desc.isDerivation && !(elem e.desc.storePath localStorePaths))
      allPkgEntries;
    dedupTargetEntries =
      builtins.attrValues (listToAttrs (map (e: nameValuePair e.desc.drvPath e) targetEntries));
    targetPackageKey = e: builtins.substring 0 12 (builtins.hashString "sha256" e.desc.drvPath);
    targetDerivations =
      map (e: e.desc // {attr = targetPackageKey e;}) dedupTargetEntries;
    targetPackages =
      listToAttrs (map (e: nameValuePair (targetPackageKey e) e.raw) dedupTargetEntries);

    urlsJson = builtins.toJSON job.urls;
    jobMeta =
      {
        chips_managed = "true";
        chips_app = job.app;
        chips_env = deploy.env;
        chips_urls = urlsJson;
      }
      // optionalAttrs (deploy.rev != "") {
        chips_rev = deploy.rev;
      }
      // job.meta;

    nomadJobPayload = {
      Job = compactAttrs {
        ID = job.jobName;
        Name = job.jobName;
        Namespace = job.namespace;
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

    meta = {
      app = job.app;
      env = deploy.env;
      envScoped = job.envScoped;
      jobName = job.jobName;
      namespace = job.namespace;
      region = job.region;
      targetHost = job.targetHost;
      targetSystem = job.targetSystem;
      hostSystem = system;
      urls = job.urls;
      localArtifacts = localArtifactDescs;
      targetDerivations = targetDerivations;
      variables = mapAttrsToList renderVariableManifest job.variables;
      job = nomadJobPayload;
    };
  in {
    inherit meta targetPackages;
    localArtifacts = job.localArtifacts;
    jobJson = pkgs.writeText "${job.jobName}.nomad.json" (builtins.toJSON nomadJobPayload);
    metaJson = pkgs.writeText "${job.jobName}.deploy-meta.json" (builtins.toJSON meta);
  };
in {
  options = with types; {
    nomadJobs = {
      jobs = mkOption {
        type = attrsOf jobSubmodule;
        default = {};
        description = "Declarative Nomad job specifications targeting nomad-driver-nix.";
      };

      output = mkOption {
        type = attrsOf attrs;
        readOnly = true;
        description = "Evaluated Nomad job artifacts ({ meta, jobJson, metaJson, localArtifacts }) per job name.";
      };
    };
  };

  config = {
    nomadJobs.output = mapAttrs renderJob cfg.jobs;
  };
}
