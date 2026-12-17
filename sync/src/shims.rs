use crate::error::{Result, SyncError};
use crate::safety::{
    absolutize, atomic_write_file, canonical_with_missing_tail, check_not_protected,
    collect_protected_roots, path_within, reject_dangling_symlink_in_path, validate_relative_path,
};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};

const SHIMS_MANIFEST_FILE: &str = ".chips-shims-manifest";

fn validate_shim_name(name: &str) -> Result<()> {
    validate_relative_path(name, false)?;
    let lower = name.to_ascii_lowercase();
    if name.contains('/')
        || name.contains('\\')
        || lower == SHIMS_MANIFEST_FILE
        || lower.starts_with(".chips-shims-tmp.")
        || lower.starts_with(".chips-shims-bak.")
        || lower.starts_with(".chips-shims-probe.")
    {
        return Err(SyncError::new(format!("Invalid shim name: {:?}", name)));
    }
    Ok(())
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ShimsManifest {
    pub bin_dir: String,
    pub shims: Vec<ShimEntry>,
    #[serde(default)]
    pub protected_roots: Vec<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ShimEntry {
    pub name: String,
    pub target: String,
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct StoredShimsManifest {
    managed: BTreeMap<String, String>,
}

pub fn run(manifest_path: &Path) -> Result<()> {
    let raw = fs::read_to_string(manifest_path).map_err(|e| {
        SyncError::new(format!(
            "Failed to read shims manifest {}: {}",
            manifest_path.display(),
            e
        ))
    })?;
    let manifest: ShimsManifest = serde_json::from_str(&raw)?;
    run_manifest(&manifest)
}

fn resolve_shim_target(name: &str, raw_target: &str) -> Result<PathBuf> {
    let p = Path::new(raw_target);
    if !p.is_absolute() {
        return Err(SyncError::new(format!(
            "Shim {:?} target must be an absolute path: {}",
            name, raw_target
        )));
    }
    if let Ok(meta) = fs::metadata(p)
        && meta.is_dir()
    {
        let candidate = p.join("bin").join(name);
        if candidate.is_file() {
            return Ok(candidate);
        }
        let bin_dir = p.join("bin");
        if bin_dir.is_dir() {
            let entries: Vec<PathBuf> = fs::read_dir(&bin_dir)?
                .filter_map(|e| e.ok().map(|de| de.path()))
                .filter(|path| path.is_file())
                .collect();
            if entries.len() == 1 {
                return Ok(entries.into_iter().next().unwrap());
            }
        }
        return Err(SyncError::new(format!(
            "Shim {:?} target {} is a directory without bin/{}",
            name, raw_target, name
        )));
    }
    Ok(p.to_path_buf())
}

pub fn run_manifest(manifest: &ShimsManifest) -> Result<()> {
    if manifest.bin_dir.trim().is_empty() {
        return Err(SyncError::new("shims manifest binDir cannot be empty"));
    }
    let raw_bin_dir = absolutize(Path::new(&manifest.bin_dir))?;
    let bin_parent = raw_bin_dir.parent().ok_or_else(|| {
        SyncError::new(format!(
            "shims manifest binDir {} has no parent directory",
            raw_bin_dir.display()
        ))
    })?;
    let bin_leaf = raw_bin_dir.file_name().ok_or_else(|| {
        SyncError::new(format!(
            "shims manifest binDir {} has no directory name",
            raw_bin_dir.display()
        ))
    })?;

    reject_dangling_symlink_in_path(bin_parent)?;
    let protected = collect_protected_roots(&manifest.protected_roots);
    check_not_protected(&raw_bin_dir, &protected)?;
    let bin_dir = canonical_with_missing_tail(bin_parent)?.join(bin_leaf);
    for prot in &protected {
        if path_within(&bin_dir, prot)? {
            return Err(SyncError::new(format!(
                "Refusing to manage shims inside protected root {}",
                prot.display()
            )));
        }
    }

    let mut seen_names = HashSet::new();
    let mut validated_entries: Vec<(&ShimEntry, PathBuf)> =
        Vec::with_capacity(manifest.shims.len());
    for entry in &manifest.shims {
        validate_shim_name(&entry.name)?;
        if !seen_names.insert(entry.name.clone()) {
            return Err(SyncError::new(format!(
                "Duplicate shim name in manifest: {:?}",
                entry.name
            )));
        }
        let resolved_target = resolve_shim_target(&entry.name, &entry.target)?;
        validated_entries.push((entry, resolved_target));
    }

    let state_path = bin_dir.join(SHIMS_MANIFEST_FILE);
    check_not_protected(&state_path, &protected)?;
    for (entry, resolved_target) in &validated_entries {
        check_not_protected(&bin_dir.join(&entry.name), &protected)?;
        check_not_protected(Path::new(&entry.target), &protected)?;
        check_not_protected(resolved_target, &protected)?;
    }

    if let Ok(meta) = fs::symlink_metadata(&bin_dir) {
        if meta.file_type().is_symlink() || !meta.file_type().is_dir() {
            return Err(SyncError::new(format!(
                "Shims binDir {} exists and is not a real directory",
                bin_dir.display()
            )));
        }
    } else {
        fs::create_dir_all(&bin_dir)?;
    }

    if let Ok(meta) = fs::symlink_metadata(&state_path)
        && (meta.file_type().is_symlink() || !meta.file_type().is_file())
    {
        return Err(SyncError::new(format!(
            "Refusing non-regular shims state file at {}",
            state_path.display()
        )));
    }

    let previous: StoredShimsManifest = if state_path.exists() {
        let raw = fs::read_to_string(&state_path)?;
        let parsed: StoredShimsManifest = serde_json::from_str(&raw).map_err(|e| {
            SyncError::new(format!(
                "Corrupted shims manifest {}: {}",
                state_path.display(),
                e
            ))
        })?;
        for old_name in parsed.managed.keys() {
            validate_shim_name(old_name)?;
            check_not_protected(&bin_dir.join(old_name), &protected)?;
        }
        parsed
    } else {
        StoredShimsManifest::default()
    };

    for (entry, _) in &validated_entries {
        let dest = bin_dir.join(&entry.name);
        if let Ok(meta) = fs::symlink_metadata(&dest)
            && !meta.file_type().is_symlink()
        {
            return Err(SyncError::new(format!(
                "Refusing to overwrite non-symlink user file at {}",
                dest.display()
            )));
        }
    }

    let mut new_managed: BTreeMap<String, String> = BTreeMap::new();
    for (entry, resolved_target) in validated_entries {
        let target_str = resolved_target.to_string_lossy().to_string();
        let dest = bin_dir.join(&entry.name);

        if let Ok(meta) = fs::symlink_metadata(&dest)
            && meta.file_type().is_symlink()
            && let Ok(cur) = fs::read_link(&dest)
            && cur == resolved_target
        {
            new_managed.insert(entry.name.clone(), target_str);
            continue;
        }

        atomic_symlink(&resolved_target, &dest)?;
        new_managed.insert(entry.name.clone(), target_str);
    }

    for (old_name, old_target) in &previous.managed {
        if new_managed.contains_key(old_name) {
            continue;
        }
        let old_path = bin_dir.join(old_name);
        if let Ok(meta) = fs::symlink_metadata(&old_path)
            && meta.file_type().is_symlink()
            && let Ok(cur) = fs::read_link(&old_path)
            && cur == Path::new(old_target)
        {
            let _ = fs::remove_file(&old_path);
        }
    }

    let serialized = serde_json::to_string_pretty(&StoredShimsManifest {
        managed: new_managed,
    })? + "\n";
    atomic_write_file(&state_path, serialized.as_bytes(), 0o644)?;
    Ok(())
}

pub fn atomic_symlink(target: &Path, dest: &Path) -> Result<()> {
    let parent = dest.parent().ok_or_else(|| {
        SyncError::new(format!("Cannot symlink {}: no parent directory", dest.display()))
    })?;
    let canon_parent = canonical_with_missing_tail(parent)?;
    fs::create_dir_all(&canon_parent)?;
    let dest_name = dest.file_name().ok_or_else(|| {
        SyncError::new(format!("Cannot symlink {}: no file name", dest.display()))
    })?;
    let resolved_dest = canon_parent.join(dest_name);

    let tmp_name = format!(
        ".chips-shims-tmp.{}.{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0)
    );
    let tmp_path = canon_parent.join(tmp_name);
    if fs::symlink_metadata(&tmp_path).is_ok() {
        let _ = fs::remove_file(&tmp_path);
    }
    symlink(target, &tmp_path)?;
    if let Err(err) = fs::rename(&tmp_path, &resolved_dest) {
        let _ = fs::remove_file(&tmp_path);
        return Err(SyncError::new(format!(
            "Failed to replace symlink {}: {}",
            dest.display(),
            err
        )));
    }
    Ok(())
}
