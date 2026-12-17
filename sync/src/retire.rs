use crate::safety::{read_manifest, resolve_path, sha256_hex};
use crate::{Result, err};
use serde::Deserialize;
use std::fs::{self, File};
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use subtle::ConstantTimeEq;

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct Manifest {
    project_dir: Option<String>,
    entries: Vec<Entry>,
}

#[derive(Deserialize)]
struct Entry {
    path: String,
    sha256: String,
}

pub fn run(manifest_path: &Path) -> Result<()> {
    let m: Manifest = read_manifest(manifest_path)?;
    let base = match m.project_dir.as_deref() {
        Some(p) if !p.is_empty() && p != "/dev/null" => resolve_path(Path::new(p))?,
        _ => std::env::current_dir()?,
    };
    for e in &m.entries {
        if e.sha256.len() != 64 || !e.sha256.bytes().all(|b| b.is_ascii_hexdigit()) {
            return err(format!("Invalid sha256: {}", e.sha256));
        }
        let p = Path::new(&e.path);
        let t = if p.is_absolute() {
            p.into()
        } else {
            base.join(p)
        };
        retire_one(&t, &e.sha256.to_ascii_lowercase());
    }
    Ok(())
}

pub fn retire_one(path: &Path, expected_hex: &str) -> bool {
    let Ok(before) = fs::symlink_metadata(path) else {
        return false;
    };
    if !before.file_type().is_file() {
        return false;
    }
    let Ok(mut f) = File::open(path) else {
        return false;
    };
    let mut buf = Vec::new();
    if f.read_to_end(&mut buf).is_err() {
        return false;
    }
    let (Ok(fm), Ok(after)) = (f.metadata(), fs::symlink_metadata(path)) else {
        return false;
    };
    let id = |m: &fs::Metadata| (m.dev(), m.ino(), m.size(), m.mtime(), m.mtime_nsec());
    let actual = sha256_hex(&buf);
    if id(&before) != id(&fm)
        || id(&before) != id(&after)
        || !bool::from(actual.as_bytes().ct_eq(expected_hex.as_bytes()))
    {
        eprintln!("Obsolete file differs; retained: {}", path.display());
        return false;
    }
    fs::remove_file(path).is_ok()
}
