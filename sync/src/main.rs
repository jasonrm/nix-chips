use chips_sync::{dirs, env, files, idea_workspace, retire, serve_static, shims};
use clap::{Args, Parser, Subcommand};
use std::path::PathBuf;
use std::process::ExitCode;

#[derive(Args)]
struct Manifest {
    #[arg(long)]
    manifest: PathBuf,
}

#[derive(Parser)]
#[command(name = "chips-sync")]
struct Cli {
    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    Dirs(Manifest),
    Shims(Manifest),
    Files {
        #[arg(long)]
        manifest: PathBuf,
        #[arg(long = "protected-root")]
        protected_roots: Vec<String>,
    },
    Retire(Manifest),
    EnvCompose(Manifest),
    EnvCheck(Manifest),
    IdeaWorkspace(Manifest),
    ServeStatic {
        #[arg(long)]
        root: PathBuf,
        #[arg(long)]
        bind: String,
    },
}

fn main() -> ExitCode {
    let r = match Cli::parse().cmd {
        Cmd::Dirs(m) => dirs::run(&m.manifest),
        Cmd::Shims(m) => shims::run(&m.manifest),
        Cmd::Files {
            manifest,
            protected_roots,
        } => files::run(&manifest, &protected_roots),
        Cmd::Retire(m) => retire::run(&m.manifest),
        Cmd::EnvCompose(m) => env::run_compose(&m.manifest),
        Cmd::EnvCheck(m) => env::run_check(&m.manifest),
        Cmd::IdeaWorkspace(m) => idea_workspace::run(&m.manifest),
        Cmd::ServeStatic { root, bind } => serve_static::run(&root, &bind),
    };
    if let Err(e) = r {
        eprintln!("chips-sync error: {e}");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
