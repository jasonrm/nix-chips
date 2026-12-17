{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (lib) mkDefault mkIf;

  cfg = config.services.nginx;
  nginxDir = "${config.dir.data}/nginx";

  customConfigPath = pkgs.runCommand "nginx.conf" {} ''
    cp ${config.environment.etc."nginx/nginx.conf".source} $out
    substituteInPlace $out --replace-quiet "/run/nginx/" "${nginxDir}/"
  '';

  execCommand = pkgs.writeShellScriptBin "nginx" ''
    ${cfg.preStart}
    ${cfg.package}/bin/nginx -c '${customConfigPath}' -t
    exec ${cfg.package}/bin/nginx -c '${customConfigPath}'
  '';

  nginx-debug = pkgs.writeShellScriptBin "nginx-debug" ''
    cat ${customConfigPath}
  '';
in {
  imports = [];

  config = mkIf cfg.enable {
    services.nginx = {
      defaultListenAddresses = mkDefault [config.project.address];
      defaultHTTPListenPort = mkDefault config.ports.nginx;
      recommendedTlsSettings = true;
      recommendedOptimisation = true;
      recommendedGzipSettings = true;
      appendHttpConfig = ''
        access_log  ${nginxDir}/access.log;
        error_log  ${nginxDir}/error.log;

        # Override all the temp directories to make nginx happy
        client_body_temp_path ${nginxDir}/client_body_temp;
        proxy_temp_path ${nginxDir}/proxy_temp;
        fastcgi_temp_path ${nginxDir}/fastcgi_temp;
        uwsgi_temp_path ${nginxDir}/uwsgi_temp;
        scgi_temp_path ${nginxDir}/scgi_temp;
      '';
    };

    project.directories = {
      "${nginxDir}".mode = "0755";
      "${nginxDir}/client_body_temp".mode = "0755";
      "${nginxDir}/proxy_temp".mode = "0755";
      "${nginxDir}/fastcgi_temp".mode = "0755";
      "${nginxDir}/uwsgi_temp".mode = "0755";
      "${nginxDir}/scgi_temp".mode = "0755";
    };

    ports.allocations.nginx = {
      port = cfg.defaultHTTPListenPort;
      host = config.project.address;
      owner = "services.nginx";
    };

    programs.supervisord.programs.nginx = {
      command = "${execCommand}/bin/nginx";
    };

    devShell = {
      contents = [nginx-debug];
    };
  };
}
