{pkgs ? (builtins.getFlake ("path:" + toString ../.)).inputs.nixpkgs.legacyPackages.${builtins.currentSystem}, ...}: let
  inherit (pkgs) lib;
  chipsSync = pkgs.callPackage ../sync {};
  secretRoot = pkgs.runCommand "secret-root" {} ''mkdir -p "$out"; echo "A=1" > "$out/db.env.age"'';
  cfg =
    (lib.evalModules {
      specialArgs = {
        pkgs = pkgs // {chips-sync = chipsSync;};
        system = pkgs.stdenv.hostPlatform.system;
        chips = ../.;
        inputs = {};
      };
      modules =
        map (m: ../modules/chips/config/${m}.nix) ["dir" "shell" "directories" "shims" "files" "secrets"]
        ++ [
          (pkgs.path + "/lib/modules/generic/assertions.nix")
          (pkgs.path + "/lib/modules/generic/meta-maintainers.nix")
          {
            dir.project = "/tmp/chips-eval";
            project.directories."/tmp/chips-eval/d".mode = "0700";
            project.shims.hello = pkgs.hello;
            project.files."a.txt" = {
              strategy = "copy";
              text = "hi\n";
            };
            secrets = {
              enable = true;
              sources.s = secretRoot;
              decryptCommand = "cp";
              collections.db = {
                source = "db.env.age";
                export = true;
                requiredKeys = ["A"];
              };
            };
          }
        ];
    }).config;
in
  assert builtins.all (a: a.assertion) cfg.assertions;
  assert cfg.devShell.hooks.chips-dirs.phase == "dirs" && cfg.devShell.hooks.chips-files.after == ["chips-shims"];
    pkgs.runCommand "chips-sync-smoke" {nativeBuildInputs = [chipsSync];} ''
      set -euo pipefail
      w="$TMPDIR/w"; mkdir -p "$w/p" "$w/d"
      printf '{"root":"%s/p","directories":[{"path":"%s/p/s","mode":"0700"}]}' "$w" "$w" > "$w/d.json"
      chips-sync dirs --manifest "$w/d.json" && test -d "$w/p/s"
      printf 'hi\n' > "$w/src"
      printf '{"projectDir":"%s/p","dataDir":"%s/d","entries":[{"name":"f.txt","strategy":"copy","sourcePath":"%s/src"}]}' "$w" "$w" "$w" > "$w/f.json"
      chips-sync files --manifest "$w/f.json" && grep -q '^hi$' "$w/p/f.txt"
      mkdir -p "$w/p/backend/.zed"
      settings="$w/p/backend/.zed/settings.json"
      ln -s ${pkgs.writeText "zed-settings.json" ''{"existing":true}''} "$settings"
      printf '{"managed":true}' > "$w/managed.json"
      printf '{"projectDir":"%s/p","dataDir":"%s/d","entries":[{"name":".zed/settings.json","targets":["backend"],"strategy":"merge","format":"jsonc","sourcePath":"%s/managed.json"}]}' "$w" "$w" "$w" > "$w/merge.json"
      chips-sync files --manifest "$w/merge.json"
      test ! -L "$settings"
      ${lib.getExe pkgs.jq} -e '. == {existing:true, managed:true}' "$settings"
      rm "$settings"
      ln -s "$w/managed.json" "$settings"
      if chips-sync files --manifest "$w/merge.json"; then exit 1; fi
      test -L "$settings"
      chips-sync serve-static --help >/dev/null
      test -f "${cfg.secrets.sourceTree}/db.env.age" && touch "$out"
    ''
