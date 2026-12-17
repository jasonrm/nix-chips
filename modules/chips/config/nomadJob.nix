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
    args.deploy or {
      env = "default";
      namespace = "default";
      baseDomain = "preview.example.com";
      src = null;
      targetSystem = "x86_64-linux";
      rev = "";
    };
  cfg = config.nomadJobs;

  opt = type: default: description: mkOption {inherit type default description;};
  req = type: description: mkOption {inherit type description;};
  nullOpt = type: description: opt (types.nullOr type) null description;
  sub = options: types.submodule {inherit options;};
  subWith = base: extra: sub (base // extra);
  strOrSub = base: extra: types.either types.str (sub (base // extra));
  optIf = cond: val:
    if cond
    then val
    else null;
  orElse = fb: v:
    if v != null
    then v
    else fb;
  ns = s: s * 1000000000;
  envKeyRe = "[A-Za-z_][A-Za-z0-9_]*";
  compact = filterAttrs (_: v: v != null);
  noCtx = builtins.unsafeDiscardStringContext;
  ageFileType = types.either types.path types.str;
  mkDefaults = src: names: genAttrs names (k: mkIf (src.${k} != null) (mkDefault src.${k}));
  pickCtx = cur: base: next:
    if cur == base
    then next
    else cur;
  forAttrs = attrs: fn: concatLists (mapAttrsToList fn attrs);

  stripContext = v:
    if isDerivation v
    then noCtx v.outPath
    else if isString v || isPath v
    then noCtx (toString v)
    else if isList v
    then map stripContext v
    else if isAttrs v
    then mapAttrs (_: stripContext) v
    else v;

  mkPkgDesc = pkg: let
    isD = isDerivation pkg;
  in {
    ref = noCtx (toString pkg);
    drvPath = optIf isD (noCtx pkg.drvPath);
    storePath = optIf isD (noCtx pkg.outPath);
    outputs = optionals isD (pkg.outputs or ["out"]);
    system = optIf isD (pkg.system or null);
    isDerivation = isD;
  };

  harvestValue = v:
    if isDerivation v
    then {
      drvs = [
        (mkPkgDesc v
          // {
            isNoarch = (v.allowedReferences or null) == [] || (v.allowedRequisites or null) == [];
            raw = v;
          })
      ];
      paths = [];
    }
    else if isString v
    then let
      ctx = builtins.getContext v;
      names = attrNames ctx;
    in {
      drvs = map (k:
        mkPkgDesc k
        // {
          drvPath = noCtx k;
          outputs = ctx.${k}.outputs or ["out"];
          isDerivation = true;
          isNoarch = false;
          raw = null;
        }) (builtins.filter (k: !(ctx.${k}.path or false) && hasSuffix ".drv" k) names);
      paths = map (k: {storePath = noCtx k;}) (builtins.filter (k: ctx.${k}.path or false) names);
    }
    else if isPath v
    then harvestValue "${v}"
    else if isList v || isAttrs v
    then let
      cs = map harvestValue (
        if isList v
        then v
        else attrValues v
      );
    in {
      drvs = concatMap (c: c.drvs) cs;
      paths = concatMap (c: c.paths) cs;
    }
    else {
      drvs = [];
      paths = [];
    };

  computeDeterministicPort = envSlug: portName: ds: let
    seed =
      orElse (
        if ds.stride > 1 || ds.offset > 0
        then envSlug
        else "${envSlug}:${portName}"
      )
      ds.seed;
    rawInt = lib.fromHexString (builtins.substring 0 8 (builtins.hashString "sha256" seed));
  in
    ds.base + (lib.mod rawInt ds.slots) * ds.stride + ds.offset;

  # Double-quoted dotenv rendering avoiding Go `toJSON` HTML escaping (\u0026).
  dotenvVal = ''{{ .V | replaceAll "\\" "\\\\" | replaceAll "\"" "\\\"" | replaceAll "$" "\\$" | replaceAll "\r" "\\r" | replaceAll "\n" "\\n" }}'';
  renderVarTemplate = varPath: keys: let
    body = ''{{ .K }}="${dotenvVal}"'';
    inner =
      if keys == null
      then body
      else "{{- if or ${concatMapStringsSep " " (k: "(eq .K \"${k}\")") keys} }}\n${body}\n{{- end }}";
  in "{{- with nomadVar \"${varPath}\" -}}\n{{- range .Tuples }}\n${inner}\n{{- end }}\n{{- end }}\n";

  changeOpts = {
    changeMode = opt (types.enum ["restart" "signal" "noop"]) "restart" "Action on template change.";
    changeSignal = nullOpt types.str "Signal sent when changeMode = \"signal\".";
  };
  varRefOpts =
    changeOpts
    // {
      path = req types.str "Nomad Variable path.";
      keys = nullOpt (types.listOf types.str) "Subset of keys to emit (null = all).";
    };
  updatePolicySub = sub {
    maxParallel = opt types.ints.unsigned 1 "Max parallel updates.";
    healthCheck = opt (types.enum ["checks" "task_states" "manual"]) "checks" "Update health check mode.";
    minHealthyTimeSeconds = opt types.ints.positive 5 "Min healthy time (s).";
    healthyDeadlineSeconds = opt types.ints.positive 180 "Healthy deadline (s).";
    progressDeadlineSeconds = opt types.ints.positive 300 "Progress deadline (s).";
    autoRevert = opt types.bool true "Auto-revert on failure.";
  };
  restartPolicySub = sub {
    attempts = opt types.ints.positive 2 "Restart attempts.";
    intervalSeconds = opt types.ints.positive 300 "Restart interval (s).";
    delaySeconds = opt types.ints.unsigned 15 "Restart delay (s).";
    mode = opt (types.enum ["delay" "fail"]) "fail" "Restart mode.";
  };
  constraintSub = sub {
    attribute = req types.str "Nomad node attribute.";
    operator = opt types.str "=" "Constraint operator.";
    value = req types.str "Constraint value.";
  };

  variableSub = types.submodule ({
    name,
    config,
    ...
  }: {
    options = {
      path = opt types.str name "Nomad Variable path.";
      baseFile = nullOpt ageFileType "Base Arcanum .env.age file.";
      envFiles = opt (types.listOf ageFileType) [] "Additional .env.age files merged in order.";
      rawFiles = opt (types.attrsOf ageFileType) {} "Item name -> raw .age file.";
      fromFile = nullOpt ageFileType "Source .env.age file for `pick` bindings.";
      pick = opt (types.attrsOf (types.strMatching envKeyRe)) {} "Output key -> source key in `fromFile`.";
      bindings = opt (types.attrsOf (sub {
        source = req ageFileType "Ciphertext .env.age path.";
        key = req (types.strMatching envKeyRe) "Source key.";
      })) {} "Output key -> { source, key } bindings.";
      staticItems = opt (types.attrsOf types.str) {} "Non-secret string items merged last.";
      purgeOnRemove = opt types.bool false "Delete variable on `deploy rm`.";
    };
    config = mkIf (config.fromFile != null && config.pick != {}) {
      bindings = mapAttrs (_: key:
        mkDefault {
          source = config.fromFile;
          inherit key;
        })
      config.pick;
    };
  });

  serviceSub = types.submodule ({name, ...}: {
    options = {
      name = opt types.str name "Nomad service name.";
      port = req types.str "Port label from group network.ports.";
      provider = opt (types.enum ["nomad" "consul"]) "nomad" "Service discovery provider.";
      routes = opt (types.listOf (sub {
        host = nullOpt types.str "Exact hostname.";
        hostSuffix = nullOpt types.str "Hostname suffix.";
        path = opt types.str "/" "URL path prefix.";
      })) [] "Ingress routes -> urlprefix-* tags.";
      tlsDomains = opt (types.listOf types.str) [] "TLS SAN domains -> tls-domain-* tags.";
      tags = opt (types.listOf types.str) [] "Additional raw Nomad service tags.";
      checks = opt (types.listOf (sub {
        name = opt types.str "health" "Check name.";
        type = opt (types.enum ["http" "tcp"]) "http" "Check type.";
        path = nullOpt types.str "HTTP check path.";
        port = nullOpt types.str "Port label (defaults to service port).";
        intervalSeconds = opt types.ints.positive 10 "Interval (s).";
        timeoutSeconds = opt types.ints.positive 2 "Timeout (s).";
        headers = opt (types.attrsOf (types.listOf types.str)) {} "Optional HTTP check headers.";
      })) [] "Nomad service health checks.";
    };
  });

  taskSub = types.submodule {
    options = {
      driver = opt types.str "nix" "Nomad task driver.";
      user = nullOpt types.str "Unix user to run the task as.";
      packages = opt (types.listOf (types.either types.package types.str)) [] "Nix packages (derivations or #flake refs).";
      nixpkgs = nullOpt types.str "Override nixpkgs flake ref for #-prefixed packages.";
      command = nullOpt types.str "Executable command (mutually exclusive with `script`).";
      script = nullOpt types.lines "Inline bash script with `set -euo pipefail` (mutually exclusive with `command`).";
      args = opt (types.listOf types.str) [] "Command or script arguments.";
      bind = opt (types.attrsOf types.str) {} "Read-write host -> container bind mounts.";
      bindReadOnly = opt (types.attrsOf types.str) {} "Read-only host -> container bind mounts.";
      capAdd = opt (types.listOf types.str) [] "Linux capabilities to add.";
      capDrop = opt (types.listOf types.str) [] "Linux capabilities to drop.";
      extraConfig = opt types.attrs {} "Extra driver config keys merged into Task.Config.";
      env = opt (types.attrsOf types.str) {} "Task environment variables.";
      templates = opt (types.listOf (subWith changeOpts {
        destination = req types.str "Dest path.";
        data = req types.str "Template content.";
        env = opt types.bool false "Load into env.";
        perms = opt types.str "0644" "File mode.";
      })) [] "Nomad template stanzas.";
      secretEnv = opt (types.attrsOf (strOrSub varRefOpts {
        env = opt types.bool false "Load into env.";
        perms = opt types.str "0600" "File mode.";
      })) {} "Dest path -> Nomad Variable path/spec.";
      envFromVars = opt (types.listOf (strOrSub varRefOpts {destination = nullOpt types.str "Dest path (default secrets/vars-<n>.env).";})) [] "Nomad Variable paths/specs exported to task env.";
      serviceEndpoints = opt (types.attrsOf (strOrSub changeOpts {
        service = req types.str "Nomad service name.";
        scheme = opt types.str "http" "URL scheme.";
        path = opt types.str "" "URL suffix.";
        format = nullOpt types.str "Custom Go-template expr.";
      })) {} "Env var -> Nomad service resolved via nomadService.";
      volumeMounts = opt (types.listOf (sub {
        volume = req types.str "Group volume name.";
        destination = req types.str "Mount path.";
        readOnly = opt types.bool false "Read-only.";
      })) [] "Task volume mounts.";
      resources = {
        cpu = opt types.ints.positive 200 "CPU reservation (MHz).";
        memory = opt types.ints.positive 256 "Memory reservation (MB).";
        memoryMax = nullOpt types.ints.positive "Memory oversubscription cap (MB).";
      };
      lifecycle = nullOpt (sub {
        hook = req (types.enum ["prestart" "poststart" "poststop"]) "Lifecycle hook.";
        sidecar = opt types.bool false "Sidecar.";
      }) "Optional Nomad task lifecycle hook.";
      killTimeoutSeconds = nullOpt types.ints.positive "Graceful stop timeout (s).";
      killSignal = nullOpt types.str "Stop signal.";
    };
    config =
      mkDefaults cfg.defaults.task ["driver" "user" "nixpkgs"]
      // {
        env = mapAttrs (_: mkDefault) cfg.defaults.task.env;
        resources = mkDefaults cfg.defaults.task.resources ["cpu" "memory" "memoryMax"];
      };
  };

  mkGroupSub = jobType:
    types.submodule {
      options = {
        count = opt types.ints.unsigned 1 "Desired allocation count.";
        allocDirs = opt (types.listOf types.str) [] "Directories created by an injected `init-dirs` prestart task.";
        network = {
          mode = opt (types.enum ["host" "bridge" "none"]) "host" "Task group network mode.";
          ports = opt (types.attrsOf (sub {
            static = nullOpt types.port "Static host port (null = dynamic).";
            deterministicStatic = nullOpt (sub {
              seed = nullOpt types.str "SHA-256 seed.";
              base = opt types.port 13000 "Base port.";
              slots = opt types.ints.positive 2300 "Slot count.";
              stride = opt types.ints.positive 1 "Ports per slot.";
              offset = opt types.ints.unsigned 0 "Offset (< stride).";
            }) "Deterministically computed static port.";
            to = nullOpt types.port "Mapped target port.";
          })) {} "Named ports allocated for the group.";
        };
        update = opt (types.nullOr updatePolicySub) (optIf (jobType != "batch") {}) "Rolling update policy (null for batch).";
        restart = nullOpt restartPolicySub "Optional restart policy.";
        volumes = opt (types.attrsOf (types.submodule ({name, ...}: {
          options = {
            name = opt types.str name "Volume alias.";
            type = opt (types.enum ["host" "csi"]) "host" "Volume type.";
            source = req types.str "Volume source.";
            readOnly = opt types.bool false "Read-only.";
          };
        }))) {} "Group volumes.";
        services = opt (types.attrsOf serviceSub) {} "Nomad services exposed by the group.";
        tasks = opt (types.attrsOf taskSub) {} "Tasks executed inside the group.";
      };
      config = let
        dg = cfg.defaults.group;
      in {
        network.mode = mkIf (dg.network.mode != null) (mkDefault dg.network.mode);
        update = mkIf (jobType != "batch" && dg.update != null) (mkDefault dg.update);
        restart = mkIf (dg.restart != null) (mkDefault dg.restart);
      };
    };

  defaultsSub = sub {
    namespace = nullOpt types.str "Default Nomad namespace.";
    region = nullOpt types.str "Default Nomad region.";
    datacenters = nullOpt (types.listOf types.str) "Default Nomad datacenters.";
    type = nullOpt (types.enum ["service" "batch" "system"]) "Default Nomad job type.";
    envScoped = nullOpt types.bool "Default envScoped setting.";
    targetHost = nullOpt types.str "Default targetHost SSH Nix store URI.";
    targetSystem = nullOpt types.str "Default targetSystem.";
    constraints = opt (types.listOf constraintSub) [] "Default placement constraints.";
    meta = opt (types.attrsOf types.str) {} "Default Job.Meta entries.";
    localArtifacts = opt (types.attrsOf types.package) {} "Default local artifacts.";
    variables = opt (types.attrsOf variableSub) {} "Default Nomad Variables.";
    group = {
      network.mode = nullOpt (types.enum ["host" "bridge" "none"]) "Default group network mode.";
      update = nullOpt updatePolicySub "Default rolling update policy.";
      restart = nullOpt restartPolicySub "Default group restart policy.";
    };
    task = {
      driver = nullOpt types.str "Default task driver.";
      user = nullOpt types.str "Default Unix user.";
      nixpkgs = nullOpt types.str "Default nixpkgs flake ref.";
      env = opt (types.attrsOf types.str) {} "Default task env vars.";
      resources = {
        cpu = nullOpt types.ints.positive "Default task CPU (MHz).";
        memory = nullOpt types.ints.positive "Default task memory (MB).";
        memoryMax = nullOpt types.ints.positive "Default task memoryMax (MB).";
      };
    };
  };

  jobSub = types.submodule ({
    name,
    config,
    ...
  }: {
    options = {
      app = opt types.str name "Logical application name.";
      envScoped = opt types.bool true "Append -<deploy.env> to default jobName.";
      jobName = opt types.str (
        if config.envScoped
        then "${config.app}-${deploy.env}"
        else config.app
      ) "Nomad Job ID and Name.";
      namespace = opt types.str deploy.namespace "Target Nomad namespace.";
      region = opt types.str "global" "Target Nomad region.";
      datacenters = opt (types.listOf types.str) ["dc1"] "Target Nomad datacenters.";
      type = opt (types.enum ["service" "batch" "system"]) "service" "Nomad job scheduler type.";
      targetHost = nullOpt types.str "SSH Nix store URI for builds and artifact copies.";
      targetSystem = opt types.str deploy.targetSystem "Target Linux architecture of Nomad clients.";
      constraints = opt (types.listOf constraintSub) [] "Job placement constraints.";
      meta = opt (types.attrsOf types.str) {} "Additional Job.Meta entries (chips_* reserved).";
      urls = opt (types.listOf (sub {
        label = req types.str "Display label.";
        url = req types.str "Clickable URL.";
      })) [] "Primary URLs recorded in Job.Meta.";
      mkBuild = nullOpt (types.functionTo types.attrs) "Function (src: { ... }) building local artifacts.";
      build = mkOption {
        type = types.attrsOf types.package;
        readOnly = true;
        default = optionalAttrs (config.mkBuild != null && deploy.src != null) (config.mkBuild deploy.src);
        description = "Evaluated build outputs from `mkBuild`.";
      };
      localArtifacts = opt (types.attrsOf types.package) {} "Local derivations copied to targetHost.";
      variables = opt (types.attrsOf variableSub) {} "Arcanum-backed Nomad Variables synced before deploy.";
      groups = opt (types.attrsOf (mkGroupSub config.type)) {} "Nomad task groups.";
    };
    config = let
      d = cfg.defaults;
    in
      mkDefaults d ["namespace" "region" "datacenters" "type" "envScoped" "targetHost" "targetSystem"]
      // {
        constraints = mkIf (d.constraints != []) (mkDefault d.constraints);
        meta = mapAttrs (_: mkDefault) d.meta;
        localArtifacts = mapAttrs (_: mkDefault) d.localArtifacts;
        variables = mapAttrs (_: v: mkDefault (removeAttrs v ["_module"])) d.variables;
      };
  });

  renderService = _: svc: let
    routeTag = r: "urlprefix-${
      if r.host != null
      then r.host
      else "suffix-${r.hostSuffix}"
    }${optionalString (!(hasPrefix "/" r.path)) "/"}${r.path}";
    allTags = map routeTag svc.routes ++ map (d: "tls-domain-${d}") svc.tlsDomains ++ svc.tags;
  in
    compact {
      Name = svc.name;
      PortLabel = svc.port;
      Provider = svc.provider;
      Tags = optIf (allTags != []) allTags;
      Checks = optIf (svc.checks != []) (map (c:
        compact {
          Name = c.name;
          Type = c.type;
          Path = c.path;
          PortLabel = orElse svc.port c.port;
          Interval = ns c.intervalSeconds;
          Timeout = ns c.timeoutSeconds;
          Header = optIf (c.headers != {}) c.headers;
        })
      svc.checks);
    };

  expandTaskTemplates = task: let
    toRec = k: v:
      if isString v
      then {${k} = v;}
      else v;
    mkVarTmpl = dest: env: perms: s: {
      destination = dest;
      data = renderVarTemplate s.path (s.keys or null);
      changeMode = s.changeMode or "restart";
      changeSignal = s.changeSignal or null;
      inherit env perms;
    };
    secretTmpls = mapAttrsToList (dest: v: let
      s = toRec "path" v;
    in
      mkVarTmpl "${optionalString (!(hasPrefix "secrets/" dest || hasPrefix "local/" dest)) "secrets/"}${dest}" (s.env or false) (s.perms or "0600") s) (task.secretEnv or {});
    varTmpls = imap0 (i: v: let s = toRec "path" v; in mkVarTmpl (orElse "secrets/vars-${toString i}.env" (s.destination or null)) true "0600" s) (task.envFromVars or []);
    eps = task.serviceEndpoints or {};
    epTmpls = optionals (eps != {}) (let
      first = toRec "service" (head (attrValues eps));
      lines = mapAttrsToList (envVar: v: let
        s = toRec "service" v;
        scheme = s.scheme or "http";
        expr = orElse "${optionalString (scheme != "") "${scheme}://"}{{ .Address }}:{{ .Port }}${s.path or ""}" (s.format or null);
      in "{{- range nomadService \"${s.service}\" }}\n${envVar}=\"${expr}\"\n{{- end }}\n")
      eps;
    in [
      {
        destination = "local/endpoints.env";
        data = concatStrings lines;
        changeMode = first.changeMode or "restart";
        changeSignal = first.changeSignal or null;
        env = true;
        perms = "0644";
      }
    ]);
  in
    (task.templates or []) ++ secretTmpls ++ varTmpls ++ epTmpls;

  renderTask = name: task: let
    allTemplates = expandTaskTemplates task;
    isScript = (task.script or null) != null;
    cmd =
      if isScript
      then "bash"
      else task.command or null;
    args =
      if isScript
      then ["-euo" "pipefail" "-c" task.script] ++ optionals ((task.args or []) != []) (["bash"] ++ task.args)
      else task.args or [];
    pkgs' = (task.packages or []) ++ optionals isScript [targetPkgs.bash targetPkgs.coreutils];
    harvested = harvestValue {
      packages = pkgs';
      script = task.script or null;
      env = task.env or {};
      extraConfig = task.extraConfig or {};
      command = cmd;
      inherit args;
      templates = allTemplates;
    };
    pkgRefs = unique (map (p: noCtx (toString p)) pkgs');
    toBinds = m: optIf (m != {}) (mapAttrsToList (h: c: {${h} = c;}) m);
  in {
    harvestedDrvs = harvested.drvs;
    harvestedPaths = harvested.paths;
    rendered = stripContext (compact {
      Name = name;
      Driver = task.driver or "nix";
      User = task.user or null;
      Config =
        compact {
          command = cmd;
          args = optIf (args != []) args;
          packages = optIf (pkgRefs != []) pkgRefs;
          nixpkgs = task.nixpkgs or null;
          bind = toBinds (task.bind or {});
          bind_read_only = toBinds (task.bindReadOnly or {});
          cap_add = optIf ((task.capAdd or []) != []) task.capAdd;
          cap_drop = optIf ((task.capDrop or []) != []) task.capDrop;
        }
        // (task.extraConfig or {});
      Env = optIf ((task.env or {}) != {}) task.env;
      Templates = optIf (allTemplates != []) (map (t:
        compact {
          DestPath = t.destination;
          EmbeddedTmpl = t.data;
          ChangeMode = t.changeMode;
          ChangeSignal = t.changeSignal;
          Envvars = t.env;
          Perms = t.perms;
        })
      allTemplates);
      VolumeMounts = optIf ((task.volumeMounts or []) != []) (map (vm: {
          Volume = vm.volume;
          Destination = vm.destination;
          ReadOnly = vm.readOnly;
        })
        task.volumeMounts);
      Resources = compact {
        CPU = task.resources.cpu;
        MemoryMB = task.resources.memory;
        MemoryMaxMB = task.resources.memoryMax;
      };
      Lifecycle = optIf ((task.lifecycle or null) != null) {
        Hook = task.lifecycle.hook;
        Sidecar = task.lifecycle.sidecar;
      };
      KillTimeout = optIf ((task.killTimeoutSeconds or null) != null) (ns task.killTimeoutSeconds);
      KillSignal = task.killSignal or null;
    });
  };

  renderGroup = envSlug: name: grp: let
    portEntries =
      mapAttrsToList (label: p: {
        inherit label p;
        resolvedStatic = orElse (optIf (p.deterministicStatic != null) (computeDeterministicPort envSlug label p.deterministicStatic)) p.static;
      })
      grp.network.ports;
    splitPorts = partition (e: e.resolvedStatic != null) portEntries;
    mapPort = e:
      compact {
        Label = e.label;
        Value = e.resolvedStatic;
        To = e.p.to;
      };
    taskUsers = builtins.filter (u: u != null) (mapAttrsToList (_: t: t.user) grp.tasks);
    initTask = optionals (grp.allocDirs != [] && !(grp.tasks ? init-dirs)) [
      (renderTask "init-dirs" {
        user = orElse (optIf (taskUsers != []) (head taskUsers)) cfg.defaults.task.user;
        script = "mkdir -p ${escapeShellArgs grp.allocDirs}";
        resources = {
          cpu = 100;
          memory = 64;
          memoryMax = null;
        };
        lifecycle = {
          hook = "prestart";
          sidecar = false;
        };
      })
    ];
    renderedTasks = initTask ++ mapAttrsToList renderTask grp.tasks;
  in {
    inherit portEntries;
    harvestedDrvs = concatMap (t: t.harvestedDrvs) renderedTasks;
    harvestedPaths = concatMap (t: t.harvestedPaths) renderedTasks;
    rendered = stripContext (compact {
      Name = name;
      Count = grp.count;
      Networks = [
        (compact {
          Mode = grp.network.mode;
          ReservedPorts = optIf (splitPorts.right != []) (map mapPort splitPorts.right);
          DynamicPorts = optIf (splitPorts.wrong != []) (map mapPort splitPorts.wrong);
        })
      ];
      Update = optIf (grp.update != null) {
        MaxParallel = grp.update.maxParallel;
        HealthCheck = grp.update.healthCheck;
        MinHealthyTime = ns grp.update.minHealthyTimeSeconds;
        HealthyDeadline = ns grp.update.healthyDeadlineSeconds;
        ProgressDeadline = ns grp.update.progressDeadlineSeconds;
        AutoRevert = grp.update.autoRevert;
      };
      RestartPolicy = optIf (grp.restart != null) {
        Attempts = grp.restart.attempts;
        Interval = ns grp.restart.intervalSeconds;
        Delay = ns grp.restart.delaySeconds;
        Mode = grp.restart.mode;
      };
      Volumes = optIf (grp.volumes != {}) (mapAttrs (_: v: {
          Name = v.name;
          Type = v.type;
          Source = v.source;
          ReadOnly = v.readOnly;
        })
        grp.volumes);
      Services = optIf (grp.services != {}) (mapAttrsToList renderService grp.services);
      Tasks = map (t: t.rendered) renderedTasks;
    });
  };

  dedupDrvs = drvs:
    attrValues (foldl' (acc: e: let
      prev = acc.${e.drvPath} or null;
    in
      if prev == null || ((e.raw or null) != null && (prev.raw or null) == null)
      then acc // {${e.drvPath} = e;}
      else acc) {}
    drvs);

  chk = assertion: message: {inherit assertion message;};

  collectJobAssertions = jobName: job: envSlug: targetSys: targetEntries: renderedGroups: let
    pfx = "nomadJobs.jobs.${jobName}";
    badMeta = builtins.filter (hasPrefix "chips_") (attrNames job.meta);
  in
    [(chk (badMeta == []) "${pfx}.meta: chips_* keys are reserved (${concatStringsSep ", " badMeta}).")]
    ++ forAttrs job.groups (gName: grp: let
      rg = findFirst (x: x.rendered.Name == gName) {portEntries = [];} renderedGroups;
      statics = builtins.filter (x: x != null) (map (e: e.resolvedStatic) rg.portEntries);
    in
      [
        (chk (job.type != "batch" || grp.update == null) "${pfx}.groups.${gName}: batch jobs must have update = null.")
        (chk (!(grp.allocDirs != [] && grp.tasks ? init-dirs)) "${pfx}.groups.${gName}: cannot set both allocDirs and tasks.init-dirs.")
        (chk (all (d: d != "") grp.allocDirs) "${pfx}.groups.${gName}.allocDirs: entries must be non-empty.")
        (chk (length statics == length (unique statics)) "${pfx}.groups.${gName}.network.ports: duplicate static port.")
      ]
      ++ forAttrs grp.network.ports (pName: p:
        [(chk (!(p.static != null && p.deterministicStatic != null)) "${pfx}.groups.${gName}.network.ports.${pName}: cannot set both static and deterministicStatic.")]
        ++ optionals (p.deterministicStatic != null) (let
          ds = p.deterministicStatic;
          port = computeDeterministicPort envSlug pName ds;
        in [
          (chk (ds.offset < ds.stride) "${pfx}.groups.${gName}.network.ports.${pName}.deterministicStatic: offset must be < stride.")
          (chk (port >= 1 && port <= 65535) "${pfx}.groups.${gName}.network.ports.${pName}.deterministicStatic: port ${toString port} outside 1..65535.")
        ]))
      ++ forAttrs grp.services (sName: svc:
        [(chk (grp.network.ports ? ${svc.port}) "${pfx}.groups.${gName}.services.${sName}: unknown port `${svc.port}`.")]
        ++ imap0 (i: r: chk ((r.host != null) != (r.hostSuffix != null)) "${pfx}.groups.${gName}.services.${sName}.routes[${toString i}]: set host xor hostSuffix.") svc.routes
        ++ concatLists (imap0 (i: c: [
            (chk (grp.network.ports ? ${orElse svc.port c.port}) "${pfx}.groups.${gName}.services.${sName}.checks[${toString i}]: unknown port.")
            (chk (c.type != "http" || (c.path != null && c.path != "")) "${pfx}.groups.${gName}.services.${sName}.checks[${toString i}]: HTTP check requires path.")
          ])
          svc.checks))
      ++ forAttrs grp.tasks (tName: t:
        [(chk ((t.command != null) != (t.script != null)) "${pfx}.groups.${gName}.tasks.${tName}: set command xor script.")]
        ++ imap0 (i: vm: chk (grp.volumes ? ${vm.volume}) "${pfx}.groups.${gName}.tasks.${tName}.volumeMounts[${toString i}]: unknown volume `${vm.volume}`.") t.volumeMounts
        ++ imap0 (i: tm: chk (tm.changeMode != "signal" || (tm.changeSignal != null && tm.changeSignal != "")) "${pfx}.groups.${gName}.tasks.${tName}.templates[${toString i}]: signal requires changeSignal.") (expandTaskTemplates t)
        ++ map (k: chk (builtins.match envKeyRe k != null) "${pfx}.groups.${gName}.tasks.${tName}.serviceEndpoints: invalid env key `${k}`.") (attrNames t.serviceEndpoints)))
    ++ mapAttrsToList (vName: v: chk (v.pick == {} || v.fromFile != null) "${pfx}.variables.${vName}: pick requires fromFile.") job.variables
    ++ map (e: chk (!(e.raw != null && e.system != null) || e.system == targetSys) "${pfx}: derivation `${e.drvPath}` has system `${toString e.system}` != targetSystem `${targetSys}`.") targetEntries;

  evalJobCtx = jobAttr: job: ctx: let
    matSecret = p:
      if isPath p
      then "${p}"
      else noCtx (toString p);
    namespace = pickCtx job.namespace deploy.namespace ctx.namespace;
    targetSystem = pickCtx job.targetSystem deploy.targetSystem ctx.targetSystem;
    jobName =
      if job.envScoped && job.jobName == "${job.app}-${deploy.env}"
      then "${job.app}-${ctx.env}"
      else job.jobName;
    effectiveLocalArtifacts = job.localArtifacts // optionalAttrs (job.mkBuild != null && ctx.src != null) (job.mkBuild ctx.src);
    renderedGroups = mapAttrsToList (renderGroup ctx.env) job.groups;
    harvestedDrvs = dedupDrvs (concatMap (g: g.harvestedDrvs) renderedGroups);
    localPaths = attrValues (listToAttrs (map (p: nameValuePair p.storePath p) (concatMap (g: g.harvestedPaths) renderedGroups)));

    localArtifacts = mapAttrs (_: mkPkgDesc) effectiveLocalArtifacts;
    explicitLocalDrvs = builtins.filter (p: p != null) (map (d: d.drvPath) (attrValues localArtifacts));
    autoNoarchDrvs = builtins.filter (e: e.raw != null && e.isNoarch && !(elem e.drvPath explicitLocalDrvs)) harvestedDrvs;
    localDrvPaths = explicitLocalDrvs ++ map (e: e.drvPath) autoNoarchDrvs;
    localDerivations = dedupDrvs (builtins.filter (d: d.drvPath != null) (mapAttrsToList (_: d: d // {isNoarch = false;}) localArtifacts) ++ map (e: removeAttrs e ["raw"]) autoNoarchDrvs);

    targetEntries = builtins.filter (e: !(elem e.drvPath localDrvPaths)) harvestedDrvs;
    pkgKey = e: builtins.substring 0 12 (builtins.hashString "sha256" e.drvPath);
    targetDerivations = map (e: removeAttrs e ["raw" "isNoarch"] // {attr = pkgKey e;}) targetEntries;
    targetPackages = listToAttrs (map (e: nameValuePair (pkgKey e) e.raw) (builtins.filter (e: e.raw != null) targetEntries));
    purgeVars = map (v: v.path) (builtins.filter (v: v.purgeOnRemove) (attrValues job.variables));

    nomadJobPayload = stripContext {
      Job = compact {
        ID = jobName;
        Name = jobName;
        Namespace = namespace;
        Region = job.region;
        Datacenters = job.datacenters;
        Type = job.type;
        Meta =
          {
            chips_managed = "true";
            chips_job = jobAttr;
            chips_app = job.app;
            chips_env = ctx.env;
            chips_urls = builtins.toJSON (stripContext job.urls);
            chips_purge_vars = builtins.toJSON purgeVars;
          }
          // optionalAttrs (ctx.rev != "") {chips_rev = ctx.rev;} // stripContext job.meta;
        Constraints = optIf (job.constraints != []) (map (c: {
            LTarget = c.attribute;
            Operand = c.operator;
            RTarget = c.value;
          })
          job.constraints);
        TaskGroups = map (g: g.rendered) renderedGroups;
      };
    };

    meta = stripContext {
      inherit (job) app envScoped region targetHost urls;
      inherit (ctx) env rev;
      inherit jobAttr jobName namespace targetSystem localArtifacts localDerivations localPaths targetDerivations;
      hostSystem = system;
      variables =
        mapAttrsToList (_: v: {
          inherit (v) path staticItems purgeOnRemove;
          baseFile = optIf (v.baseFile != null) (matSecret v.baseFile);
          envFiles = map matSecret v.envFiles;
          rawFiles = mapAttrs (_: matSecret) v.rawFiles;
          bindings = mapAttrs (_: b: b // {source = matSecret b.source;}) v.bindings;
        })
        job.variables;
      job = nomadJobPayload;
    };

    assertions = collectJobAssertions jobAttr job ctx.env targetSystem targetEntries renderedGroups;
    failed = map (a: a.message) (builtins.filter (a: !a.assertion) assertions);
    enforced = v:
      if failed != []
      then throw "\nFailed nomadJobs assertions:\n${concatMapStringsSep "\n" (m: "- ${m}") failed}"
      else v;
  in {
    inherit assertions;
    output = {
      meta = enforced meta;
      targetPackages = enforced targetPackages;
      localArtifacts = enforced effectiveLocalArtifacts;
      jobJson = enforced (pkgs.writeText "${jobName}.nomad.json" (builtins.toJSON nomadJobPayload));
      metaJson = enforced (pkgs.writeText "${jobName}.deploy-meta.json" (builtins.toJSON meta));
      withContext = override: (evalJobCtx jobAttr job (ctx // override)).output;
    };
  };

  evaluatedJobs = mapAttrs (name: job: evalJobCtx name job deploy) cfg.jobs;
in {
  options.nomadJobs = with types; {
    defaults = opt defaultsSub {} "Cluster and job defaults merged via mkDefault into every job.";
    jobs = opt (attrsOf jobSub) {} "Declarative Nomad job specs targeting nomad-driver-nix.";
    output = mkOption {
      type = attrsOf attrs;
      readOnly = true;
      description = "Evaluated Nomad job outputs per job name.";
    };
  };

  config = {nomadJobs.output = mapAttrs (_: j: j.output) evaluatedJobs;} // optionalAttrs (options ? assertions) {assertions = concatLists (mapAttrsToList (_: j: j.assertions) evaluatedJobs);};
}
