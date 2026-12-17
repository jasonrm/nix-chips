{
  pkgs,
  chips,
  system,
  lib,
  config,
  ...
}: let
  inherit (lib) escapeShellArg mkDefault mkEnableOption mkIf mkOption optional types;
  cfg = config.programs.rust;

  chipsSyncCmd =
    if pkgs ? chips-sync
    then "${pkgs.chips-sync}/bin/chips-sync"
    else "chips-sync";

  workspaceFile =
    if cfg.workingDirectory != null
    then "${cfg.workingDirectory}/.idea/workspace.xml"
    else ".idea/workspace.xml";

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
      mkdir -p $out
      ln -s ${cfg.toolchain}/* $out/
      rm $out/bin
      mkdir -p $out/bin
      ln -s ${cfg.toolchain}/bin/* $out/bin/
      for i in $out/bin/*; do
          wrapProgram "$i" --prefix PATH : ${lib.makeBinPath [cfg.toolchain]}
      done
    '';
  };
in {
  options.programs.rust = with types; {
    enable = mkEnableOption "rust support";
    enableBlaze = mkEnableOption "the Blaze CLI in the dev shell (aarch64-darwin and aarch64-linux only)";

    contents = mkOption {
      type = listOf package;
      default = [
        pkgs.rustc
        pkgs.cargo
        pkgs.clippy
        pkgs.rustfmt
        pkgs.cargo-sort
        pkgs.cargo-watch
        pkgs.cargo-outdated
        pkgs.cargo-udeps
        pkgs.rust-analyzer
      ];
      description = "Additional packages to include in the dev shell";
    };

    toolchain = mkOption {
      type = package;
      default =
        if config.toolchains.rust.enable
        then config.toolchains.rust.toolchain
        else
          pkgs.symlinkJoin {
            name = "rust-toolchain";
            paths = cfg.contents;
          };
      description = "The rust toolchain to use";
    };

    toolchainOutput = mkOption {
      type = package;
      default = toolchain-with-path;
      readOnly = true;
    };

    standardLibraryOutput = mkOption {
      type = either package path;
      default = config.toolchains.rust.stdLib;
      description = "Path to the Rust standard library source.";
    };

    workingDirectory = mkOption {
      type = nullOr str;
      default =
        if config.dir.project != null && config.dir.project != "/dev/null"
        then config.dir.project
        else null;
    };

    enableTasks = mkOption {
      type = bool;
      default = true;
      description = "Whether to register Cargo tasks in Taskfile.";
    };

    enableHooks = mkOption {
      type = bool;
      default = false;
      description = "Whether to register Cargo git hooks in Lefthook.";
    };
  };

  config = mkIf cfg.enable (lib.mkMerge [
    {
      programs.zed.settings = mkIf config.programs.zed.enable {
        lsp.rust-analyzer = {
          initialization_options.cargo.allTargets = false;
          binary.path = "${cfg.toolchainOutput}/bin/rust-analyzer";
        };
      };

      devShell = {
        nativeBuildInputs =
          [toolchain-with-path]
          ++ optional cfg.enableBlaze (
            chips.inputs.blaze.packages.${system}.default
            or (throw "programs.rust.enableBlaze: upstream Blaze does not provide a package for ${system}")
          );
        contents = optional pkgs.stdenv.hostPlatform.isDarwin pkgs.libiconv;
        env = mkIf (!config.toolchains.rust.enable) {
          RUST_TOOLCHAIN_BIN = mkDefault "${cfg.toolchain}/bin";
          RUST_STD_LIB = mkDefault "${cfg.standardLibraryOutput}";
        };
        hooks = {
          rust-idea-workspace = {
            phase = "files";
            script = ''
              if [ -e ${escapeShellArg workspaceFile} ]; then
                ${chipsSyncCmd} idea-workspace --manifest ${escapeShellArg "${ideaManifest}"}
              fi
            '';
          };
          rust-info = {
            phase = "setup";
            script = ''
              if [ -n "''${NIX_CHIPS_VERBOSE:-}" ]; then
                echo "RUST_TOOLCHAIN_BIN=${cfg.toolchain}/bin"
                echo "RUST_STD_LIB=${cfg.standardLibraryOutput}"
              fi
            '';
          };
        };
      };
    }

    (mkIf cfg.enableTasks {
      programs.taskfile.enable = mkDefault true;
      programs.taskfile.config.tasks = {
        build-cargo = {
          dir = cfg.workingDirectory;
          desc = "Build the project";
          cmds = ["${cfg.toolchainOutput}/bin/cargo build"];
        };
        check-cargo = {
          dir = cfg.workingDirectory;
          desc = "Run cargo check";
          cmds = ["${cfg.toolchainOutput}/bin/cargo check"];
        };
        update-cargo = {
          dir = cfg.workingDirectory;
          desc = "Update dependencies";
          cmds = ["${cfg.toolchainOutput}/bin/cargo update"];
        };

        check.deps = ["check-cargo"];
        update.deps = ["update-cargo"];
        build.deps = ["build-cargo"];
      };
    })

    (mkIf cfg.enableHooks {
      programs.lefthook.config = {
        pre-commit.commands = {
          format-cargo = {
            glob = mkDefault "*.rs";
            run = mkDefault "${cfg.toolchainOutput}/bin/cargo fmt -- {staged_files}";
            stage_fixed = true;
            root = mkDefault cfg.workingDirectory;
          };
          check-cargo = {
            glob = mkDefault "*.{rs,toml}";
            run = mkDefault "${cfg.toolchainOutput}/bin/cargo check";
            root = mkDefault cfg.workingDirectory;
          };
        };
        pre-push.commands = {
          check-cargo-fmt = {
            glob = mkDefault "*.rs";
            run = mkDefault "${cfg.toolchainOutput}/bin/cargo fmt --check";
            root = mkDefault cfg.workingDirectory;
          };
          check-cargo-check = {
            glob = mkDefault "*.{rs,toml}";
            run = mkDefault "${cfg.toolchainOutput}/bin/cargo check";
            root = mkDefault cfg.workingDirectory;
          };
          check-cargo-test = {
            glob = mkDefault "*.{rs,toml}";
            run = mkDefault "${cfg.toolchainOutput}/bin/cargo test";
            root = mkDefault cfg.workingDirectory;
          };
        };
      };
    })
  ]);
}
