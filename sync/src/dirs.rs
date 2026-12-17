use crate::error::{Result, SyncError};
use crate::safety::{
    collect_protected_roots, ensure_dir_no_symlink_escape, parse_octal_mode, path_within,
};
use serde::Deserialize;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DirsManifest {
    pub directories: Vec<DirEntry>,
    #[serde(default)]
    pub root: Option<String>,
    #[serde(default)]
    pub protected_roots: Vec<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DirEntry {
    pub path: String,
    pub mode: String,
}

pub fn run(manifest_path: &Path) -> Result<()> {
    let raw = fs::read_to_string(manifest_path).map_err(|e| {
        SyncError::new(format!(
            "Failed to read dirs manifest {}: {}",
            manifest_path.display(),
            e
        ))
    })?;
    let manifest: DirsManifest = serde_json::from_str(&raw)?;
    run_manifest(&manifest)
}

pub fn run_manifest(manifest: &DirsManifest) -> Result<()> {
    let protected = collect_protected_roots(&manifest.protected_roots);
    let explicit_root = manifest.root.as_deref().map(PathBuf::from);
    let cwd = std::env::current_dir()?;

    for entry in &manifest.directories {
        if entry.path.trim().is_empty() || entry.path.contains('\0') {
            return Err(SyncError::new(format!(
                "Invalid directory path: {:?}",
                entry.path
            )));
        }
        let mode = parse_octal_mode(&entry.mode)?;
        let raw_path = Path::new(&entry.path);
        let effective_root = if let Some(ref r) = explicit_root {
            Some(r.as_path())
        } else if !raw_path.is_absolute() {
            Some(cwd.as_path())
        } else {
            None
        };

        for prot in &protected {
            if path_within(raw_path, prot)? {
                return Err(SyncError::new(format!(
                    "Refusing to create directory {} inside protected root {}",
                    raw_path.display(),
                    prot.display()
                )));
            }
        }

        ensure_dir_no_symlink_escape(raw_path, effective_root)?;

        // Walk existing prefix from effective_root (or raw_path ancestors) to reject
        // intermediate symlink components inside the target tree before mkdir -p.
        if let Some(root) = effective_root {
            let abs_target = if raw_path.is_absolute() {
                raw_path.to_path_buf()
            } else {
                cwd.join(raw_path)
            };
            let abs_root = if root.is_absolute() {
                root.to_path_buf()
            } else {
                cwd.join(root)
            };
            if let Ok(rel) = abs_target.strip_prefix(&abs_root) {
                let mut cur = abs_root.clone();
                for comp in rel.components() {
                    cur.push(comp);
                    if let Ok(meta) = fs::symlink_metadata(&cur)
                        && meta.file_type().is_symlink()
                    {
                        return Err(SyncError::new(format!(
                            "Refusing symlinked directory component {} while creating {}",
                            cur.display(),
                            raw_path.display()
                        )));
                    }
                }
            }
        }

        fs::create_dir_all(raw_path)?;
        ensure_dir_no_symlink_escape(raw_path, effective_root)?;
        fs::set_permissions(raw_path, fs::Permissions::from_mode(mode))?;
    }
    Ok(())
}
