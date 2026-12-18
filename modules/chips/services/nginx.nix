{
  lib,
  pkgs,
  config,
  ...
}: let
  inherit (import ./_helpers.nix lib) dirs0755;
  cfg = config.services.nginx;
  nginxDir = "${config.dir.data}/nginx";
  tempDirs = ["client_body_temp" "proxy_temp" "fastcgi_temp" "uwsgi_temp" "scgi_temp"];
  conf = pkgs.runCommand "nginx.conf" {} ''cp ${config.environment.etc."nginx/nginx.conf".source} $out && substituteInPlace $out --replace-quiet "/run/nginx/" "${nginxDir}/"'';
  execCmd = pkgs.writeShellScriptBin "nginx" "${cfg.preStart}\n${cfg.package}/bin/nginx -e stderr -c '${conf}' -t\nexec ${cfg.package}/bin/nginx -e stderr -c '${conf}'";
in {
  config = lib.mkIf cfg.enable {
    services.nginx = {
      defaultListenAddresses = lib.mkDefault [config.project.address];
      defaultHTTPListenPort = lib.mkDefault config.ports.nginx;
      recommendedTlsSettings = true;
      recommendedOptimisation = true;
      recommendedGzipSettings = true;
      appendHttpConfig = "access_log ${nginxDir}/access.log;\nerror_log ${nginxDir}/error.log;\n${lib.concatMapStringsSep "\n" (d: "${d}_path ${nginxDir}/${d};") tempDirs}";
    };
    project.directories = dirs0755 ([nginxDir] ++ map (d: "${nginxDir}/${d}") tempDirs);
    ports.allocations.nginx = {
      port = cfg.defaultHTTPListenPort;
      host = config.project.address;
      owner = "services.nginx";
    };
    programs.supervisord.programs.nginx.command = "${execCmd}/bin/nginx";
    devShell.contents = [(pkgs.writeShellScriptBin "nginx-debug" "cat ${conf}")];
  };
}
