use crate::error::{Result, SyncError};
use crate::safety::{
    atomic_write_file, canonical_with_missing_tail, ensure_mode_if_needed, parse_octal_mode,
    reject_dangling_symlink_in_path, validate_file_destination_shape,
};
use serde::Deserialize;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EnvComposeManifest {
    pub projections: Vec<ProjectionEntry>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProjectionEntry {
    pub dest: String,
    #[serde(default = "default_env_mode")]
    pub mode: String,
    pub base_path: Option<String>,
    pub bindings: BTreeMap<String, BindingEntry>,
}

fn default_env_mode() -> String {
    "0600".to_string()
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BindingEntry {
    pub source: String,
    pub key: String,
    #[serde(default)]
    pub optional: bool,
    #[serde(default)]
    pub label: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EnvCheckManifest {
    pub collections: Vec<CollectionCheckEntry>,
    #[serde(default)]
    pub env_files: Vec<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CollectionCheckEntry {
    pub name: String,
    pub path: String,
    pub source: String,
    #[serde(default)]
    pub exported: bool,
    #[serde(default)]
    pub required_keys: Vec<String>,
    #[serde(default)]
    pub optional_key_groups: Vec<Vec<String>>,
}

#[derive(Debug, Default)]
pub struct CheckDiagnostics {
    pub errors: Vec<String>,
    pub warnings: Vec<String>,
}

pub fn is_valid_env_name(s: &str) -> bool {
    let mut chars = s.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    if !(first.is_ascii_alphabetic() || first == '_') {
        return false;
    }
    chars.all(|c| c.is_ascii_alphanumeric() || c == '_')
}

pub fn parse_env_assignment(line: &str) -> Option<(&str, &str)> {
    let mut rest = line.trim_start_matches([' ', '\t']);
    if let Some(after_export) = rest.strip_prefix("export")
        && (after_export.starts_with(' ') || after_export.starts_with('\t'))
    {
        rest = after_export.trim_start_matches([' ', '\t']);
    }
    let eq_idx = rest.find('=')?;
    let key = rest[..eq_idx].trim_end_matches([' ', '\t']);
    if !is_valid_env_name(key) {
        return None;
    }
    let rhs = &rest[eq_idx + 1..];
    Some((key, rhs))
}

pub fn split_env_lines(text: &str) -> Vec<&str> {
    let mut lines = Vec::new();
    let mut start = 0;
    let bytes = text.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'\r' {
            lines.push(&text[start..i]);
            if i + 1 < bytes.len() && bytes[i + 1] == b'\n' {
                i += 2;
            } else {
                i += 1;
            }
            start = i;
        } else if bytes[i] == b'\n' {
            lines.push(&text[start..i]);
            i += 1;
            start = i;
        } else {
            i += 1;
        }
    }
    lines.push(&text[start..]);
    lines
}

pub fn complete_quoted_value(value: &str) -> bool {
    let mut quote: Option<char> = None;
    let mut chars = value.chars();
    while let Some(c) = chars.next() {
        if c == '\\' && quote != Some('\'') {
            if chars.next().is_none() {
                return false;
            }
            continue;
        }
        if let Some(q) = quote {
            if c == q {
                quote = None;
            }
        } else if c == '#' {
            break;
        } else if c == '\'' || c == '"' {
            quote = Some(c);
        }
    }
    quote.is_none()
}

fn read_utf8_env(path: &Path) -> Result<String> {
    let bytes = fs::read(path)
        .map_err(|_| SyncError::new(format!("Cannot read env input: {}", path.display())))?;
    let text = String::from_utf8(bytes)
        .map_err(|_| SyncError::new(format!("Invalid UTF-8 in env input: {}", path.display())))?;
    Ok(text.strip_prefix('\u{feff}').unwrap_or(&text).to_string())
}

pub fn run_compose(manifest_path: &Path) -> Result<()> {
    let raw = fs::read_to_string(manifest_path).map_err(|e| {
        SyncError::new(format!(
            "Failed to read env-compose manifest {}: {}",
            manifest_path.display(),
            e
        ))
    })?;
    let manifest: EnvComposeManifest = serde_json::from_str(&raw)?;
    compose_manifest(&manifest)
}

pub fn compose_manifest(manifest: &EnvComposeManifest) -> Result<()> {
    let mut canon_dests: HashSet<PathBuf> = HashSet::new();
    let mut canon_inputs: HashSet<PathBuf> = HashSet::new();
    let mut dest_dev_inos: HashSet<(u64, u64)> = HashSet::new();
    let mut input_dev_inos: HashSet<(u64, u64)> = HashSet::new();

    for proj in &manifest.projections {
        let raw_dest = Path::new(&proj.dest);
        validate_file_destination_shape(raw_dest)?;
        if let Some(parent) = raw_dest.parent()
            && !parent.as_os_str().is_empty()
        {
            reject_dangling_symlink_in_path(parent)?;
        }
        if let Ok(meta) = fs::symlink_metadata(raw_dest)
            && meta.file_type().is_symlink()
        {
            return Err(SyncError::new(format!(
                "Refusing symlink destination: {}",
                raw_dest.display()
            )));
        }
        let cd = canonical_with_missing_tail(raw_dest)?;
        if !canon_dests.insert(cd.clone()) {
            return Err(SyncError::new(
                "Projection destinations must be unique and must not overwrite inputs",
            ));
        }
        if let Ok(meta) = fs::symlink_metadata(&cd) {
            if !meta.file_type().is_file() {
                return Err(SyncError::new(format!(
                    "Refusing non-regular destination: {}",
                    raw_dest.display()
                )));
            }
            if !dest_dev_inos.insert((meta.dev(), meta.ino())) {
                return Err(SyncError::new(
                    "Projection destinations must be unique and must not overwrite inputs",
                ));
            }
        }

        if let Some(base) = &proj.base_path {
            let base_cd = canonical_with_missing_tail(Path::new(base))?;
            if let Ok(meta) = fs::metadata(&base_cd) {
                input_dev_inos.insert((meta.dev(), meta.ino()));
            }
            canon_inputs.insert(base_cd);
        }
        for binding in proj.bindings.values() {
            let src_cd = canonical_with_missing_tail(Path::new(&binding.source))?;
            if let Ok(meta) = fs::metadata(&src_cd) {
                input_dev_inos.insert((meta.dev(), meta.ino()));
            }
            canon_inputs.insert(src_cd);
        }
    }

    if canon_dests.iter().any(|d| canon_inputs.contains(d))
        || dest_dev_inos.iter().any(|id| input_dev_inos.contains(id))
    {
        return Err(SyncError::new(
            "Projection destinations must be unique and must not overwrite inputs",
        ));
    }

    // Track missing required (optional=false) bindings per source without leaking values.
    let mut missing: BTreeMap<String, (usize, BTreeSet<String>, Option<String>)> = BTreeMap::new();
    let mut rendered: Vec<(String, u32, Vec<u8>)> = Vec::with_capacity(manifest.projections.len());
    let mut source_cache: HashMap<String, Vec<String>> = HashMap::new();

    for proj in &manifest.projections {
        let mode = parse_octal_mode(&proj.mode)?;
        let base = match &proj.base_path {
            Some(p) => read_utf8_env(Path::new(p))?,
            None => String::new(),
        };

        let base_keys: HashSet<String> = split_env_lines(&base)
            .into_iter()
            .filter_map(|line| parse_env_assignment(line).map(|(k, _)| k.to_string()))
            .collect();

        let mut lines = String::new();
        for (target, binding) in &proj.bindings {
            if !is_valid_env_name(target) || !is_valid_env_name(&binding.key) {
                return Err(SyncError::new("Invalid env binding name"));
            }
            if base_keys.contains(target) {
                return Err(SyncError::new(format!(
                    "Base env also assigns projected key: {}",
                    target
                )));
            }

            if !source_cache.contains_key(&binding.source) {
                let text = read_utf8_env(Path::new(&binding.source))?;
                let split: Vec<String> = split_env_lines(&text)
                    .into_iter()
                    .map(|s| s.to_string())
                    .collect();
                source_cache.insert(binding.source.clone(), split);
            }

            let src_lines = source_cache.get(&binding.source).unwrap();
            let matches: Vec<&str> = src_lines
                .iter()
                .filter_map(|line| {
                    parse_env_assignment(line).and_then(|(k, rhs)| {
                        if k == binding.key {
                            Some(rhs)
                        } else {
                            None
                        }
                    })
                })
                .collect();

            if matches.is_empty() {
                if !binding.optional {
                    let entry = missing.entry(binding.source.clone()).or_insert_with(|| {
                        (0, BTreeSet::new(), binding.label.clone())
                    });
                    entry.0 += 1;
                    entry.1.insert(proj.dest.clone());
                }
                continue;
            }
            if matches.len() > 1 {
                return Err(SyncError::new(format!(
                    "Expected one assignment for {} in {}",
                    binding.key, binding.source
                )));
            }

            let rhs = matches[0];
            let trimmed_rhs = rhs.trim();
            if (trimmed_rhs.starts_with('\'') || trimmed_rhs.starts_with('"'))
                && !complete_quoted_value(trimmed_rhs)
            {
                return Err(SyncError::new(format!(
                    "Unsupported multiline assignment for {} in {}",
                    binding.key, binding.source
                )));
            }

            lines.push_str(target);
            lines.push('=');
            lines.push_str(rhs);
            lines.push('\n');
        }

        let mut out = base;
        if !out.is_empty() && !out.ends_with('\n') {
            out.push('\n');
        }
        out.push_str(&lines);
        rendered.push((proj.dest.clone(), mode, out.into_bytes()));
    }

    for (dest, mode, bytes) in rendered {
        write_private_env(Path::new(&dest), &bytes, mode)?;
    }

    for (source, (count, destinations, label)) in missing {
        let outputs: Vec<&str> = destinations.iter().map(|s| s.as_str()).take(3).collect();
        let more = if destinations.len() > 3 {
            format!(", +{} more", destinations.len() - 3)
        } else {
            String::new()
        };
        let display_src = label.as_deref().unwrap_or(&source);
        eprintln!(
            "Warning: {}: omitted {} projected env binding{} due to missing assignments; outputs: {}{}",
            display_src,
            count,
            if count == 1 { "" } else { "s" },
            outputs.join(", "),
            more
        );
    }

    Ok(())
}

fn write_private_env(dest: &Path, content: &[u8], mode: u32) -> Result<()> {
    validate_file_destination_shape(dest)?;
    match fs::symlink_metadata(dest) {
        Ok(meta) => {
            if meta.file_type().is_symlink() {
                return Err(SyncError::new(format!(
                    "Refusing symlink destination: {}",
                    dest.display()
                )));
            }
            if !meta.file_type().is_file() {
                return Err(SyncError::new(format!(
                    "Cannot write projected env (non-regular destination): {}",
                    dest.display()
                )));
            }
            if let Ok(existing) = fs::read(dest)
                && existing == content
            {
                ensure_mode_if_needed(dest, mode)?;
                return Ok(());
            }
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
        Err(err) => return Err(err.into()),
    }

    ensure_private_parent_dir(dest)?;

    atomic_write_file(dest, content, mode)
}

fn ensure_private_parent_dir(dest: &Path) -> Result<()> {
    let Some(raw_parent) = dest.parent() else {
        return Ok(());
    };
    if raw_parent.as_os_str().is_empty() {
        return Ok(());
    }
    reject_dangling_symlink_in_path(raw_parent)?;
    let canon_parent = canonical_with_missing_tail(raw_parent)?;
    let mut missing: Vec<PathBuf> = Vec::new();
    let mut cur = canon_parent.as_path();
    while !cur.exists() {
        missing.push(cur.to_path_buf());
        match cur.parent() {
            Some(p) => cur = p,
            None => break,
        }
    }
    for dir in missing.into_iter().rev() {
        fs::create_dir(&dir)?;
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

pub fn run_check(manifest_path: &Path) -> Result<()> {
    let raw = fs::read_to_string(manifest_path).map_err(|e| {
        SyncError::new(format!(
            "Failed to read env-check manifest {}: {}",
            manifest_path.display(),
            e
        ))
    })?;
    let manifest: EnvCheckManifest = serde_json::from_str(&raw)?;
    let diag = diagnose_env_check(&manifest);
    for w in &diag.warnings {
        eprintln!("Warning: {}", w);
    }
    for e in &diag.errors {
        eprintln!("{}", e);
    }
    if diag.errors.is_empty() {
        Ok(())
    } else {
        Err(SyncError::new("Secret env validation failed"))
    }
}

pub fn diagnose_env_check(manifest: &EnvCheckManifest) -> CheckDiagnostics {
    let mut diag = CheckDiagnostics::default();
    let mut counts: HashMap<String, HashMap<String, usize>> = HashMap::new();
    let mut exported: BTreeMap<String, String> = BTreeMap::new();
    let mut missing: BTreeMap<String, (BTreeSet<String>, String)> = BTreeMap::new();

    let mut all_paths: BTreeSet<String> = BTreeSet::new();
    for c in &manifest.collections {
        all_paths.insert(c.path.clone());
    }
    for p in &manifest.env_files {
        all_paths.insert(p.clone());
    }

    for path in &all_paths {
        match read_utf8_env(Path::new(path)) {
            Ok(text) => {
                let mut key_counts: HashMap<String, usize> = HashMap::new();
                for line in split_env_lines(&text) {
                    if let Some((k, _)) = parse_env_assignment(line) {
                        *key_counts.entry(k.to_string()).or_insert(0) += 1;
                    }
                }
                counts.insert(path.clone(), key_counts);
            }
            Err(_) => {
                diag.errors
                    .push(format!("Cannot read secret env file: {}", path));
            }
        }
    }

    for entry in &manifest.collections {
        let file_counts = counts.get(&entry.path);

        // Suppress missing assignment warning for an optionalKeyGroup only when ALL
        // keys in that group are absent.
        let mut absent_optional_keys: HashSet<&str> = HashSet::new();
        let mut group_keys_to_check: BTreeSet<&str> = BTreeSet::new();
        for group in &entry.optional_key_groups {
            let all_absent = group
                .iter()
                .all(|k| file_counts.map(|m| !m.contains_key(k)).unwrap_or(true));
            if all_absent {
                for k in group {
                    absent_optional_keys.insert(k.as_str());
                }
            } else {
                for k in group {
                    group_keys_to_check.insert(k.as_str());
                }
            }
            for k in group {
                if let Some(m) = file_counts
                    && m.get(k).copied().unwrap_or(0) > 1
                {
                    diag.errors.push(format!(
                        "Expected exactly one assignment for {} in {}",
                        k, entry.path
                    ));
                }
            }
        }

        let mut all_declared: BTreeSet<&str> = BTreeSet::new();
        for k in &entry.required_keys {
            all_declared.insert(k.as_str());
        }
        for k in &group_keys_to_check {
            all_declared.insert(*k);
        }

        for key in &all_declared {
            if let Some(m) = file_counts {
                let count = m.get(*key).copied().unwrap_or(0);
                if count == 0 && !absent_optional_keys.contains(*key) {
                    let slot = missing
                        .entry(entry.path.clone())
                        .or_insert_with(|| (BTreeSet::new(), entry.source.clone()));
                    slot.0.insert((*key).to_string());
                } else if count > 1 && !entry.optional_key_groups.iter().any(|g| g.iter().any(|gk| gk == key)) {
                    diag.errors.push(format!(
                        "Expected exactly one assignment for {} in {}",
                        key, entry.path
                    ));
                }
            }
        }

        let mut owned_keys: BTreeSet<&str> = BTreeSet::new();
        for k in &entry.required_keys {
            owned_keys.insert(k.as_str());
        }
        for group in &entry.optional_key_groups {
            for k in group {
                owned_keys.insert(k.as_str());
            }
        }
        if entry.exported {
            for key in owned_keys {
                if exported.contains_key(key) {
                    diag.errors
                        .push(format!("Multiple exported collections own {}", key));
                } else {
                    exported.insert(key.to_string(), entry.path.clone());
                }
            }
        }
    }

    for env_path in &manifest.env_files {
        if let Some(m) = counts.get(env_path) {
            for (key, owner) in &exported {
                if env_path != owner && m.contains_key(key) {
                    diag.errors.push(format!(
                        "Collection-owned key {} also assigned in {}",
                        key, env_path
                    ));
                }
            }
        }
    }

    for (_path, (keys, source)) in missing {
        let preview: Vec<&str> = keys.iter().map(|s| s.as_str()).take(3).collect();
        let more = if keys.len() > 3 {
            format!(", +{} more", keys.len() - 3)
        } else {
            String::new()
        };
        diag.warnings.push(format!(
            "{}: {} missing assignment{} ({}{})",
            source,
            keys.len(),
            if keys.len() == 1 { "" } else { "s" },
            preview.join(", "),
            more
        ));
    }

    diag
}
