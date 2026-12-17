{
  pkgs,
  chips,
  system,
  lib,
  config,
  ...
}: let
  inherit (lib) escapeShellArg mkDefault mkEnableOption mkIf mkMerge mkOption optional types;
  cfg = config.programs.rust;
  chipsSyncCmd = "${pkgs.chips-sync or (pkgs.callPackage ../../../sync {})}/bin/chips-sync";
  workspaceFile = "${lib.optionalString (cfg.workingDirectory != null) "${cfg.workingDirectory}/"}.idea/workspace.xml";
  ideaManifest = pkgs.writeText "idea-workspace-rust.json" (builtins.toJSON {
    inherit workspaceFile;
    phpFile = null;
    rust = {
      stdlibPath = "${cfg.standardLibraryOutput}";
      toolchainBin = "${cfg.toolchain}/bin";
    };
    php = null;
  });
  toolchain-with-path = pkgs.stdenv.mkDerivation {
    pname = "toolchain-with-path";
    version = "0.1.0";
    dontUnpack = true;
    nativeBuildInputs = [pkgs.makeWrapper];
    installPhase = ''
      mkdir -p "$out"; ln -s ${cfg.toolchain}/* "$out/"; rm "$out/bin"; mkdir -p "$out/bin"; ln -s ${cfg.toolchain}/bin/* "$out/bin/"
      for i in $out/bin/*; do wrapProgram "$i" --prefix PATH : ${lib.makeBinPath [cfg.toolchain]}; done
    '';
  };
  mkOpt = type: default: mkOption {inherit type default;};
  mkT = desc: cmd: {
    dir = cfg.workingDirectory;
    inherit desc;
    cmds = ["${cfg.toolchainOutput}/bin/cargo ${cmd}"];
  };
  mkH = glob: cmd: extra:
    {
      glob = mkDefault glob;
      run = mkDefault "${cfg.toolchainOutput}/bin/cargo ${cmd}";
      root = mkDefault cfg.workingDirectory;
    }
    // extra;
in {
  options.programs.rust = with types; {
    enable = mkEnableOption "rust support";
    enableBlaze = mkEnableOption "the Blaze CLI in the dev shell";
    contents = mkOpt (listOf package) [pkgs.rustc pkgs.cargo pkgs.clippy pkgs.rustfmt pkgs.cargo-sort pkgs.cargo-watch pkgs.cargo-outdated pkgs.cargo-udeps pkgs.rust-analyzer];
    toolchain = mkOpt package (
      if config.toolchains.rust.enable
      then config.toolchains.rust.toolchain
      else
        pkgs.symlinkJoin {
          name = "rust-toolchain";
          paths = cfg.contents;
        }
    );
    toolchainOutput = mkOption {
      type = package;
      default = toolchain-with-path;
      readOnly = true;
    };
    standardLibraryOutput = mkOpt (either package path) config.toolchains.rust.stdLib;
    workingDirectory = mkOpt (nullOr str) (
      if config.dir.project != null && config.dir.project != "/dev/null"
      then config.dir.project
      else null
    );
    enableTasks = mkOpt bool true;
    enableHooks = mkOpt bool false;
  };

  config = mkIf cfg.enable (mkMerge [
    {
      programs.zed.settings = mkIf config.programs.zed.enable {
        lsp.rust-analyzer = {
          initialization_options.cargo.allTargets = false;
          binary.path = "${cfg.toolchainOutput}/bin/rust-analyzer";
        };
      };
      devShell = {
        nativeBuildInputs = [toolchain-with-path] ++ optional cfg.enableBlaze (chips.inputs.blaze.packages.${system}.default or (throw "programs.rust.enableBlaze: no package for ${system}"));
        contents = optional pkgs.stdenv.hostPlatform.isDarwin pkgs.libiconv;
        env = mkIf (!config.toolchains.rust.enable) {
          RUST_TOOLCHAIN_BIN = mkDefault "${cfg.toolchain}/bin";
          RUST_STD_LIB = mkDefault "${cfg.standardLibraryOutput}";
        };
        hooks = {
          rust-idea-workspace = {
            phase = "files";
            script = ''[ -e ${escapeShellArg workspaceFile} ] && ${chipsSyncCmd} idea-workspace --manifest ${escapeShellArg "${ideaManifest}"} || true'';
          };
          rust-info = {
            phase = "setup";
            script = ''[ -z "''${NIX_CHIPS_VERBOSE:-}" ] || printf 'RUST_TOOLCHAIN_BIN=%s\nRUST_STD_LIB=%s\n' "${cfg.toolchain}/bin" "${cfg.standardLibraryOutput}"'';
          };
        };
      };
    }
    (mkIf cfg.enableTasks {
      programs.taskfile.enable = mkDefault true;
      programs.taskfile.config.tasks = {
        build-cargo = mkT "Build the project" "build";
        check-cargo = mkT "Run cargo check" "check";
        update-cargo = mkT "Update dependencies" "update";
        check.deps = ["check-cargo"];
        update.deps = ["update-cargo"];
        build.deps = ["build-cargo"];
      };
    })
    (mkIf cfg.enableHooks {
      programs.lefthook.config = {
        pre-commit.commands = {
          format-cargo = mkH "*.rs" "fmt -- {staged_files}" {stage_fixed = true;};
          check-cargo = mkH "*.{rs,toml}" "check" {};
        };
        pre-push.commands = {
          check-cargo-fmt = mkH "*.rs" "fmt --check" {};
          check-cargo-check = mkH "*.{rs,toml}" "check" {};
          check-cargo-test = mkH "*.{rs,toml}" "test" {};
        };
      };
    })
  ]);
}
