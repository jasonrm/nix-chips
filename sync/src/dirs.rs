use crate::safety::*;
use crate::{Result, err};
use serde::Deserialize;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct Manifest {
    directories: Vec<Entry>,
    root: Option<String>,
    protected_roots: Vec<String>,
}

#[derive(Deserialize)]
struct Entry {
    path: String,
    mode: String,
}

pub fn run(manifest_path: &Path) -> Result<()> {
    let m: Manifest = read_manifest(manifest_path)?;
    let prot = protected_roots(&m.protected_roots);
    let root = m
        .root
        .as_deref()
        .filter(|r| !r.is_empty())
        .map(PathBuf::from);
    let cwd = std::env::current_dir()?;
    for e in &m.directories {
        if e.path.trim().is_empty() || e.path.contains('\0') {
            return err(format!("Invalid directory: {:?}", e.path));
        }
        let (mode, raw) = (parse_mode(&e.mode)?, Path::new(&e.path));
        if let Some(r) = root.as_deref().or((!raw.is_absolute()).then_some(&cwd)) {
            ensure_within(raw, r)?;
        }
        if fs::symlink_metadata(raw).is_ok_and(|x| x.file_type().is_symlink()) {
            return err(format!("Refusing symlink dir {}", raw.display()));
        }
        let res = resolve_path(raw)?;
        check_unprotected(&res, &prot)?;
        fs::create_dir_all(&res)?;
        fs::set_permissions(&res, fs::Permissions::from_mode(mode))?;
    }
    Ok(())
}
