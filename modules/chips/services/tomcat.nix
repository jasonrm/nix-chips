{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (import ./_helpers.nix lib) dirs0755 ifThen opt;
  inherit (lib) concatMapStringsSep concatStringsSep escapeShellArg escapeShellArgs optional optionalString replaceStrings;
  cfg = config.services.tomcat;
  tomcat = cfg.package;
  sed = "${pkgs.gnused}/bin/sed";
  toList = v: ifThen (builtins.isList v) v (ifThen (v == "") [] [v]);
  hostXml = concatMapStringsSep "\n" (vh: "<Host name=\"${vh.name}\" appBase=\"virtualhosts/${vh.name}/webapps\" unpackWARs=\"true\" autoDeploy=\"true\" xmlValidation=\"false\" xmlNamespaceAware=\"false\">\n${concatMapStringsSep "\n" (a: "  <Alias>${a}</Alias>") vh.aliases}${optionalString cfg.logPerVirtualHost "\n  <Valve className=\"org.apache.catalina.valves.AccessLogValve\" directory=\"logs/${vh.name}\" prefix=\"${vh.name}_access_log.\" pattern=\"combined\" resolveHosts=\"false\"/>"}\n</Host>") cfg.virtualHosts;

  tomcatExec = pkgs.writeShellScriptBin "tomcat-exec" ''
    set -euo pipefail
    export JAVA_OPTS=${escapeShellArg (concatStringsSep " " (toList cfg.javaOpts ++ optional cfg.preferIPv4Stack "-Djava.net.preferIPv4Stack=true"))}
    export CATALINA_OPTS=${escapeShellArg (concatStringsSep " " (toList cfg.catalinaOpts))}
    ${concatMapStringsSep "\n" (f: ''[ -f ${escapeShellArg f} ] && { set -a; source ${escapeShellArg f}; set +a; }'') cfg.extraEnvironmentFiles}
    d=${escapeShellArg cfg.dataDir}
    mkdir -p "$d"/{conf,virtualhosts,logs,temp,lib,shared/lib,webapps,work}
    ln -sfn ${tomcat}/bin "$d/bin"
    for f in ${tomcat}/conf/*; do b="$(basename "$f")"; [ "$b" = catalina.properties ] || [ "$b" = server.xml ] || ln -sfn "$f" "$d/conf/$b"; done
    ${sed} -e 's|''${catalina.home}|''${catalina.base}|g' -e 's|shared.loader=|shared.loader=''${catalina.base}/shared/lib/*.jar|' ${tomcat}/conf/catalina.properties > "$d/conf/catalina.properties"
    ${ifThen (cfg.serverXml != "")
      ''cp -f ${pkgs.writeText "server.xml" cfg.serverXml} "$d/conf/server.xml"''
      ''        ${ifThen (hostXml != "") ''${sed} -e "/<Engine name=\"Catalina\" defaultHost=\"localhost\">/a\\"${escapeShellArg (replaceStrings ["\n"] ["\\\n"] hostXml)} ${tomcat}/conf/server.xml > "$d/conf/server.xml"'' ''cp -f ${tomcat}/conf/server.xml "$d/conf/server.xml" && chmod u+w "$d/conf/server.xml"''}
                ${sed} -i -e "s/port=\"8080\"/port=\"${toString cfg.port}\" address=\"${cfg.bindAddress}\"/g" -e "s/port=\"8005\"/port=\"${toString cfg.shutdownPort}\"/g" -e "s/redirectPort=\"8443\"/redirectPort=\"${toString cfg.redirectPort}\"/g" "$d/conf/server.xml"''}
    link_items() {
      local sub="$1" dst="$2" host="$3"; shift 3; mkdir -p "$dst"
      for i in "$@"; do
        if [ -f "$i" ]; then ln -sfn "$i" "$dst/$(basename "$i")"
        elif [ -d "$i/$sub" ]; then
          for j in "$i/$sub"/*; do if [ -e "$j" ]; then ln -sfn "$j" "$dst/$(basename "$j")"; fi; done
          if [ -n "$host" ] && [ -d "$i/conf/Catalina" ]; then mkdir -p "$d/conf/Catalina/$host"; for j in "$i/conf/Catalina"/*; do if [ -e "$j" ]; then ln -sfn "$j" "$d/conf/Catalina/$host/$(basename "$j")"; fi; done; fi
        fi
      done
    }
    link_items lib "$d/lib" "" ${tomcat} ${escapeShellArgs cfg.commonLibs}
    link_items shared/lib "$d/shared/lib" "" ${escapeShellArgs cfg.sharedLibs}
    link_items webapps "$d/webapps" localhost ${escapeShellArgs (map toString cfg.webapps)}
    ${concatMapStringsSep "\n" (vh: ''link_items webapps "$d/virtualhosts/${vh.name}/webapps" ${escapeShellArg vh.name} ${escapeShellArgs (map toString vh.webapps)}'') cfg.virtualHosts}
    exec ${tomcat}/bin/catalina.sh ${ifThen cfg.enableDebug "jpda run" "run"}
  '';
in {
  options.services.tomcat = with lib.types; {
    enable = lib.mkEnableOption "tomcat";
    enableDebug = lib.mkEnableOption "jpda debugging";
    package = opt package pkgs.tomcat10;
    jdk = opt package pkgs.jdk;
    commonLibs = opt (listOf str) [];
    sharedLibs = opt (listOf str) [];
    runDir = opt str "${config.dir.data}/tomcat/run";
    logDir = opt str "${config.dir.data}/tomcat/log";
    dataDir = opt str "${config.dir.data}/tomcat/data";
    logPerVirtualHost = opt bool false;
    serverXml = opt lines "";
    javaOpts = opt (either (listOf str) str) "";
    catalinaOpts = opt (either (listOf str) str) "";
    preferIPv4Stack = opt bool true;
    extraEnvironment = opt (listOf str) [];
    extraEnvironmentFiles = opt (listOf str) [];
    webapps = lib.mkOption {
      type = listOf path;
      default = [tomcat.webapps];
      defaultText = lib.literalExpression "[ config.services.tomcat.package.webapps ]";
    };
    virtualHosts = opt (listOf (submodule {
      options = {
        name = lib.mkOption {type = str;};
        aliases = opt (listOf str) [];
        webapps = opt (listOf path) [];
      };
    })) [];
    bindAddress = opt str config.project.address;
    port = opt port config.ports.tomcat;
    shutdownPort = opt int 8005;
    redirectPort = opt port config.ports.https;
  };

  config = lib.mkIf cfg.enable {
    services.managed.tomcat = {
      enable = true;
      command = "${tomcatExec}/bin/tomcat-exec";
      dirs = dirs0755 [cfg.runDir cfg.logDir cfg.dataDir];
      ports = {http = cfg.port;} // lib.optionalAttrs (cfg.shutdownPort > 0) {shutdown = cfg.shutdownPort;};
      readiness.tcp = "${cfg.bindAddress}:${toString cfg.port}";
      routes = [
        {
          subdomain = "tomcat";
          port = "http";
        }
      ];
      supervisord.environment = ["CATALINA_BASE=${cfg.dataDir}" "CATALINA_PID=${cfg.runDir}/tomcat.pid" "JAVA_HOME=${cfg.jdk}"] ++ cfg.extraEnvironment;
    };
  };
}
