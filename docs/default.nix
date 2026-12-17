{
  pkgs,
  lib ? pkgs.lib,
  docsData,
}: let
  nodeModules = pkgs.importNpmLock.buildNodeModules {
    npmRoot = ./.;
    nodejs = pkgs.nodejs;
  };

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./index.html
      ./package.json
      ./package-lock.json
      ./tsconfig.json
      ./vite.config.ts
      ./split-options.ts
      ./public/_redirects
      ./public/data/.gitkeep
      ./src
    ];
  };
in
  pkgs.stdenv.mkDerivation {
    pname = "nix-chips-docs";
    version = "0.1.0";

    inherit src;

    nativeBuildInputs = [
      pkgs.nodejs
    ];

    buildPhase = ''
      runHook preBuild

      ln -s ${nodeModules}/node_modules node_modules
      mkdir -p public/data
      cp -R ${docsData}/. public/data/
      chmod -R u+w public/data

      ./node_modules/.bin/tsc --noEmit -p tsconfig.json
      ./node_modules/.bin/vite build

      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall

      cp -R dist "$out"

      runHook postInstall
    '';

    passthru = {
      inherit nodeModules;
    };
  }
