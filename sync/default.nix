{
  lib,
  rustPlatform,
}:
rustPlatform.buildRustPackage {
  pname = "chips-sync";
  version = "0.1.0";

  src = lib.cleanSourceWith {
    src = lib.cleanSource ./.;
    filter = path: _type: baseNameOf path != "target";
  };

  cargoLock.lockFile = ./Cargo.lock;

  meta = {
    description = "Zero-Python file, directory, shim, secret, IDE, and static serving helper for nix-chips";
    mainProgram = "chips-sync";
  };
}
