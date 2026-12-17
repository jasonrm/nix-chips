use crate::error::{Result, SyncError};
use crate::safety::{
    absolutize, atomic_write_file, canonical_with_missing_tail, check_not_protected,
    collect_protected_roots, ensure_mode_if_needed, ensure_parent_within_root, parse_octal_mode,
    sha256_hex, validate_relative_path,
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
    let data_dir = absolutize(Path::new(&manifest.data_dir))?;
    check_not_protected(&data_dir, &protected)?;
    fs::create_dir_all(&data_dir)?;

    let lock_path = data_dir.join(".chips-sync.lock");
    let lock_file = OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(&lock_path)?;
    lock_file.lock_exclusive()?;

    let project_base = match &manifest.project_dir {
        Some(p) if !p.is_empty() && p != "/dev/null" => absolutize(Path::new(p))?,
        _ => std::env::current_dir()?,
    };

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
    validate_relative_path(&entry.name, false)?;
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
        validate_relative_path(target, true)?;
        let target_root = if target == "." {
            base_root.to_path_buf()
        } else {
            base_root.join(target)
        };

        let dest = target_root.join(&entry.name);
        check_not_protected(&dest, protected)?;
        ensure_parent_within_root(&dest, &target_root)?;

        let rel_key = if target == "." {
            entry.name.clone()
        } else {
            format!("{}/{}", target, entry.name)
        };

        match entry.strategy {
            Strategy::Symlink => {
                let src = require_source_path(entry)?;
                sync_symlink(&src, &dest, &rel_key, data_dir, entry.backup)?;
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
                )?;
            }
            Strategy::Merge => {
                let src = require_source_path(entry)?;
                let src_bytes = fs::read(&src).map_err(|e| {
                    SyncError::new(format!("Failed to read source {}: {}", src.display(), e))
                })?;
                let existing_bytes = read_existing_for_merge(&dest)?;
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
                let existing_bytes = read_existing_for_merge(&dest)?;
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
                )?;
            }
            Strategy::DirSync => {
                let src = require_source_path(entry)?;
                sync_directory(
                    &src,
                    &dest,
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

fn read_existing_for_merge(dest: &Path) -> Result<Option<Vec<u8>>> {
    match fs::symlink_metadata(dest) {
        Ok(meta) => {
            if meta.file_type().is_dir() {
                return Err(SyncError::new(format!(
                    "Destination {} is a directory, expected file",
                    dest.display()
                )));
            }
            match fs::read(dest) {
                Ok(bytes) => Ok(Some(bytes)),
                Err(err) if meta.file_type().is_symlink() => {
                    let _ = err;
                    Ok(None)
                }
                Err(err) => Err(err.into()),
            }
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
            data_dir
                .join("backups")
                .join(format!("{}.{}.bak", sanitized, hash8))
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

    atomic_write_file(&backup_path, &existing, 0o600)?;
    Ok(())
}

fn sync_symlink(
    src: &Path,
    dest: &Path,
    rel_key: &str,
    data_dir: &Path,
    backup: BackupPolicy,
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
            maybe_backup_regular_file(dest, rel_key, data_dir, backup)?;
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
                maybe_backup_regular_file(dest, rel_key, data_dir, backup)?;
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
    prefix: &Path,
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
        let child_path = entry.path();
        let rel = prefix.join(&name);
        let target_meta = fs::metadata(&child_path)?;
        if target_meta.is_dir() {
            collect_source_tree(root, &child_path, &rel, visited, out)?;
        } else if target_meta.is_file() {
            let bytes = fs::read(&child_path)?;
            let mode = if (target_meta.mode() & 0o111) != 0 {
                0o755
            } else {
                0o644
            };
            let rel_str = rel.to_string_lossy().replace('\\', "/");
            out.insert(rel_str, (bytes, mode));
        }
    }

    visited.pop();
    Ok(())
}

fn sync_directory(
    src: &Path,
    dest: &Path,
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
    ensure_parent_within_root(dest, target_root)?;

    // If `dest` was previously a symlink (e.g. legacy store symlink), remove it and
    // create a real directory.
    if let Ok(meta) = fs::symlink_metadata(dest) {
        if meta.file_type().is_symlink() {
            fs::remove_file(dest)?;
        } else if !meta.file_type().is_dir() {
            return Err(SyncError::new(format!(
                "dirSync destination {} exists and is not a directory",
                dest.display()
            )));
        }
    }
    fs::create_dir_all(dest)?;

    let canon_dest = canonical_with_missing_tail(dest)?;
    let canon_root = canonical_with_missing_tail(target_root)?;
    if !canon_dest.starts_with(&canon_root) {
        return Err(SyncError::new(format!(
            "dirSync destination {} escapes target root {}",
            canon_dest.display(),
            canon_root.display()
        )));
    }

    let manifest_key = sha256_hex(canon_dest.to_string_lossy().as_bytes());
    let manifest_path = data_dir
        .join("manifests")
        .join(format!("{}.json", manifest_key));

    let prev_manifest: DirSyncManifest = if manifest_path.exists() {
        let raw = fs::read_to_string(&manifest_path)?;
        serde_json::from_str(&raw).unwrap_or_default()
    } else {
        DirSyncManifest::default()
    };

    let mut source_files = BTreeMap::new();
    let mut visited = Vec::new();
    collect_source_tree(src, src, Path::new(""), &mut visited, &mut source_files)?;

    let mut new_files = BTreeMap::new();

    for (rel_str, (bytes, src_mode)) in &source_files {
        let dest_file = dest.join(rel_str);
        check_not_protected(&dest_file, protected)?;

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
        )?;
        new_files.insert(rel_str.clone(), sha256_hex(bytes));
    }

    // Prune deleted managed files without clobbering user-modified or user-created files.
    let mut dirs_to_check: HashSet<PathBuf> = HashSet::new();
    for (old_rel, old_hash) in &prev_manifest.files {
        if new_files.contains_key(old_rel) {
            continue;
        }
        let old_path = dest.join(old_rel);
        // Walk components to ensure no symlink traversal.
        let mut cur = dest.to_path_buf();
        let mut safe = true;
        if let Some(parent_rel) = Path::new(old_rel).parent() {
            for comp in parent_rel.components() {
                cur.push(comp);
                match fs::symlink_metadata(&cur) {
                    Ok(m) if !m.file_type().is_symlink() && m.file_type().is_dir() => {}
                    _ => {
                        safe = false;
                        break;
                    }
                }
            }
        }
        if !safe {
            continue;
        }

        if let Ok(meta) = fs::symlink_metadata(&old_path)
            && meta.file_type().is_file()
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
