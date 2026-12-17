use crate::error::{Result, SyncError};
use crate::safety::absolutize;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::fs::{self, File};
use std::io;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use subtle::ConstantTimeEq;

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RetireManifest {
    #[serde(default)]
    pub project_dir: Option<String>,
    pub entries: Vec<RetireEntry>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RetireEntry {
    pub path: String,
    pub sha256: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RetireOutcome {
    Absent,
    Removed,
    RetainedMismatch,
    RetainedError,
}

pub fn run(manifest_path: &Path) -> Result<()> {
    let raw = fs::read_to_string(manifest_path).map_err(|e| {
        SyncError::new(format!(
            "Failed to read retire manifest {}: {}",
            manifest_path.display(),
            e
        ))
    })?;
    let manifest: RetireManifest = serde_json::from_str(&raw)?;
    run_manifest(&manifest)?;
    Ok(())
}

pub fn run_manifest(manifest: &RetireManifest) -> Result<Vec<RetireOutcome>> {
    let base_dir = match &manifest.project_dir {
        Some(p) if !p.is_empty() && p != "/dev/null" => absolutize(Path::new(p))?,
        _ => std::env::current_dir()?,
    };

    let mut outcomes = Vec::with_capacity(manifest.entries.len());
    for entry in &manifest.entries {
        let expected = decode_hex_32(&entry.sha256)?;
        let target_path = if Path::new(&entry.path).is_absolute() {
            Path::new(&entry.path).to_path_buf()
        } else {
            base_dir.join(&entry.path)
        };
        let outcome = retire_one(&target_path, &expected);
        outcomes.push(outcome);
    }
    Ok(outcomes)
}

pub fn retire_one(path: &Path, expected_sha256: &[u8; 32]) -> RetireOutcome {
    let before = match fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return RetireOutcome::Absent,
        Err(_) => {
            eprintln!("Could not inspect obsolete file; retained: {}", path.display());
            return RetireOutcome::RetainedError;
        }
    };

    if !before.file_type().is_file() {
        eprintln!(
            "Obsolete file differs or cannot be safely removed; retained for manual review: {}",
            path.display()
        );
        return RetireOutcome::RetainedMismatch;
    }

    let Ok(mut file) = File::open(path) else {
        eprintln!(
            "Obsolete file differs or cannot be safely removed; retained for manual review: {}",
            path.display()
        );
        return RetireOutcome::RetainedError;
    };

    let mut hasher = Sha256::new();
    if io::copy(&mut file, &mut hasher).is_err() {
        eprintln!(
            "Obsolete file differs or cannot be safely removed; retained for manual review: {}",
            path.display()
        );
        return RetireOutcome::RetainedError;
    }
    let digest = hasher.finalize();

    let Ok(fd_meta) = file.metadata() else {
        eprintln!(
            "Obsolete file differs or cannot be safely removed; retained for manual review: {}",
            path.display()
        );
        return RetireOutcome::RetainedError;
    };

    let Ok(after) = fs::symlink_metadata(path) else {
        eprintln!(
            "Obsolete file differs or cannot be safely removed; retained for manual review: {}",
            path.display()
        );
        return RetireOutcome::RetainedError;
    };

    if !same_file_snapshot(&before, &fd_meta) || !same_file_snapshot(&before, &after) {
        eprintln!(
            "Obsolete file changed during inspection; retained for manual review: {}",
            path.display()
        );
        return RetireOutcome::RetainedMismatch;
    }

    if !bool::from(digest.as_slice().ct_eq(expected_sha256)) {
        eprintln!(
            "Obsolete file differs or cannot be safely removed; retained for manual review: {}",
            path.display()
        );
        return RetireOutcome::RetainedMismatch;
    }

    match fs::remove_file(path) {
        Ok(()) => RetireOutcome::Removed,
        Err(_) => {
            eprintln!(
                "Obsolete file differs or cannot be safely removed; retained for manual review: {}",
                path.display()
            );
            RetireOutcome::RetainedError
        }
    }
}

fn same_file_snapshot(a: &fs::Metadata, b: &fs::Metadata) -> bool {
    a.dev() == b.dev()
        && a.ino() == b.ino()
        && a.size() == b.size()
        && a.mtime() == b.mtime()
        && a.mtime_nsec() == b.mtime_nsec()
        && a.ctime() == b.ctime()
        && a.ctime_nsec() == b.ctime_nsec()
}

fn decode_hex_32(hex: &str) -> Result<[u8; 32]> {
    if hex.len() != 64 {
        return Err(SyncError::new(format!(
            "Invalid sha256 length (expected 64 hex chars): {}",
            hex
        )));
    }
    let mut out = [0u8; 32];
    for (idx, chunk) in hex.as_bytes().chunks_exact(2).enumerate() {
        let s = std::str::from_utf8(chunk)
            .map_err(|_| SyncError::new(format!("Invalid sha256 hex: {}", hex)))?;
        out[idx] = u8::from_str_radix(s, 16)
            .map_err(|_| SyncError::new(format!("Invalid sha256 hex: {}", hex)))?;
    }
    Ok(out)
}
