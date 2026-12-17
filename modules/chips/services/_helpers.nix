lib: let
  ifThen = c: a: b:
    if c
    then a
    else b;
in {
  inherit ifThen;
  opt = type: default: lib.mkOption {inherit type default;};
  ro = type: default:
    lib.mkOption {
      inherit type default;
      readOnly = true;
    };
  dirs0755 = xs: lib.genAttrs xs (_: {mode = "0755";});
  urlScheme = config:
    ifThen (
      (config.project.proxy == "haproxy" && config.services.haproxy.frontends.https.enable)
      || (config.project.proxy == "traefik" && config.services.traefik.enableHttps)
      || (config.project.proxy == "none" && config.programs.lego.enable)
    ) "https" "http";
}
