use crate::error::{Result, SyncError};
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use std::env;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Component, Path, PathBuf};
use tempfile::NamedTempFile;

pub fn validate_relative_path(raw: &str, allow_dot: bool) -> Result<()> {
    if raw.is_empty() || raw.contains('\0') {
        return Err(SyncError::new(format!(
            "Invalid relative path (empty or NUL): {:?}",
            raw
        )));
    }
    if raw == "." {
        if allow_dot {
            return Ok(());
        }
        return Err(SyncError::new("Path cannot be '.'"));
    }
    let path = Path::new(raw);
    if path.is_absolute() {
        return Err(SyncError::new(format!(
            "Path must be relative, got absolute path: {}",
            raw
        )));
    }
    for part in raw.split('/') {
        if part.is_empty() || part == "." || part == ".." {
            return Err(SyncError::new(format!(
                "Path contains invalid segment {:?}: {}",
                part, raw
            )));
        }
    }
    Ok(())
}

pub fn parse_octal_mode(mode: &str) -> Result<u32> {
    if mode.is_empty() || mode.len() > 4 || !mode.chars().all(|c| ('0'..='7').contains(&c)) {
        return Err(SyncError::new(format!("Invalid octal mode: {:?}", mode)));
    }
    u32::from_str_radix(mode, 8)
        .map_err(|e| SyncError::new(format!("Invalid octal mode {:?}: {}", mode, e)))
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{:02x}", b);
    }
    out
}

pub fn absolutize(path: &Path) -> Result<PathBuf> {
    if path.is_absolute() {
        Ok(lexical_normalize(path))
    } else {
        Ok(lexical_normalize(&env::current_dir()?.join(path)))
    }
}

pub fn lexical_normalize(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::Prefix(p) => out.push(p.as_os_str()),
            Component::RootDir => out.push(Component::RootDir.as_os_str()),
            Component::CurDir => {}
            Component::ParentDir => {
                if !out.pop() {
                    out.push("..");
                }
            }
            Component::Normal(s) => out.push(s),
        }
    }
    out
}

/// Resolve existing symlinked ancestors via `fs::canonicalize`, appending any
/// non-existent tail lexically normalized.
pub fn canonical_with_missing_tail(path: &Path) -> Result<PathBuf> {
    let abs = absolutize(path)?;
    let mut existing = abs.as_path();
    let mut tail: Vec<std::ffi::OsString> = Vec::new();

    loop {
        match fs::canonicalize(existing) {
            Ok(mut canon) => {
                for seg in tail.into_iter().rev() {
                    if seg == ".." {
                        canon.pop();
                    } else if seg != "." && !seg.is_empty() {
                        canon.push(seg);
                    }
                }
                return Ok(canon);
            }
            Err(err) if err.kind() == io::ErrorKind::NotFound => {
                let Some(name) = existing.file_name() else {
                    return Ok(abs);
                };
                tail.push(name.to_os_string());
                match existing.parent() {
                    Some(parent) => existing = parent,
                    None => return Ok(abs),
                }
            }
            Err(err) => {
                return Err(SyncError::new(format!(
                    "Failed to resolve path {}: {}",
                    existing.display(),
                    err
                )));
            }
        }
    }
}

fn dev_ino_set(path: &Path) -> HashSet<(u64, u64)> {
    let mut set = HashSet::new();
    if let Ok(m) = fs::symlink_metadata(path) {
        set.insert((m.dev(), m.ino()));
    }
    if let Ok(m) = fs::metadata(path) {
        set.insert((m.dev(), m.ino()));
    }
    set
}

fn canonical_path_within(cand: &Path, root: &Path) -> bool {
    cand == root || cand.starts_with(root)
}

/// True when `candidate` resolves equal to or beneath `root`, using both
/// `(dev, ino)` identity across existing ancestors (covers APFS case-insensitivity
/// and symlinks) and canonicalized path prefix checks.
pub fn path_within(candidate: &Path, root: &Path) -> Result<bool> {
    let root_ids = dev_ino_set(root);
    if !root_ids.is_empty() {
        let abs_cand = absolutize(candidate)?;
        let mut probe = abs_cand.as_path();
        loop {
            for id in dev_ino_set(probe) {
                if root_ids.contains(&id) {
                    return Ok(true);
                }
            }
            match probe.parent() {
                Some(parent) if parent != probe => probe = parent,
                _ => break,
            }
        }
    }

    let canon_cand = canonical_with_missing_tail(candidate)?;
    let canon_root = canonical_with_missing_tail(root)?;
    Ok(canonical_path_within(&canon_cand, &canon_root))
}

pub fn collect_protected_roots(explicit: &[String]) -> Vec<PathBuf> {
    let mut roots: Vec<PathBuf> = Vec::new();
    for r in explicit {
        if !r.trim().is_empty() {
            roots.push(PathBuf::from(r));
        }
    }
    if let Ok(home) = env::var("HOME")
        && !home.trim().is_empty()
    {
        let home_path = PathBuf::from(&home);
        roots.push(home_path.join(".claude"));
        roots.push(home_path.join(".claude.json"));
    }
    if let Ok(user_skills) = env::var("USER_CLAUDE_SKILLS") {
        let trimmed = user_skills.trim();
        if !trimmed.is_empty() && Path::new(trimmed).is_absolute() {
            roots.push(PathBuf::from(trimmed));
        }
    }
    roots
}

pub fn check_not_protected(dest: &Path, protected_roots: &[PathBuf]) -> Result<()> {
    for root in protected_roots {
        if path_within(dest, root)? {
            return Err(SyncError::new(format!(
                "Refusing to modify protected path {} (matches protected root {})",
                dest.display(),
                root.display()
            )));
        }
        if let Some(parent) = dest.parent()
            && path_within(parent, root)?
        {
            return Err(SyncError::new(format!(
                "Refusing to modify {} whose parent {} is inside protected root {}",
                dest.display(),
                parent.display(),
                root.display()
            )));
        }
        // If `dest` itself is a symlink whose target lies inside a protected root,
        // `fs::metadata(dest)` or `read_link` catches it as well.
        if let Ok(link_meta) = fs::symlink_metadata(dest)
            && link_meta.file_type().is_symlink()
            && let Ok(target) = fs::read_link(dest)
        {
            let resolved = if target.is_absolute() {
                target
            } else if let Some(parent) = dest.parent() {
                parent.join(target)
            } else {
                target
            };
            if path_within(&resolved, root)? {
                return Err(SyncError::new(format!(
                    "Refusing to follow/replace symlink {} targeting protected root {}",
                    dest.display(),
                    root.display()
                )));
            }
        }
    }
    Ok(())
}

/// Ensures `parent` (canonicalized) stays strictly within `target_root` (canonicalized),
/// preventing symlinked parent components from escaping `target_root`.
pub fn ensure_parent_within_root(dest: &Path, target_root: &Path) -> Result<()> {
    let canon_root = canonical_with_missing_tail(target_root)?;
    let parent = dest.parent().ok_or_else(|| {
        SyncError::new(format!("Destination {} has no parent directory", dest.display()))
    })?;
    let canon_parent = canonical_with_missing_tail(parent)?;
    if !canonical_path_within(&canon_parent, &canon_root) {
        return Err(SyncError::new(format!(
            "Path escape rejected: parent {} resolves to {}, outside target root {}",
            parent.display(),
            canon_parent.display(),
            canon_root.display()
        )));
    }
    Ok(())
}

/// Ensures a directory path itself (including all components created beneath `root` if provided)
/// has no symlink components escaping `root` and is not itself a symlink.
pub fn ensure_dir_no_symlink_escape(dir: &Path, root: Option<&Path>) -> Result<()> {
    if let Ok(meta) = fs::symlink_metadata(dir) {
        if meta.file_type().is_symlink() {
            return Err(SyncError::new(format!(
                "Refusing symlinked directory at {}",
                dir.display()
            )));
        }
        if !meta.file_type().is_dir() {
            return Err(SyncError::new(format!(
                "Expected directory at {}, found non-directory",
                dir.display()
            )));
        }
    }

    if let Some(r) = root {
        let canon_root = canonical_with_missing_tail(r)?;
        let canon_dir = canonical_with_missing_tail(dir)?;
        if !canonical_path_within(&canon_dir, &canon_root) {
            return Err(SyncError::new(format!(
                "Directory {} resolves to {}, escaping root {}",
                dir.display(),
                canon_dir.display(),
                canon_root.display()
            )));
        }
    }
    Ok(())
}

pub fn atomic_write_file(dest: &Path, content: &[u8], mode: u32) -> Result<()> {
    let parent = dest.parent().ok_or_else(|| {
        SyncError::new(format!("Cannot write {}: no parent directory", dest.display()))
    })?;
    fs::create_dir_all(parent)?;

    let mut tmp = NamedTempFile::new_in(parent)?;
    tmp.write_all(content)?;
    tmp.as_file().sync_all().ok();
    fs::set_permissions(tmp.path(), fs::Permissions::from_mode(mode))?;
    tmp.persist(dest)
        .map_err(|e| SyncError::new(format!("Failed to persist {}: {}", dest.display(), e.error)))?;
    Ok(())
}

pub fn ensure_mode_if_needed(path: &Path, mode: u32) -> Result<()> {
    let meta = fs::symlink_metadata(path)?;
    if (meta.mode() & 0o7777) != mode {
        fs::set_permissions(path, fs::Permissions::from_mode(mode))?;
    }
    Ok(())
}

pub fn open_readonly_nofollow_check(path: &Path) -> Result<(fs::Metadata, File)> {
    let before = fs::symlink_metadata(path)?;
    if !before.file_type().is_file() {
        return Err(SyncError::new(format!(
            "Refusing non-regular file: {}",
            path.display()
        )));
    }
    let file = OpenOptions::new().read(true).open(path)?;
    let fd_meta = file.metadata()?;
    if fd_meta.dev() != before.dev() || fd_meta.ino() != before.ino() {
        return Err(SyncError::new(format!(
            "Concurrent modification detected while opening {}",
            path.display()
        )));
    }
    Ok((before, file))
}
