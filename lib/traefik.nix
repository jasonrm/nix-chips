{lib}: let
  withDomains = prefixes: domains: lib.flatten (map (d: map (p: ''HostRegexp(`${p}.${d}`)'') prefixes) domains);
in {
  inherit withDomains;
  hostRegexp = prefixes: domains: lib.concatStringsSep "||" (withDomains prefixes domains);
}
