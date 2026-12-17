{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit
    (lib)
    concatMapStringsSep
    concatStrings
    concatStringsSep
    escapeShellArg
    literalExpression
    mkEnableOption
    mkIf
    mkOption
    optional
    optionalAttrs
    optionalString
    replaceStrings
    types
    ;

  cfg = config.services.tomcat;
  tomcat = cfg.package;
  sed = "${pkgs.gnused}/bin/sed";

  toList = value:
    if builtins.isList value
    then value
    else if value == ""
    then []
    else [value];

  tomcatExec = pkgs.writeShellScriptBin "tomcat-exec" ''
    set -euo pipefail
    export JAVA_OPTS=${escapeShellArg (concatStringsSep " " (toList cfg.javaOpts ++ optional cfg.preferIPv4Stack "-Djava.net.preferIPv4Stack=true"))}
    export CATALINA_OPTS=${escapeShellArg (concatStringsSep " " (toList cfg.catalinaOpts))}

    ${concatStringsSep "\n" (
      map (file: ''
        if [ -f ${escapeShellArg file} ]; then
          echo "Importing vars from ${file}"
          set -o allexport
          source ${escapeShellArg file}
          set +o allexport
        fi
      '')
      cfg.extraEnvironmentFiles
    )}

    mkdir -p \
      ${escapeShellArg cfg.dataDir}/{conf,virtualhosts,logs,temp,lib,shared/lib,webapps,work}

    ln -sfn ${tomcat}/bin ${escapeShellArg cfg.dataDir}/bin

    for i in $(ls ${tomcat}/conf | ${pkgs.gnugrep}/bin/grep -v catalina.properties | ${pkgs.gnugrep}/bin/grep -v server.xml); do
      ln -sfn "${tomcat}/conf/$i" "${cfg.dataDir}/conf/$(basename "$i")"
    done

    ${sed} -e 's|''${catalina.home}|''${catalina.base}|g' \
      -e 's|shared.loader=|shared.loader=''${catalina.base}/shared/lib/*.jar|' \
      ${tomcat}/conf/catalina.properties > ${escapeShellArg cfg.dataDir}/conf/catalina.properties

    ${
      if cfg.serverXml != ""
      then ''
        cp -f ${pkgs.writeTextDir "server.xml" cfg.serverXml}/server.xml ${escapeShellArg cfg.dataDir}/conf/server.xml
      ''
      else let
        hostElementForVirtualHost = virtualHost:
          ''
            <Host name="${virtualHost.name}" appBase="virtualhosts/${virtualHost.name}/webapps"
                  unpackWARs="true" autoDeploy="true" xmlValidation="false" xmlNamespaceAware="false">
          ''
          + concatStrings (innerElementsForVirtualHost virtualHost)
          + ''
            </Host>
          '';
        innerElementsForVirtualHost = virtualHost:
          (map (alias: ''
              <Alias>${alias}</Alias>
            '')
            virtualHost.aliases)
          ++ (optional cfg.logPerVirtualHost ''
            <Valve className="org.apache.catalina.valves.AccessLogValve" directory="logs/${virtualHost.name}"
                   prefix="${virtualHost.name}_access_log." pattern="combined" resolveHosts="false"/>
          '');
        hostElementsString = concatMapStringsSep "\n" hostElementForVirtualHost cfg.virtualHosts;
        hostElementsSedString = replaceStrings ["\n"] ["\\\n"] hostElementsString;
      in ''
        ${optionalString (hostElementsString != "") ''
          ${sed} -e "/<Engine name=\"Catalina\" defaultHost=\"localhost\">/a\\"${escapeShellArg hostElementsSedString} \
                ${tomcat}/conf/server.xml > ${escapeShellArg cfg.dataDir}/conf/server.xml
        ''}
        ${optionalString (hostElementsString == "") ''
          cp -f ${tomcat}/conf/server.xml ${escapeShellArg cfg.dataDir}/conf/server.xml
          chmod u+w ${escapeShellArg cfg.dataDir}/conf/server.xml
        ''}
        ${sed} -i \
          -e "s/port=\"8080\"/port=\"${toString cfg.port}\" address=\"${cfg.bindAddress}\"/g" \
          -e "s/port=\"8005\"/port=\"${toString cfg.shutdownPort}\"/g" \
          -e "s/redirectPort=\"8443\"/redirectPort=\"${toString cfg.redirectPort}\"/g" \
          ${escapeShellArg cfg.dataDir}/conf/server.xml
      ''
    }

    for i in ${tomcat} ${concatStringsSep " " (map escapeShellArg cfg.commonLibs)}; do
      if [ -f "$i" ]; then
        ln -sfn "$i" "${cfg.dataDir}/lib/$(basename "$i")"
      elif [ -d "$i/lib" ]; then
        for j in "$i"/lib/*; do
          [ -e "$j" ] || continue
          ln -sfn "$j" "${cfg.dataDir}/lib/$(basename "$j")"
        done
      fi
    done

    for i in ${concatStringsSep " " (map escapeShellArg cfg.sharedLibs)}; do
      if [ -f "$i" ]; then
        ln -sfn "$i" "${cfg.dataDir}/shared/lib/$(basename "$i")"
      elif [ -d "$i/shared/lib" ]; then
        for j in "$i"/shared/lib/*; do
          [ -e "$j" ] || continue
          ln -sfn "$j" "${cfg.dataDir}/shared/lib/$(basename "$j")"
        done
      fi
    done

    for i in ${concatStringsSep " " (map toString cfg.webapps)}; do
      if [ -f "$i" ]; then
        ln -sfn "$i" "${cfg.dataDir}/webapps/$(basename "$i")"
      elif [ -d "$i/webapps" ]; then
        for j in "$i"/webapps/*; do
          [ -e "$j" ] || continue
          ln -sfn "$j" "${cfg.dataDir}/webapps/$(basename "$j")"
        done
        if [ -d "$i/conf/Catalina" ]; then
          mkdir -p ${escapeShellArg cfg.dataDir}/conf/Catalina/localhost
          for j in "$i"/conf/Catalina/*; do
            [ -e "$j" ] || continue
            ln -sfn "$j" "${cfg.dataDir}/conf/Catalina/localhost/$(basename "$j")"
          done
        fi
      fi
    done

    ${concatStringsSep "\n" (
      map (virtualHost: ''
        mkdir -p ${escapeShellArg "${cfg.dataDir}/virtualhosts/${virtualHost.name}/webapps"}
        for i in ${concatStringsSep " " (map toString virtualHost.webapps)}; do
          if [ -f "$i" ]; then
            ln -sfn "$i" "${cfg.dataDir}/virtualhosts/${virtualHost.name}/webapps/$(basename "$i")"
          elif [ -d "$i/webapps" ]; then
            for j in "$i"/webapps/*; do
              [ -e "$j" ] || continue
              ln -sfn "$j" "${cfg.dataDir}/virtualhosts/${virtualHost.name}/webapps/$(basename "$j")"
            done
            if [ -d "$i/conf/Catalina" ]; then
              mkdir -p ${escapeShellArg "${cfg.dataDir}/conf/Catalina/${virtualHost.name}"}
              for j in "$i"/conf/Catalina/*; do
                [ -e "$j" ] || continue
                ln -sfn "$j" "${cfg.dataDir}/conf/Catalina/${virtualHost.name}/$(basename "$j")"
              done
            fi
          fi
        done
      '')
      cfg.virtualHosts
    )}

    exec ${tomcat}/bin/catalina.sh ${
      if cfg.enableDebug
      then "jpda run"
      else "run"
    }
  '';
in {
  options = with types; {
    services.tomcat = {
      enable = mkEnableOption "enable tomcat";

      enableDebug = mkEnableOption "enable jpda debugging";

      package = mkOption {
        type = package;
        default = pkgs.tomcat10;
        description = "Tomcat package to run.";
      };

      jdk = mkOption {
        type = package;
        default = pkgs.jdk;
      };

      commonLibs = mkOption {
        type = listOf str;
        default = [];
        description = "JAR files or directories shared by web applications and the servlet container.";
      };

      sharedLibs = mkOption {
        type = listOf str;
        default = [];
        description = "JAR files or directories shared by web applications.";
      };

      runDir = mkOption {
        type = str;
        default = "${config.dir.data}/tomcat/run";
      };

      logDir = mkOption {
        type = str;
        default = "${config.dir.data}/tomcat/log";
      };

      dataDir = mkOption {
        type = str;
        default = "${config.dir.data}/tomcat/data";
      };

      logPerVirtualHost = mkOption {
        type = bool;
        default = false;
        description = "Whether to enable logging per virtual host.";
      };

      serverXml = mkOption {
        type = lines;
        default = "";
        description = "Verbatim server.xml configuration (mutually exclusive with virtualHosts).";
      };

      javaOpts = mkOption {
        type = either (listOf str) str;
        default = "";
        description = "Parameters passed to the JVM via JAVA_OPTS.";
      };

      catalinaOpts = mkOption {
        type = either (listOf str) str;
        default = "";
        description = "Parameters passed to Catalina via CATALINA_OPTS.";
      };

      preferIPv4Stack = mkOption {
        type = bool;
        default = true;
        description = "Whether to pass -Djava.net.preferIPv4Stack=true to the JVM.";
      };

      extraEnvironment = mkOption {
        type = listOf str;
        default = [];
        example = ["ENVIRONMENT=production"];
        description = "Environment variables passed to the tomcat process.";
      };

      extraEnvironmentFiles = mkOption {
        type = listOf str;
        default = [];
        description = "Files with environment variables sourced before starting tomcat.";
      };

      webapps = mkOption {
        type = listOf path;
        default = [tomcat.webapps];
        defaultText = literalExpression "[ config.services.tomcat.package.webapps ]";
        description = "WAR files or directories deployed on Tomcat.";
      };

      virtualHosts = mkOption {
        type = listOf (submodule {
          options = {
            name = mkOption {
              type = str;
              description = "Name of the virtual host.";
            };
            aliases = mkOption {
              type = listOf str;
              default = [];
            };
            webapps = mkOption {
              type = listOf path;
              default = [];
            };
          };
        });
        default = [];
      };

      bindAddress = mkOption {
        type = str;
        default = config.project.address;
      };

      port = mkOption {
        type = port;
        default = config.ports.tomcat;
      };

      shutdownPort = mkOption {
        type = int;
        default = 8005;
        description = "Tomcat shutdown port (-1 disables the shutdown port).";
      };

      redirectPort = mkOption {
        type = port;
        default = config.ports.https;
        description = "Redirect port rewritten on HTTP connectors in server.xml.";
      };
    };
  };

  config = mkIf cfg.enable {
    services.managed.tomcat = {
      enable = true;
      command = "${tomcatExec}/bin/tomcat-exec";
      dirs = {
        ${cfg.runDir}.mode = "0755";
        ${cfg.logDir}.mode = "0755";
        ${cfg.dataDir}.mode = "0755";
      };
      ports =
        {
          http = cfg.port;
        }
        // optionalAttrs (cfg.shutdownPort > 0) {
          shutdown = cfg.shutdownPort;
        };
      readiness.tcp = "${cfg.bindAddress}:${toString cfg.port}";
      routes = [
        {
          subdomain = "tomcat";
          port = "http";
        }
      ];
      supervisord.environment =
        [
          "CATALINA_BASE=${cfg.dataDir}"
          "CATALINA_PID=${cfg.runDir}/tomcat.pid"
          "JAVA_HOME=${cfg.jdk}"
        ]
        ++ cfg.extraEnvironment;
    };
  };
}
