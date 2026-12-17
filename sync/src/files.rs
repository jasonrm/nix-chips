use crate::error::{Result, SyncError};
use crate::safety::{
    atomic_write_file, canonical_with_missing_tail, check_not_protected, collect_protected_roots,
    ensure_dir_no_symlink_escape, ensure_mode_if_needed, ensure_parent_within_root,
    parse_octal_mode, reject_dangling_symlink_in_path, sha256_hex, validate_file_destination_shape,
    validate_relative_path,
};
use crate::shims::atomic_symlink;
use fs2::FileExt;
use serde::{Deserialize, Serialize};
use similar::TextDiff;
use std::collections::{BTreeMap, HashSet};
use std::fs::{self, OpenOptions};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::Command;

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FilesManifest {
    pub project_dir: Option<String>,
    pub data_dir: String,
    #[serde(default)]
    pub protected_roots: Vec<String>,
    pub entries: Vec<FileEntry>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FileEntry {
    pub name: String,
    #[serde(default = "default_base")]
    pub base: BaseRoot,
    #[serde(default = "default_targets")]
    pub targets: Vec<String>,
    pub strategy: Strategy,
    #[serde(default = "default_format")]
    pub format: Format,
    pub source_path: Option<String>,
    pub patch: Option<serde_json::Value>,
    pub mode: Option<String>,
    #[serde(default = "default_backup")]
    pub backup: BackupPolicy,
    #[serde(default)]
    pub git_ignore: bool,
    #[serde(default = "default_on_error")]
    pub on_error: OnError,
}

fn default_base() -> BaseRoot {
    BaseRoot::Project
}
fn default_targets() -> Vec<String> {
    vec![".".to_string()]
}
fn default_format() -> Format {
    Format::Raw
}
fn default_backup() -> BackupPolicy {
    BackupPolicy::DataDir
}
fn default_on_error() -> OnError {
    OnError::Fail
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum BaseRoot {
    Project,
    Data,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Strategy {
    Symlink,
    Copy,
    Merge,
    JsonPatch,
    DirSync,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Format {
    Raw,
    Json,
    Jsonc,
    Toml,
    Yaml,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum BackupPolicy {
    DataDir,
    Sibling,
    None,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum OnError {
    Fail,
    Warn,
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct DirSyncManifest {
    dest: String,
    files: BTreeMap<String, String>,
}

pub fn run(manifest_path: &Path, extra_protected_roots: &[String]) -> Result<()> {
    let raw = fs::read_to_string(manifest_path).map_err(|e| {
        SyncError::new(format!(
            "Failed to read files manifest {}: {}",
            manifest_path.display(),
            e
        ))
    })?;
    let mut manifest: FilesManifest = serde_json::from_str(&raw)?;
    manifest
        .protected_roots
        .extend(extra_protected_roots.iter().cloned());
    run_manifest(&manifest)
}

pub fn run_manifest(manifest: &FilesManifest) -> Result<()> {
    let protected = collect_protected_roots(&manifest.protected_roots);
    let raw_data_dir = Path::new(&manifest.data_dir);
    reject_dangling_symlink_in_path(raw_data_dir)?;
    check_not_protected(raw_data_dir, &protected)?;
    let data_dir = canonical_with_missing_tail(raw_data_dir)?;
    check_not_protected(&data_dir, &protected)?;

    let project_base = match &manifest.project_dir {
        Some(p) if !p.is_empty() && p != "/dev/null" => {
            let raw_proj = Path::new(p);
            reject_dangling_symlink_in_path(raw_proj)?;
            check_not_protected(raw_proj, &protected)?;
            let proj = canonical_with_missing_tail(raw_proj)?;
            match fs::metadata(&proj) {
                Ok(meta) if meta.is_dir() => {}
                Ok(_) => {
                    return Err(SyncError::new(format!(
                        "projectDir {} exists and is not a directory",
                        proj.display()
                    )));
                }
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(e.into()),
            }
            check_not_protected(&proj, &protected)?;
            proj
        }
        _ => canonical_with_missing_tail(&std::env::current_dir()?)?,
    };

    fs::create_dir_all(&data_dir)?;

    let lock_path = data_dir.join(".chips-sync.lock");
    let lock_file = OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(&lock_path)?;
    lock_file.lock_exclusive()?;

    let mut failures: Vec<String> = Vec::new();
    for entry in &manifest.entries {
        if let Err(err) = process_entry(entry, &project_base, &data_dir, &protected) {
            match entry.on_error {
                OnError::Warn => {
                    eprintln!("Warning: chips-sync files ({}): {}", entry.name, err);
                }
                OnError::Fail => {
                    failures.push(format!("{}: {}", entry.name, err));
                }
            }
        }
    }

    let _ = lock_file.unlock();

    if !failures.is_empty() {
        return Err(SyncError::new(failures.join("\n")));
    }
    Ok(())
}

fn process_entry(
    entry: &FileEntry,
    project_base: &Path,
    data_dir: &Path,
    protected: &[PathBuf],
) -> Result<()> {
    if entry.name.contains('\\') {
        return Err(SyncError::new(format!(
            "Invalid relative path (contains backslash): {:?}",
            entry.name
        )));
    }
    validate_relative_path(&entry.name, false)?;
    validate_file_destination_shape(Path::new(&entry.name))?;
    if entry.targets.is_empty() {
        return Err(SyncError::new("targets cannot be empty"));
    }

    let mode_override = match &entry.mode {
        Some(m) => Some(parse_octal_mode(m)?),
        None => None,
    };

    let base_root = match entry.base {
        BaseRoot::Project => project_base,
        BaseRoot::Data => data_dir,
    };

    for target in &entry.targets {
        if target.contains('\\') {
            return Err(SyncError::new(format!(
                "Invalid target path (contains backslash): {:?}",
                target
            )));
        }
        validate_relative_path(target, true)?;
        let target_root = validate_target_root(base_root, target, protected)?;

        let raw_dest = target_root.join(&entry.name);
        if entry.strategy != Strategy::DirSync {
            validate_file_destination_shape(&raw_dest)?;
        }
        check_not_protected(&raw_dest, protected)?;
        ensure_parent_within_root(&raw_dest, base_root)?;
        ensure_parent_within_root(&raw_dest, &target_root)?;

        let raw_parent = raw_dest.parent().ok_or_else(|| {
            SyncError::new(format!(
                "Destination {} has no parent directory",
                raw_dest.display()
            ))
        })?;
        let leaf = raw_dest.file_name().ok_or_else(|| {
            SyncError::new(format!(
                "Destination {} has no file name",
                raw_dest.display()
            ))
        })?;
        reject_dangling_symlink_in_path(raw_parent)?;
        let resolved_parent = canonical_with_missing_tail(raw_parent)?;
        let dest = resolved_parent.join(leaf);
        if entry.strategy != Strategy::DirSync {
            validate_file_destination_shape(&dest)?;
        }
        check_not_protected(&dest, protected)?;

        let rel_key = if target == "." {
            entry.name.clone()
        } else {
            format!("{}/{}", target, entry.name)
        };

        match entry.strategy {
            Strategy::Symlink => {
                let src = require_source_path(entry)?;
                sync_symlink(&src, &dest, &rel_key, data_dir, entry.backup, protected)?;
            }
            Strategy::Copy => {
                let src = require_source_path(entry)?;
                let src_bytes = fs::read(&src).map_err(|e| {
                    SyncError::new(format!("Failed to read source {}: {}", src.display(), e))
                })?;
                let default_mode = default_mode_from_source(&src);
                let target_mode = mode_override.unwrap_or(default_mode);
                write_regular_managed(
                    &dest,
                    &src_bytes,
                    target_mode,
                    mode_override.is_some(),
                    &rel_key,
                    data_dir,
                    entry.backup,
                    true,
                    protected,
                )?;
            }
            Strategy::Merge => {
                let src = require_source_path(entry)?;
                let src_bytes = fs::read(&src).map_err(|e| {
                    SyncError::new(format!("Failed to read source {}: {}", src.display(), e))
                })?;
                let existing_bytes = read_existing_for_merge(&dest, base_root, protected)?;
                let merged = merge_content(entry.format, existing_bytes.as_deref(), &src_bytes)?;
                let target_mode = mode_override.unwrap_or(0o644);
                write_regular_managed(
                    &dest,
                    &merged,
                    target_mode,
                    mode_override.is_some(),
                    &rel_key,
                    data_dir,
                    entry.backup,
                    true,
                    protected,
                )?;
            }
            Strategy::JsonPatch => {
                let patch = entry
                    .patch
                    .as_ref()
                    .ok_or_else(|| SyncError::new("jsonPatch strategy requires 'patch'"))?;
                if !matches!(entry.format, Format::Raw | Format::Json | Format::Jsonc) {
                    return Err(SyncError::new(
                        "jsonPatch strategy only supports raw/json/jsonc format",
                    ));
                }
                let existing_bytes = read_existing_for_merge(&dest, base_root, protected)?;
                let patched = apply_json_patch(existing_bytes.as_deref(), patch)?;
                let target_mode = mode_override.unwrap_or(0o644);
                write_regular_managed(
                    &dest,
                    &patched,
                    target_mode,
                    mode_override.is_some(),
                    &rel_key,
                    data_dir,
                    entry.backup,
                    false,
                    protected,
                )?;
            }
            Strategy::DirSync => {
                let src = require_source_path(entry)?;
                sync_directory(
                    &src,
                    &dest,
                    base_root,
                    &target_root,
                    data_dir,
                    mode_override,
                    entry.backup,
                    protected,
                )?;
            }
        }

        if entry.git_ignore {
            ensure_git_exclude(&target_root, &entry.name)?;
        }
    }

    Ok(())
}

fn require_source_path(entry: &FileEntry) -> Result<PathBuf> {
    let raw = entry
        .source_path
        .as_deref()
        .ok_or_else(|| SyncError::new("Missing sourcePath"))?;
    Ok(PathBuf::from(raw))
}

fn default_mode_from_source(src: &Path) -> u32 {
    if let Ok(meta) = fs::metadata(src)
        && (meta.mode() & 0o111) != 0
    {
        return 0o755;
    }
    0o644
}

fn validate_target_root(
    base_root: &Path,
    target: &str,
    protected: &[PathBuf],
) -> Result<PathBuf> {
    if target == "." {
        check_not_protected(base_root, protected)?;
        return Ok(base_root.to_path_buf());
    }

    let canon_base = canonical_with_missing_tail(base_root)?;
    let mut cur = base_root.to_path_buf();
    for comp in target.split('/') {
        cur.push(comp);
        if let Ok(meta) = fs::symlink_metadata(&cur)
            && meta.file_type().is_symlink()
        {
            let canon_resolved = match fs::canonicalize(&cur) {
                Ok(c) => c,
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                    let target_path = fs::read_link(&cur)?;
                    let resolved = if target_path.is_absolute() {
                        target_path
                    } else {
                        cur.parent().unwrap_or(base_root).join(target_path)
                    };
                    canonical_with_missing_tail(&resolved)?
                }
                Err(err) => {
                    return Err(SyncError::new(format!(
                        "Failed to resolve symlinked target component {}: {}",
                        cur.display(),
                        err
                    )));
                }
            };
            if !canon_resolved.starts_with(&canon_base) {
                return Err(SyncError::new(format!(
                    "Target escape rejected: symlinked component {} resolves to {}, outside base root {}",
                    cur.display(),
                    canon_resolved.display(),
                    canon_base.display()
                )));
            }
        }
    }

    let target_root = base_root.join(target);
    check_not_protected(&target_root, protected)?;
    let canon_target = canonical_with_missing_tail(&target_root)?;
    if !canon_target.starts_with(&canon_base) {
        return Err(SyncError::new(format!(
            "Target escape rejected: target {} resolves to {}, outside base root {}",
            target_root.display(),
            canon_target.display(),
            canon_base.display()
        )));
    }
    Ok(target_root)
}

fn read_existing_for_merge(
    dest: &Path,
    base_root: &Path,
    protected: &[PathBuf],
) -> Result<Option<Vec<u8>>> {
    match fs::symlink_metadata(dest) {
        Ok(meta) => {
            if meta.file_type().is_dir() {
                return Err(SyncError::new(format!(
                    "Destination {} is a directory, expected file",
                    dest.display()
                )));
            }
            if meta.file_type().is_symlink() {
                let canon_base = canonical_with_missing_tail(base_root)?;
                match fs::canonicalize(dest) {
                    Ok(canon_target) => {
                        check_not_protected(&canon_target, protected)?;
                        if !canon_target.starts_with(&canon_base) {
                            return Err(SyncError::new(format!(
                                "Symlink escape rejected: destination {} resolves to {}, outside base root {}",
                                dest.display(),
                                canon_target.display(),
                                canon_base.display()
                            )));
                        }
                        if canon_target.is_dir() {
                            return Err(SyncError::new(format!(
                                "Destination {} resolves to directory {}, expected file",
                                dest.display(),
                                canon_target.display()
                            )));
                        }
                        let bytes = fs::read(&canon_target)?;
                        return Ok(Some(bytes));
                    }
                    Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                        let link_target = fs::read_link(dest)?;
                        let resolved = if link_target.is_absolute() {
                            link_target
                        } else {
                            dest.parent().unwrap_or(base_root).join(link_target)
                        };
                        check_not_protected(&resolved, protected)?;
                        let canon_target = canonical_with_missing_tail(&resolved)?;
                        if !canon_target.starts_with(&canon_base) {
                            return Err(SyncError::new(format!(
                                "Symlink escape rejected: dangling destination {} targets {}, outside base root {}",
                                dest.display(),
                                canon_target.display(),
                                canon_base.display()
                            )));
                        }
                        return Ok(None);
                    }
                    Err(err) => {
                        return Err(SyncError::new(format!(
                            "Failed to resolve symlink destination {}: {}",
                            dest.display(),
                            err
                        )));
                    }
                }
            }
            Ok(Some(fs::read(dest)?))
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(err) => Err(err.into()),
    }
}

fn maybe_backup_regular_file(
    dest: &Path,
    rel_key: &str,
    data_dir: &Path,
    backup: BackupPolicy,
    protected: &[PathBuf],
) -> Result<()> {
    if backup == BackupPolicy::None {
        return Ok(());
    }
    let Ok(meta) = fs::symlink_metadata(dest) else {
        return Ok(());
    };
    if !meta.file_type().is_file() {
        return Ok(());
    }
    let existing = fs::read(dest)?;
    let hash8 = &sha256_hex(&existing)[..8];

    let backup_path = match backup {
        BackupPolicy::DataDir => {
            let backups_dir = data_dir.join("backups");
            check_not_protected(&backups_dir, protected)?;
            ensure_dir_no_symlink_escape(&backups_dir, Some(data_dir))?;
            let sanitized: String = rel_key
                .chars()
                .map(|c| {
                    if c.is_ascii_alphanumeric() || c == '.' || c == '-' || c == '_' {
                        c
                    } else {
                        '_'
                    }
                })
                .collect();
            backups_dir.join(format!("{}.{}.bak", sanitized, hash8))
        }
        BackupPolicy::Sibling => {
            let file_name = dest
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or("backup");
            dest.with_file_name(format!("{}.{}.bak", file_name, hash8))
        }
        BackupPolicy::None => unreachable!(),
    };

    check_not_protected(&backup_path, protected)?;
    atomic_write_file(&backup_path, &existing, 0o600)?;
    Ok(())
}

fn sync_symlink(
    src: &Path,
    dest: &Path,
    rel_key: &str,
    data_dir: &Path,
    backup: BackupPolicy,
    protected: &[PathBuf],
) -> Result<()> {
    if let Ok(meta) = fs::symlink_metadata(dest) {
        if meta.file_type().is_symlink() {
            if let Ok(cur) = fs::read_link(dest)
                && cur == src
            {
                return Ok(());
            }
        } else if meta.file_type().is_dir() {
            return Err(SyncError::new(format!(
                "Refusing to replace directory {} with symlink",
                dest.display()
            )));
        } else if meta.file_type().is_file() {
            maybe_backup_regular_file(dest, rel_key, data_dir, backup, protected)?;
        }
    }
    atomic_symlink(src, dest)
}

#[allow(clippy::too_many_arguments)]
fn write_regular_managed(
    dest: &Path,
    content: &[u8],
    mode: u32,
    explicit_mode: bool,
    rel_key: &str,
    data_dir: &Path,
    backup: BackupPolicy,
    print_diff: bool,
    protected: &[PathBuf],
) -> Result<()> {
    match fs::symlink_metadata(dest) {
        Ok(meta) => {
            if meta.file_type().is_dir() {
                return Err(SyncError::new(format!(
                    "Refusing to overwrite directory {} with file",
                    dest.display()
                )));
            }
            if meta.file_type().is_file() {
                let existing = fs::read(dest)?;
                if existing == content {
                    if explicit_mode {
                        ensure_mode_if_needed(dest, mode)?;
                    } else if (meta.mode() & 0o200) == 0 {
                        ensure_mode_if_needed(dest, meta.mode() | 0o200)?;
                    }
                    return Ok(());
                }
                if print_diff {
                    print_unified_diff(dest, &existing, content);
                }
                maybe_backup_regular_file(dest, rel_key, data_dir, backup, protected)?;
            }
            // Note: if `meta.file_type().is_symlink()`, we always replace the symlink
            // with a regular writable file even if bytes match.
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
        Err(err) => return Err(err.into()),
    }

    atomic_write_file(dest, content, mode)?;
    Ok(())
}

fn print_unified_diff(dest: &Path, old_bytes: &[u8], new_bytes: &[u8]) {
    let old_text = String::from_utf8_lossy(old_bytes);
    let new_text = String::from_utf8_lossy(new_bytes);
    let diff = TextDiff::from_lines(old_text.as_ref(), new_text.as_ref());
    println!("file changed: {}", dest.display());
    print!(
        "{}",
        diff.unified_diff()
            .header(&format!("a/{}", dest.display()), &format!("b/{}", dest.display()))
    );
}

/// Strip JSONC comments (`//`, `/* ... */`) and trailing commas outside string literals.
pub fn strip_jsonc(input: &str) -> Result<String> {
    let bytes = input.as_bytes();
    let mut no_comments = Vec::with_capacity(bytes.len());
    let mut i = 0;
    let mut in_string = false;

    while i < bytes.len() {
        let b = bytes[i];
        if in_string {
            no_comments.push(b);
            if b == b'\\' {
                if i + 1 < bytes.len() {
                    i += 1;
                    no_comments.push(bytes[i]);
                }
            } else if b == b'"' {
                in_string = false;
            }
            i += 1;
            continue;
        }

        if b == b'"' {
            in_string = true;
            no_comments.push(b);
            i += 1;
        } else if b == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'/' {
            i += 2;
            while i < bytes.len() && bytes[i] != b'\n' && bytes[i] != b'\r' {
                i += 1;
            }
        } else if b == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'*' {
            i += 2;
            let mut closed = false;
            while i + 1 < bytes.len() {
                if bytes[i] == b'*' && bytes[i + 1] == b'/' {
                    i += 2;
                    closed = true;
                    break;
                }
                if bytes[i] == b'\n' {
                    no_comments.push(b'\n');
                }
                i += 1;
            }
            if !closed {
                return Err(SyncError::new("Unterminated /* block comment in JSONC"));
            }
        } else {
            no_comments.push(b);
            i += 1;
        }
    }

    // Second pass: strip trailing commas before `}` or `]`.
    let mut out = Vec::with_capacity(no_comments.len());
    let mut j = 0;
    in_string = false;
    while j < no_comments.len() {
        let b = no_comments[j];
        if in_string {
            out.push(b);
            if b == b'\\' {
                if j + 1 < no_comments.len() {
                    j += 1;
                    out.push(no_comments[j]);
                }
            } else if b == b'"' {
                in_string = false;
            }
            j += 1;
            continue;
        }

        if b == b'"' {
            in_string = true;
            out.push(b);
            j += 1;
        } else if b == b',' {
            let mut k = j + 1;
            while k < no_comments.len() && no_comments[k].is_ascii_whitespace() {
                k += 1;
            }
            if k < no_comments.len() && (no_comments[k] == b'}' || no_comments[k] == b']') {
                // Skip trailing comma
                j += 1;
            } else {
                out.push(b);
                j += 1;
            }
        } else {
            out.push(b);
            j += 1;
        }
    }

    String::from_utf8(out)
        .map_err(|e| SyncError::new(format!("Invalid UTF-8 in JSONC input: {}", e)))
}

pub fn parse_json_or_jsonc(bytes: &[u8], allow_jsonc: bool) -> Result<serde_json::Value> {
    let text = std::str::from_utf8(bytes)
        .map_err(|e| SyncError::new(format!("Invalid UTF-8 in JSON input: {}", e)))?;
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Ok(serde_json::Value::Object(serde_json::Map::new()));
    }
    let clean = if allow_jsonc {
        strip_jsonc(trimmed)?
    } else {
        trimmed.to_string()
    };
    serde_json::from_str(&clean)
        .map_err(|e| SyncError::new(format!("Failed to parse JSON: {}", e)))
}

pub fn merge_json_values(base: &mut serde_json::Value, overlay: &serde_json::Value) {
    match (base, overlay) {
        (serde_json::Value::Object(base_map), serde_json::Value::Object(overlay_map)) => {
            for (k, v) in overlay_map {
                match base_map.get_mut(k) {
                    Some(existing) if existing.is_object() && v.is_object() => {
                        merge_json_values(existing, v);
                    }
                    _ => {
                        base_map.insert(k.clone(), v.clone());
                    }
                }
            }
        }
        (base_slot, overlay_val) => {
            *base_slot = overlay_val.clone();
        }
    }
}

pub fn merge_toml_str(existing: Option<&str>, overlay: &str) -> Result<String> {
    let mut base_doc: toml_edit::DocumentMut = match existing {
        Some(s) if !s.trim().is_empty() => s
            .parse()
            .map_err(|e| SyncError::new(format!("Failed to parse existing TOML: {}", e)))?,
        _ => toml_edit::DocumentMut::new(),
    };
    let overlay_doc: toml_edit::DocumentMut = overlay
        .parse()
        .map_err(|e| SyncError::new(format!("Failed to parse overlay TOML: {}", e)))?;

    merge_toml_tables(base_doc.as_table_mut(), overlay_doc.as_table());
    Ok(base_doc.to_string())
}

fn merge_toml_tables(base: &mut toml_edit::Table, overlay: &toml_edit::Table) {
    for (k, src_item) in overlay.iter() {
        let mut src_key_decor = None;
        if let Some(key) = overlay.key(k) {
            src_key_decor = Some(key.leaf_decor().clone());
        }

        if let Some(dest_item) = base.get_mut(k) {
            match (dest_item, src_item) {
                (toml_edit::Item::Table(dest_tbl), toml_edit::Item::Table(src_tbl)) => {
                    merge_toml_tables(dest_tbl, src_tbl);
                }
                (
                    toml_edit::Item::Value(toml_edit::Value::InlineTable(dest_it)),
                    toml_edit::Item::Value(toml_edit::Value::InlineTable(src_it)),
                ) => {
                    merge_toml_inline_tables(dest_it, src_it);
                }
                (toml_edit::Item::Table(dest_tbl), toml_edit::Item::Value(toml_edit::Value::InlineTable(src_it))) => {
                    let src_tbl = src_it.clone().into_table();
                    merge_toml_tables(dest_tbl, &src_tbl);
                }
                (toml_edit::Item::Value(toml_edit::Value::InlineTable(dest_it)), toml_edit::Item::Table(src_tbl)) => {
                    let mut dest_tbl = std::mem::take(dest_it).into_table();
                    merge_toml_tables(&mut dest_tbl, src_tbl);
                    *base.get_mut(k).unwrap() = toml_edit::Item::Table(dest_tbl);
                }
                (toml_edit::Item::Value(dest_val), toml_edit::Item::Value(src_val)) => {
                    let decor = dest_val.decor().clone();
                    let mut replacement = src_val.clone();
                    *replacement.decor_mut() = decor;
                    *dest_val = replacement;
                }
                (dest_slot, other_src) => {
                    *dest_slot = other_src.clone();
                }
            }
        } else {
            base.insert(k, src_item.clone());
            if let (Some(mut dest_key), Some(decor)) = (base.key_mut(k), src_key_decor) {
                *dest_key.leaf_decor_mut() = decor;
            }
        }
    }
}

fn merge_toml_inline_tables(
    base: &mut toml_edit::InlineTable,
    overlay: &toml_edit::InlineTable,
) {
    for (k, src_val) in overlay.iter() {
        if let Some(dest_val) = base.get_mut(k) {
            match (dest_val, src_val) {
                (
                    toml_edit::Value::InlineTable(dest_it),
                    toml_edit::Value::InlineTable(src_it),
                ) => {
                    merge_toml_inline_tables(dest_it, src_it);
                }
                (dest_slot, other) => {
                    let decor = dest_slot.decor().clone();
                    let mut replacement = other.clone();
                    *replacement.decor_mut() = decor;
                    *dest_slot = replacement;
                }
            }
        } else {
            base.insert(k, src_val.clone());
        }
    }
}

fn merge_yaml_values(base: &mut serde_yaml_ng::Value, overlay: &serde_yaml_ng::Value) {
    match (base, overlay) {
        (
            serde_yaml_ng::Value::Mapping(base_map),
            serde_yaml_ng::Value::Mapping(overlay_map),
        ) => {
            for (k, v) in overlay_map {
                match base_map.get_mut(k) {
                    Some(existing) if existing.is_mapping() && v.is_mapping() => {
                        merge_yaml_values(existing, v);
                    }
                    _ => {
                        base_map.insert(k.clone(), v.clone());
                    }
                }
            }
        }
        (base_slot, overlay_val) => {
            *base_slot = overlay_val.clone();
        }
    }
}

pub fn merge_content(format: Format, existing: Option<&[u8]>, src: &[u8]) -> Result<Vec<u8>> {
    match format {
        Format::Raw => Ok(src.to_vec()),
        Format::Json => {
            let mut base = match existing {
                Some(b) => parse_json_or_jsonc(b, false)?,
                None => serde_json::Value::Object(serde_json::Map::new()),
            };
            let overlay = parse_json_or_jsonc(src, false)?;
            merge_json_values(&mut base, &overlay);
            let mut out = serde_json::to_string_pretty(&base)?;
            out.push('\n');
            Ok(out.into_bytes())
        }
        Format::Jsonc => {
            let mut base = match existing {
                Some(b) => parse_json_or_jsonc(b, true)?,
                None => serde_json::Value::Object(serde_json::Map::new()),
            };
            let overlay = parse_json_or_jsonc(src, true)?;
            merge_json_values(&mut base, &overlay);
            let mut out = serde_json::to_string_pretty(&base)?;
            out.push('\n');
            Ok(out.into_bytes())
        }
        Format::Toml => {
            let existing_str = match existing {
                Some(b) => Some(
                    std::str::from_utf8(b)
                        .map_err(|e| SyncError::new(format!("Invalid UTF-8 in TOML: {}", e)))?,
                ),
                None => None,
            };
            let src_str = std::str::from_utf8(src)
                .map_err(|e| SyncError::new(format!("Invalid UTF-8 in overlay TOML: {}", e)))?;
            let merged = merge_toml_str(existing_str, src_str)?;
            Ok(merged.into_bytes())
        }
        Format::Yaml => {
            let mut base = match existing {
                Some(b) => {
                    let s = std::str::from_utf8(b)
                        .map_err(|e| SyncError::new(format!("Invalid UTF-8 in YAML: {}", e)))?;
                    if s.trim().is_empty() {
                        serde_yaml_ng::Value::Mapping(serde_yaml_ng::Mapping::new())
                    } else {
                        serde_yaml_ng::from_str(s)
                            .map_err(|e| SyncError::new(format!("Failed to parse YAML: {}", e)))?
                    }
                }
                None => serde_yaml_ng::Value::Mapping(serde_yaml_ng::Mapping::new()),
            };
            let src_s = std::str::from_utf8(src)
                .map_err(|e| SyncError::new(format!("Invalid UTF-8 in overlay YAML: {}", e)))?;
            let overlay: serde_yaml_ng::Value = serde_yaml_ng::from_str(src_s)
                .map_err(|e| SyncError::new(format!("Failed to parse overlay YAML: {}", e)))?;
            merge_yaml_values(&mut base, &overlay);
            let out = serde_yaml_ng::to_string(&base)
                .map_err(|e| SyncError::new(format!("Failed to serialize YAML: {}", e)))?;
            Ok(out.into_bytes())
        }
    }
}

pub fn apply_json_patch(existing: Option<&[u8]>, patch: &serde_json::Value) -> Result<Vec<u8>> {
    let mut doc = match existing {
        Some(b) => parse_json_or_jsonc(b, true)?,
        None => serde_json::Value::Object(serde_json::Map::new()),
    };

    match patch {
        serde_json::Value::Object(_) => {
            merge_json_values(&mut doc, patch);
        }
        serde_json::Value::Array(_) => {
            let patch_ops: json_patch::Patch = serde_json::from_value(patch.clone())
                .map_err(|e| SyncError::new(format!("Invalid RFC 6902 patch: {}", e)))?;
            json_patch::patch(&mut doc, &patch_ops)
                .map_err(|e| SyncError::new(format!("Failed to apply JSON patch: {}", e)))?;
        }
        _ => {
            return Err(SyncError::new(
                "jsonPatch requires either a JSON object (deep merge) or an RFC 6902 array",
            ));
        }
    }

    let mut out = serde_json::to_string_pretty(&doc)?;
    out.push('\n');
    Ok(out.into_bytes())
}

fn collect_source_tree(
    root: &Path,
    cur: &Path,
    prefix: &str,
    visited: &mut Vec<(u64, u64)>,
    out: &mut BTreeMap<String, (Vec<u8>, u32)>,
) -> Result<()> {
    let canon = fs::canonicalize(cur)?;
    let meta = fs::metadata(&canon)?;
    let id = (meta.dev(), meta.ino());
    if visited.contains(&id) {
        return Err(SyncError::new(format!(
            "Symlink cycle detected in dirSync source at {}",
            cur.display()
        )));
    }
    visited.push(id);

    let mut entries: Vec<_> = fs::read_dir(&canon)?.collect::<std::result::Result<Vec<_>, _>>()?;
    entries.sort_by_key(|e| e.file_name());

    for entry in entries {
        let name = entry.file_name();
        let name_str = name.to_str().ok_or_else(|| {
            SyncError::new(format!(
                "dirSync source contains non-UTF-8 entry name {:?}",
                name
            ))
        })?;
        if name_str.is_empty()
            || name_str == "."
            || name_str == ".."
            || name_str.contains('/')
            || name_str.contains('\\')
            || name_str.contains('\0')
        {
            return Err(SyncError::new(format!(
                "dirSync source contains unsafe entry name {:?}",
                name_str
            )));
        }

        let child_path = entry.path();
        let rel_str = if prefix.is_empty() {
            name_str.to_string()
        } else {
            format!("{}/{}", prefix, name_str)
        };
        validate_relative_path(&rel_str, false)?;

        let target_meta = fs::metadata(&child_path)?;
        if target_meta.is_dir() {
            collect_source_tree(root, &child_path, &rel_str, visited, out)?;
        } else if target_meta.is_file() {
            let bytes = fs::read(&child_path)?;
            let mode = if (target_meta.mode() & 0o111) != 0 {
                0o755
            } else {
                0o644
            };
            out.insert(rel_str, (bytes, mode));
        }
    }

    visited.pop();
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn sync_directory(
    src: &Path,
    dest: &Path,
    base_root: &Path,
    target_root: &Path,
    data_dir: &Path,
    mode_override: Option<u32>,
    backup: BackupPolicy,
    protected: &[PathBuf],
) -> Result<()> {
    let src_meta = fs::metadata(src)
        .map_err(|e| SyncError::new(format!("dirSync source {} unreadable: {}", src.display(), e)))?;
    if !src_meta.is_dir() {
        return Err(SyncError::new(format!(
            "dirSync source {} is not a directory",
            src.display()
        )));
    }

    check_not_protected(dest, protected)?;
    ensure_parent_within_root(dest, base_root)?;
    ensure_parent_within_root(dest, target_root)?;

    let (dest_is_dir, dest_is_symlink) = match fs::symlink_metadata(dest) {
        Ok(meta) => {
            if meta.file_type().is_symlink() {
                (false, true)
            } else if meta.file_type().is_dir() {
                (true, false)
            } else {
                return Err(SyncError::new(format!(
                    "dirSync destination {} exists and is not a directory",
                    dest.display()
                )));
            }
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => (false, false),
        Err(err) => return Err(err.into()),
    };

    let dest_parent = dest.parent().ok_or_else(|| {
        SyncError::new(format!(
            "dirSync destination {} has no parent directory",
            dest.display()
        ))
    })?;
    let dest_name = dest.file_name().ok_or_else(|| {
        SyncError::new(format!(
            "dirSync destination {} has no file name",
            dest.display()
        ))
    })?;
    reject_dangling_symlink_in_path(dest_parent)?;
    if !dest_is_symlink {
        reject_dangling_symlink_in_path(dest)?;
    }
    let planned_canon_dest = if dest_is_dir && !dest_is_symlink {
        canonical_with_missing_tail(dest)?
    } else {
        canonical_with_missing_tail(dest_parent)?.join(dest_name)
    };
    let canon_base = canonical_with_missing_tail(base_root)?;
    let canon_root = canonical_with_missing_tail(target_root)?;
    if !planned_canon_dest.starts_with(&canon_base) || !planned_canon_dest.starts_with(&canon_root)
    {
        return Err(SyncError::new(format!(
            "dirSync destination {} escapes root {}",
            planned_canon_dest.display(),
            canon_base.display()
        )));
    }

    let manifest_dir = data_dir.join("manifests");
    reject_dangling_symlink_in_path(&manifest_dir)?;
    check_not_protected(&manifest_dir, protected)?;
    ensure_dir_no_symlink_escape(&manifest_dir, Some(data_dir))?;
    let canon_data_dir = canonical_with_missing_tail(data_dir)?;
    let canon_manifest_dir = canonical_with_missing_tail(&manifest_dir)?;
    if !canon_manifest_dir.starts_with(&canon_data_dir) {
        return Err(SyncError::new(format!(
            "dirSync manifest directory {} escapes dataDir {}",
            canon_manifest_dir.display(),
            canon_data_dir.display()
        )));
    }

    let manifest_key = sha256_hex(planned_canon_dest.to_string_lossy().as_bytes());
    let manifest_path = manifest_dir.join(format!("{}.json", manifest_key));
    check_not_protected(&manifest_path, protected)?;
    ensure_parent_within_root(&manifest_path, data_dir)?;

    let canon_protected: Vec<PathBuf> = protected
        .iter()
        .map(|p| canonical_with_missing_tail(p))
        .collect::<Result<Vec<_>>>()?;
    if dest_is_symlink {
        for prot in &canon_protected {
            if planned_canon_dest == *prot
                || planned_canon_dest.starts_with(prot)
                || prot.starts_with(&planned_canon_dest)
            {
                return Err(SyncError::new(format!(
                    "Refusing to modify protected path {} (matches protected root {})",
                    planned_canon_dest.display(),
                    prot.display()
                )));
            }
        }
    }

    // Collect and validate source tree BEFORE mutating `dest` (including unlinking any symlink).
    let mut source_files = BTreeMap::new();
    let mut visited = Vec::new();
    collect_source_tree(src, src, "", &mut visited, &mut source_files)?;

    for rel_str in source_files.keys() {
        if rel_str.contains('\\') {
            return Err(SyncError::new(format!(
                "dirSync source path contains disallowed backslash: {:?}",
                rel_str
            )));
        }
        validate_relative_path(rel_str, false)?;
        let planned_file = planned_canon_dest.join(rel_str);
        if dest_is_symlink {
            for prot in &canon_protected {
                if planned_file == *prot || planned_file.starts_with(prot) || prot.starts_with(&planned_file) {
                    return Err(SyncError::new(format!(
                        "Refusing to modify protected path {} (matches protected root {})",
                        planned_file.display(),
                        prot.display()
                    )));
                }
            }
        } else {
            check_not_protected(&planned_file, protected)?;
            ensure_parent_within_root(&planned_file, &planned_canon_dest)?;
            ensure_parent_within_root(&planned_file, base_root)?;
        }
    }

    let prev_manifest: DirSyncManifest = if let Ok(meta) = fs::symlink_metadata(&manifest_path) {
        if meta.file_type().is_symlink() || !meta.file_type().is_file() {
            return Err(SyncError::new(format!(
                "Refusing non-regular dirSync manifest at {}",
                manifest_path.display()
            )));
        }
        let raw = fs::read_to_string(&manifest_path)?;
        let parsed: DirSyncManifest = serde_json::from_str(&raw).map_err(|e| {
            SyncError::new(format!(
                "Corrupted dirSync manifest {}: {}",
                manifest_path.display(),
                e
            ))
        })?;
        let manifest_dest_path = Path::new(&parsed.dest);
        let manifest_dest = if dest_is_symlink
            && (manifest_dest_path == dest || manifest_dest_path == planned_canon_dest)
        {
            planned_canon_dest.clone()
        } else {
            canonical_with_missing_tail(manifest_dest_path)?
        };
        if parsed.dest.trim().is_empty() || manifest_dest != planned_canon_dest {
            return Err(SyncError::new(format!(
                "dirSync manifest {} dest mismatch: expected {}, got {}",
                manifest_path.display(),
                planned_canon_dest.display(),
                parsed.dest
            )));
        }
        for old_rel in parsed.files.keys() {
            if old_rel.contains('\\') {
                return Err(SyncError::new(format!(
                    "dirSync manifest path contains disallowed backslash: {:?}",
                    old_rel
                )));
            }
            validate_relative_path(old_rel, false)?;
        }
        parsed
    } else {
        DirSyncManifest::default()
    };

    // Only replace legacy destination symlink / create directory after all validations pass.
    if let Ok(meta) = fs::symlink_metadata(dest)
        && meta.file_type().is_symlink()
    {
        fs::remove_file(dest)?;
    }
    fs::create_dir_all(&planned_canon_dest)?;

    let canon_dest = canonical_with_missing_tail(dest)?;
    if canon_dest != planned_canon_dest
        || !canon_dest.starts_with(&canon_base)
        || !canon_dest.starts_with(&canon_root)
    {
        return Err(SyncError::new(format!(
            "dirSync destination {} escapes root {}",
            canon_dest.display(),
            canon_base.display()
        )));
    }

    let mut new_files = BTreeMap::new();

    for (rel_str, (bytes, src_mode)) in &source_files {
        let dest_file = dest.join(rel_str);
        check_not_protected(&dest_file, protected)?;
        ensure_parent_within_root(&dest_file, &canon_dest)?;
        ensure_parent_within_root(&dest_file, base_root)?;

        // Ensure no existing directory component between `dest` and `dest_file` is a symlink.
        let mut cur = dest.to_path_buf();
        let rel_path = Path::new(rel_str);
        if let Some(parent_rel) = rel_path.parent() {
            for comp in parent_rel.components() {
                cur.push(comp);
                if let Ok(m) = fs::symlink_metadata(&cur) {
                    if m.file_type().is_symlink() {
                        return Err(SyncError::new(format!(
                            "Refusing symlinked directory component {} inside dirSync destination",
                            cur.display()
                        )));
                    }
                    if !m.file_type().is_dir() {
                        return Err(SyncError::new(format!(
                            "Expected directory at {} inside dirSync destination",
                            cur.display()
                        )));
                    }
                } else {
                    fs::create_dir(&cur)?;
                }
            }
        }

        let target_mode = mode_override.unwrap_or(*src_mode);
        write_regular_managed(
            &dest_file,
            bytes,
            target_mode,
            mode_override.is_some(),
            rel_str,
            data_dir,
            backup,
            false,
            protected,
        )?;
        new_files.insert(rel_str.clone(), sha256_hex(bytes));
    }

    // Prune deleted managed files without clobbering user-modified or user-created files.
    let mut dirs_to_check: HashSet<PathBuf> = HashSet::new();
    for (old_rel, old_hash) in &prev_manifest.files {
        if new_files.contains_key(old_rel) {
            continue;
        }
        if !can_prune_obsolete_file(dest, &canon_dest, base_root, old_rel, protected)? {
            continue;
        }
        let old_path = dest.join(old_rel);
        if let Ok(meta) = fs::symlink_metadata(&old_path)
            && meta.file_type().is_file()
            && !meta.file_type().is_symlink()
            && canonical_with_missing_tail(&old_path)?.starts_with(&canon_dest)
            && let Ok(existing) = fs::read(&old_path)
            && sha256_hex(&existing) == *old_hash
        {
            let _ = fs::remove_file(&old_path);
            if let Some(parent) = old_path.parent() {
                dirs_to_check.insert(parent.to_path_buf());
            }
        }
    }

    // Clean up empty directories created by pruned files (never remove `dest` itself).
    let mut sorted_dirs: Vec<PathBuf> = dirs_to_check.into_iter().collect();
    sorted_dirs.sort_by_key(|p| std::cmp::Reverse(p.components().count()));
    for mut dir in sorted_dirs {
        while dir != dest && dir.starts_with(dest) {
            if fs::read_dir(&dir)
                .map(|mut rd| rd.next().is_none())
                .unwrap_or(false)
            {
                if fs::remove_dir(&dir).is_err() {
                    break;
                }
                match dir.parent() {
                    Some(p) => dir = p.to_path_buf(),
                    None => break,
                }
            } else {
                break;
            }
        }
    }

    let updated = DirSyncManifest {
        dest: canon_dest.to_string_lossy().to_string(),
        files: new_files,
    };
    let serialized = serde_json::to_string_pretty(&updated)? + "\n";
    atomic_write_file(&manifest_path, serialized.as_bytes(), 0o644)?;
    Ok(())
}

fn can_prune_obsolete_file(
    dest: &Path,
    canon_dest: &Path,
    base_root: &Path,
    old_rel: &str,
    protected: &[PathBuf],
) -> Result<bool> {
    if old_rel.contains('\\') {
        return Err(SyncError::new(format!(
            "dirSync manifest path contains disallowed backslash: {:?}",
            old_rel
        )));
    }
    validate_relative_path(old_rel, false)?;

    let mut cur = dest.to_path_buf();
    if let Some(parent_rel) = Path::new(old_rel).parent() {
        for comp in parent_rel.components() {
            cur.push(comp);
            match fs::symlink_metadata(&cur) {
                Ok(m) if m.file_type().is_symlink() => {
                    check_not_protected(&cur, protected)?;
                    return Err(SyncError::new(format!(
                        "Refusing symlinked directory component {} during dirSync prune",
                        cur.display()
                    )));
                }
                Ok(m) => {
                    check_not_protected(&cur, protected)?;
                    if !m.file_type().is_dir() {
                        return Ok(false);
                    }
                }
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(false),
                Err(err) => return Err(err.into()),
            }
        }
    }

    let old_path = dest.join(old_rel);
    check_not_protected(&old_path, protected)?;
    ensure_parent_within_root(&old_path, canon_dest)?;
    ensure_parent_within_root(&old_path, base_root)?;
    Ok(true)
}

fn ensure_git_exclude(target_root: &Path, entry_name: &str) -> Result<()> {
    if !target_root.exists() {
        return Ok(());
    }
    let output = Command::new("git")
        .arg("-C")
        .arg(target_root)
        .args(["rev-parse", "--git-path", "info/exclude"])
        .output();

    let Ok(out) = output else {
        return Ok(());
    };
    if !out.status.success() {
        return Ok(());
    }

    let rel_or_abs = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if rel_or_abs.is_empty() {
        return Ok(());
    }
    let exclude_path = if Path::new(&rel_or_abs).is_absolute() {
        PathBuf::from(&rel_or_abs)
    } else {
        target_root.join(&rel_or_abs)
    };

    let prefix_out = Command::new("git")
        .arg("-C")
        .arg(target_root)
        .args(["rev-parse", "--show-prefix"])
        .output();
    let repo_prefix = prefix_out
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .unwrap_or_default();

    let norm_name = entry_name.trim_start_matches("./");
    let anchored = if repo_prefix.is_empty() {
        format!("/{}", norm_name)
    } else {
        format!("/{}{}", repo_prefix, norm_name)
    };

    let existing = if exclude_path.exists() {
        fs::read_to_string(&exclude_path)?
    } else {
        String::new()
    };

    let already_present = existing
        .lines()
        .any(|line| line.trim() == anchored || line.trim() == norm_name);
    if already_present {
        return Ok(());
    }

    let mut updated = existing;
    if !updated.is_empty() && !updated.ends_with('\n') {
        updated.push('\n');
    }
    updated.push_str(&anchored);
    updated.push('\n');
    atomic_write_file(&exclude_path, updated.as_bytes(), 0o644)?;
    Ok(())
}
