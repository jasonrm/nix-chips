use crate::error::{Result, SyncError};
use sha2::{Digest, Sha256};
use std::collections::{HashSet, VecDeque};
use std::env;
use std::ffi::OsString;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Component, Path, PathBuf};
use tempfile::NamedTempFile;

pub fn validate_file_destination_shape(dest: &Path) -> Result<()> {
    let raw_bytes = dest.as_os_str().as_encoded_bytes();
    if raw_bytes.is_empty()
        || raw_bytes == b"."
        || raw_bytes == b".."
        || raw_bytes.ends_with(b"/")
        || raw_bytes.ends_with(b"\\")
        || raw_bytes.ends_with(b"/.")
        || raw_bytes.ends_with(b"\\.")
        || raw_bytes.ends_with(b"/..")
        || raw_bytes.ends_with(b"\\..")
    {
        return Err(SyncError::new(format!(
            "Invalid directory-shaped file destination: {}",
            dest.display()
        )));
    }
    match dest.components().next_back() {
        Some(Component::Normal(_)) if dest.file_name().is_some() => Ok(()),
        _ => Err(SyncError::new(format!(
            "Invalid file destination (missing file name): {}",
            dest.display()
        ))),
    }
}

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
    if Path::new(raw).is_absolute() {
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

/// Make `path` absolute while preserving `..` components so symlinks
/// preceding `..` are resolved before `..` pops them.
pub fn absolutize(path: &Path) -> Result<PathBuf> {
    let raw = if path.is_absolute() {
        path.to_path_buf()
    } else {
        env::current_dir()?.join(path)
    };
    let mut out = PathBuf::new();
    for comp in raw.components() {
        match comp {
            Component::Prefix(p) => out.push(p.as_os_str()),
            Component::RootDir => out.push(Component::RootDir.as_os_str()),
            Component::CurDir => {}
            Component::ParentDir => out.push(".."),
            Component::Normal(s) => out.push(s),
        }
    }
    Ok(out)
}

fn push_step_components(path: &Path, queue: &mut VecDeque<OsString>, front: bool) {
    let items: Vec<OsString> = path
        .components()
        .filter_map(|c| match c {
            Component::Normal(s) => Some(s.to_os_string()),
            Component::ParentDir => Some(OsString::from("..")),
            Component::CurDir | Component::RootDir | Component::Prefix(_) => None,
        })
        .collect();
    if front {
        for item in items.into_iter().rev() {
            queue.push_front(item);
        }
    } else {
        queue.extend(items);
    }
}

/// Resolve `path` left-to-right POSIX-style: existing symlinks are resolved
/// before any following `..` pops, and missing tails are appended cleanly.
pub fn canonical_with_missing_tail(path: &Path) -> Result<PathBuf> {
    resolve_posix_components(path, false)
}

pub fn reject_dangling_symlink_in_path(path: &Path) -> Result<()> {
    resolve_posix_components(path, true).map(|_| ())
}

fn resolve_posix_components(path: &Path, reject_dangling: bool) -> Result<PathBuf> {
    let abs = absolutize(path)?;
    let mut queue = VecDeque::new();
    push_step_components(&abs, &mut queue, false);
    let mut cur = if abs.has_root() {
        PathBuf::from("/")
    } else {
        PathBuf::new()
    };
    let mut hops = 0usize;
    let mut in_missing = false;
    let mut is_non_dir = false;

    while let Some(part) = queue.pop_front() {
        if part == ".." {
            if is_non_dir || in_missing {
                return Err(SyncError::new(format!(
                    "Invalid '..' traversal while resolving {}",
                    path.display()
                )));
            }
            cur.pop();
            continue;
        }
        if is_non_dir {
            return Err(SyncError::new(format!(
                "Not a directory while resolving {}",
                cur.display()
            )));
        }
        cur.push(&part);
        if in_missing {
            continue;
        }
        match fs::symlink_metadata(&cur) {
            Ok(meta) if meta.file_type().is_symlink() => {
                if reject_dangling {
                    match fs::metadata(&cur) {
                        Ok(tm) if tm.is_dir() => {}
                        Ok(_) => {
                            return Err(SyncError::new(format!(
                                "Symlink component {} points to non-directory",
                                cur.display()
                            )));
                        }
                        Err(_) => {
                            return Err(SyncError::new(format!(
                                "Refusing dangling symlink component {} in {}",
                                cur.display(),
                                path.display()
                            )));
                        }
                    }
                }
                hops += 1;
                if hops > 40 {
                    return Err(SyncError::new(format!(
                        "Too many levels of symbolic links resolving {}",
                        path.display()
                    )));
                }
                let target = fs::read_link(&cur)?;
                if target.is_absolute() {
                    cur = PathBuf::from("/");
                } else {
                    cur.pop();
                }
                push_step_components(&target, &mut queue, true);
            }
            Ok(meta) => {
                is_non_dir = !meta.file_type().is_dir();
                if let Ok(canon) = fs::canonicalize(&cur) {
                    cur = canon;
                }
            }
            Err(err) if err.kind() == io::ErrorKind::NotFound => in_missing = true,
            Err(err) => {
                return Err(SyncError::new(format!(
                    "Failed to resolve path {}: {}",
                    cur.display(),
                    err
                )));
            }
        }
    }

    Ok(cur)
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

pub fn path_within(candidate: &Path, root: &Path) -> Result<bool> {
    let canon_cand = canonical_with_missing_tail(candidate)?;
    let canon_root = canonical_with_missing_tail(root)?;
    let root_ids = dev_ino_set(root);
    if !root_ids.is_empty() {
        for id in dev_ino_set(candidate) {
            if root_ids.contains(&id) {
                return Ok(true);
            }
        }
        for anc in canon_cand.ancestors() {
            if dev_ino_set(anc).iter().any(|id| root_ids.contains(id)) {
                return Ok(true);
            }
        }
    }
    Ok(canonical_path_within(&canon_cand, &canon_root))
}

pub fn collect_protected_roots(explicit: &[String]) -> Vec<PathBuf> {
    let mut roots: Vec<PathBuf> = explicit
        .iter()
        .filter(|r| !r.trim().is_empty())
        .map(PathBuf::from)
        .collect();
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
    if protected_roots.is_empty() {
        return Ok(());
    }
    let abs_dest = absolutize(dest)?;
    for root in protected_roots {
        for anc in abs_dest.ancestors() {
            if path_within(anc, root)? {
                return Err(SyncError::new(format!(
                    "Refusing to modify protected path {} (matches protected root {})",
                    dest.display(),
                    root.display()
                )));
            }
        }
        if let Ok(link_meta) = fs::symlink_metadata(dest)
            && link_meta.file_type().is_symlink()
            && let Ok(target) = fs::read_link(dest)
        {
            let resolved = if target.is_absolute() {
                target
            } else {
                dest.parent().unwrap_or_else(|| Path::new("/")).join(target)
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
    validate_file_destination_shape(dest)?;
    let parent = dest.parent().ok_or_else(|| {
        SyncError::new(format!("Cannot write {}: no parent directory", dest.display()))
    })?;
    let canon_parent = resolve_posix_components(parent, true)?;
    fs::create_dir_all(&canon_parent)?;
    let target_name = dest.file_name().ok_or_else(|| {
        SyncError::new(format!("Cannot write {}: no file name", dest.display()))
    })?;
    let resolved_dest = canon_parent.join(target_name);

    let mut tmp = NamedTempFile::new_in(&canon_parent)?;
    tmp.write_all(content)?;
    tmp.as_file().sync_all().ok();
    fs::set_permissions(tmp.path(), fs::Permissions::from_mode(mode))?;
    tmp.persist(&resolved_dest)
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
