use crate::safety::*;
use crate::{Result, err};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};

const STATE: &str = ".chips-shims-manifest";

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct Manifest {
    bin_dir: String,
    shims: Vec<Entry>,
    protected_roots: Vec<String>,
}

#[derive(Deserialize)]
struct Entry {
    name: String,
    target: String,
}

#[derive(Default, Serialize, Deserialize)]
struct State {
    managed: BTreeMap<String, String>,
}

fn bad_name(n: &str) -> bool {
    validate_rel(n, false).is_err()
        || n.contains('/')
        || n == STATE
        || n.starts_with(".chips-shims-")
}

fn resolve_target(name: &str, raw: &str) -> Result<PathBuf> {
    let p = Path::new(raw);
    if !p.is_absolute() {
        return err(format!("Shim {name:?} target must be absolute"));
    }
    if !fs::metadata(p).is_ok_and(|m| m.is_dir()) {
        return Ok(p.into());
    }
    let direct = p.join("bin").join(name);
    if direct.is_file() {
        return Ok(direct);
    }
    let mut it = fs::read_dir(p.join("bin"))?
        .flatten()
        .map(|d| d.path())
        .filter(|f| f.is_file());
    match (it.next(), it.next()) {
        (Some(only), None) => Ok(only),
        _ => err(format!("Shim {name:?} missing bin/{name}")),
    }
}

pub fn run(manifest_path: &Path) -> Result<()> {
    let m: Manifest = read_manifest(manifest_path)?;
    if m.bin_dir.trim().is_empty() {
        return err("binDir cannot be empty");
    }
    let prot = protected_roots(&m.protected_roots);
    let bin = resolve_path(Path::new(&m.bin_dir))?;
    check_unprotected(&bin, &prot)?;
    if fs::symlink_metadata(&bin).is_ok_and(|x| !x.file_type().is_dir()) {
        return err("binDir is not a directory");
    }
    fs::create_dir_all(&bin)?;

    let (mut seen, mut entries) = (HashSet::new(), Vec::new());
    for e in &m.shims {
        if bad_name(&e.name) || !seen.insert(&e.name) {
            return err(format!("Invalid/duplicate shim: {:?}", e.name));
        }
        let (target, dest) = (resolve_target(&e.name, &e.target)?, bin.join(&e.name));
        check_unprotected(&dest, &prot)?;
        check_unprotected(&target, &prot)?;
        if fs::symlink_metadata(&dest).is_ok_and(|x| !x.file_type().is_symlink()) {
            return err(format!("Refusing to overwrite {}", dest.display()));
        }
        entries.push((&e.name, target));
    }
    let sp = bin.join(STATE);
    let prev: State = if sp.exists() {
        read_manifest(&sp)?
    } else {
        Default::default()
    };
    let mut managed = BTreeMap::new();
    for (name, target) in entries {
        let dest = bin.join(name);
        if fs::read_link(&dest).ok().as_deref() != Some(target.as_path()) {
            atomic_symlink(&target, &dest)?;
        }
        managed.insert(name.clone(), target.to_string_lossy().into());
    }
    for (old, old_t) in &prev.managed {
        let p = bin.join(old);
        if !managed.contains_key(old)
            && !bad_name(old)
            && fs::read_link(&p).ok().as_deref() == Some(Path::new(old_t))
        {
            let _ = fs::remove_file(&p);
        }
    }
    let body = format!("{}\n", serde_json::to_string_pretty(&State { managed })?);
    atomic_write(&sp, body.as_bytes(), 0o644)
}

pub fn atomic_symlink(target: &Path, dest: &Path) -> Result<()> {
    let parent = resolve_path(dest.parent().ok_or("No parent")?)?;
    fs::create_dir_all(&parent)?;
    let ns = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_nanos());
    let tmp = parent.join(format!(".chips-shims-tmp.{}.{ns}", std::process::id()));
    let _ = fs::remove_file(&tmp);
    symlink(target, &tmp)?;
    let res = fs::rename(&tmp, parent.join(dest.file_name().ok_or("No name")?));
    if res.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    Ok(res?)
}
