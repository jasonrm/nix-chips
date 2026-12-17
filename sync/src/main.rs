use chips_sync::{dirs, env, error, files, idea_workspace, retire, serve_static, shims};
use clap::{Parser, Subcommand};
use std::path::PathBuf;
use std::process::ExitCode;

#[derive(Debug, Parser)]
#[command(
    name = "chips-sync",
    about = "nix-chips file, shim, secret, IDE, and static serving helper"
)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Debug, Subcommand)]
enum Command {
    /// Create and chmod managed directories
    Dirs {
        #[arg(long)]
        manifest: PathBuf,
    },
    /// Atomically install and prune managed shims
    Shims {
        #[arg(long)]
        manifest: PathBuf,
    },
    /// Synchronize managed files and directories
    Files {
        #[arg(long)]
        manifest: PathBuf,
        #[arg(long = "protected-root")]
        protected_roots: Vec<String>,
    },
    /// TOCTOU-safe SHA-256-guarded removal of obsolete files
    Retire {
        #[arg(long)]
        manifest: PathBuf,
    },
    /// Compose runtime .env files from decrypted collections
    EnvCompose {
        #[arg(long)]
        manifest: PathBuf,
    },
    /// Validate decrypted .env collections and key ownership
    EnvCheck {
        #[arg(long)]
        manifest: PathBuf,
    },
    /// Update JetBrains .idea/workspace.xml and .idea/php.xml
    IdeaWorkspace {
        #[arg(long)]
        manifest: PathBuf,
    },
    /// Serve a static directory over HTTP/1.1
    ServeStatic {
        #[arg(long)]
        root: PathBuf,
        #[arg(long)]
        bind: String,
    },
}

fn run_cli(cli: Cli) -> error::Result<()> {
    match cli.command {
        Command::Dirs { manifest } => dirs::run(&manifest),
        Command::Shims { manifest } => shims::run(&manifest),
        Command::Files {
            manifest,
            protected_roots,
        } => files::run(&manifest, &protected_roots),
        Command::Retire { manifest } => retire::run(&manifest),
        Command::EnvCompose { manifest } => env::run_compose(&manifest),
        Command::EnvCheck { manifest } => env::run_check(&manifest),
        Command::IdeaWorkspace { manifest } => idea_workspace::run(&manifest),
        Command::ServeStatic { root, bind } => serve_static::run(&root, &bind),
    }
}

fn main() -> ExitCode {
    let cli = Cli::parse();
    match run_cli(cli) {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("chips-sync error: {}", err);
            ExitCode::FAILURE
        }
    }
}
