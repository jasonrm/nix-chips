use crate::{Result, err};
use serde::de::DeserializeOwned;
use sha2::{Digest, Sha256};
use std::io::Write;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::{env, fs};
use tempfile::NamedTempFile;

pub fn read_manifest<T: DeserializeOwned>(p: &Path) -> Result<T> {
    Ok(serde_json::from_str(&fs::read_to_string(p)?)?)
}

pub fn validate_rel(raw: &str, dot: bool) -> Result<()> {
    let ok = (raw == "." && dot)
        || (!raw.is_empty()
            && !raw.contains(['\0', '\\'])
            && !Path::new(raw).is_absolute()
            && !raw.split('/').any(|p| matches!(p, "" | "." | "..")));
    ok.then_some(())
        .ok_or_else(|| format!("Invalid path: {raw:?}").into())
}

pub fn parse_mode(m: &str) -> Result<u32> {
    if (1..=4).contains(&m.len()) && m.chars().all(|c| ('0'..='7').contains(&c)) {
        return Ok(u32::from_str_radix(m, 8)?);
    }
    err(format!("Invalid mode: {m:?}"))
}

pub fn sha256_hex(b: &[u8]) -> String {
    Sha256::digest(b)
        .iter()
        .map(|x| format!("{x:02x}"))
        .collect()
}

pub fn resolve_path(p: &Path) -> Result<PathBuf> {
    let abs = if p.is_absolute() {
        p.into()
    } else {
        env::current_dir()?.join(p)
    };
    let (mut cur, mut tail) = (abs.as_path(), Vec::new());
    while !cur.exists() {
        let (Some(par), Some(n)) = (cur.parent(), cur.file_name()) else {
            break;
        };
        tail.push(n.to_os_string());
        cur = par;
    }
    let mut base = fs::canonicalize(cur).unwrap_or_else(|_| cur.into());
    tail.into_iter().rev().for_each(|s| base.push(s));
    Ok(base)
}

pub fn protected_roots(explicit: &[String]) -> Vec<PathBuf> {
    let mut v: Vec<PathBuf> = explicit
        .iter()
        .filter(|r| !r.trim().is_empty())
        .map(PathBuf::from)
        .collect();
    if let Ok(h) = env::var("HOME")
        && !h.trim().is_empty()
    {
        v.extend([
            Path::new(&h).join(".claude"),
            Path::new(&h).join(".claude.json"),
        ]);
    }
    if let Ok(s) = env::var("USER_CLAUDE_SKILLS")
        && Path::new(s.trim()).is_absolute()
    {
        v.push(s.trim().into());
    }
    v.into_iter()
        .map(|r| resolve_path(&r).unwrap_or(r))
        .collect()
}

pub fn check_not_inside_protected(dest: &Path, prot: &[PathBuf]) -> Result<()> {
    let res = resolve_path(dest)?;
    if prot.iter().any(|r| res.starts_with(r)) {
        err(format!("Protected path: {}", dest.display()))
    } else {
        Ok(())
    }
}

pub fn check_unprotected(dest: &Path, prot: &[PathBuf]) -> Result<()> {
    let res = resolve_path(dest)?;
    if prot
        .iter()
        .any(|r| res.starts_with(r) || r.starts_with(&res))
    {
        err(format!("Protected path: {}", dest.display()))
    } else {
        Ok(())
    }
}

pub fn ensure_within(p: &Path, root: &Path) -> Result<PathBuf> {
    let (cr, cp) = (resolve_path(root)?, resolve_path(p)?);
    cp.starts_with(&cr)
        .then_some(cp)
        .ok_or_else(|| format!("{} escapes {}", p.display(), cr.display()).into())
}

pub fn atomic_write(dest: &Path, content: &[u8], mode: u32) -> Result<()> {
    let cp = resolve_path(dest.parent().ok_or("No parent")?)?;
    fs::create_dir_all(&cp)?;
    let mut tmp = NamedTempFile::new_in(&cp)?;
    tmp.write_all(content)?;
    fs::set_permissions(tmp.path(), fs::Permissions::from_mode(mode))?;
    tmp.persist(cp.join(dest.file_name().ok_or("No name")?))?;
    Ok(())
}

pub fn ensure_mode(p: &Path, mode: u32) -> Result<()> {
    if (fs::symlink_metadata(p)?.mode() & 0o7777) != mode {
        fs::set_permissions(p, fs::Permissions::from_mode(mode))?;
    }
    Ok(())
}
