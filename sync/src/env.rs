use crate::safety::*;
use crate::{Result, err};
use serde::Deserialize;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct ComposeManifest {
    projections: Vec<Projection>,
}

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct Projection {
    dest: String,
    mode: Option<String>,
    base_path: Option<String>,
    bindings: BTreeMap<String, Binding>,
}

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct Binding {
    source: String,
    key: String,
    optional: bool,
    label: Option<String>,
}

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct CheckManifest {
    collections: Vec<Collection>,
    env_files: Vec<String>,
}

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct Collection {
    path: String,
    source: String,
    exported: bool,
    required_keys: Vec<String>,
    optional_key_groups: Vec<Vec<String>>,
}

fn valid_name(s: &str) -> bool {
    let mut c = s.chars();
    c.next()
        .is_some_and(|f| f.is_ascii_alphabetic() || f == '_')
        && c.all(|ch| ch.is_ascii_alphanumeric() || ch == '_')
}

fn parse_assign(line: &str) -> Option<(&str, &str)> {
    let mut r = line.trim_start_matches([' ', '\t']);
    if let Some(a) = r
        .strip_prefix("export")
        .filter(|x| x.starts_with([' ', '\t']))
    {
        r = a.trim_start_matches([' ', '\t']);
    }
    let (lhs, rhs) = r.split_once('=')?;
    let k = lhs.trim_end_matches([' ', '\t']);
    valid_name(k).then_some((k, rhs))
}

fn complete_quote(val: &str) -> bool {
    let (mut q, mut it) = (None, val.chars());
    while let Some(c) = it.next() {
        match (q, c) {
            (x, '\\') if x != Some('\'') => {
                if it.next().is_none() {
                    return false;
                }
            }
            (Some(qc), c) if qc == c => q = None,
            (None, '#') => break,
            (None, '\'' | '"') => q = Some(c),
            _ => {}
        }
    }
    q.is_none()
}

fn read_env(p: &Path) -> Result<String> {
    let s = String::from_utf8(fs::read(p)?)?;
    Ok(s.strip_prefix('\u{feff}').unwrap_or(&s).into())
}

pub fn run_compose(manifest_path: &Path) -> Result<()> {
    let m: ComposeManifest = read_manifest(manifest_path)?;
    let (mut dests, mut inputs) = (HashSet::new(), HashSet::new());
    for p in &m.projections {
        let raw = Path::new(&p.dest);
        if fs::symlink_metadata(raw).is_ok_and(|x| !x.file_type().is_file()) {
            return err(format!(
                "Refusing non-regular/symlink dest: {}",
                raw.display()
            ));
        }
        if !dests.insert(resolve_path(raw)?) {
            return err("Projection destinations must be unique");
        }
        for inp in p
            .base_path
            .iter()
            .chain(p.bindings.values().map(|b| &b.source))
        {
            inputs.insert(resolve_path(Path::new(inp))?);
        }
    }
    if dests.iter().any(|d| inputs.contains(d)) {
        return err("Projection destination overlaps input");
    }

    let mut missing: BTreeMap<String, (usize, BTreeSet<String>, Option<String>)> = BTreeMap::new();
    let (mut rendered, mut cache) = (Vec::new(), HashMap::<String, String>::new());
    for p in &m.projections {
        let mode = parse_mode(p.mode.as_deref().unwrap_or("0600"))?;
        let mut out = match &p.base_path {
            Some(b) => read_env(Path::new(b))?,
            None => String::new(),
        };
        let bkeys: HashSet<String> = out
            .lines()
            .filter_map(|l| Some(parse_assign(l)?.0.into()))
            .collect();
        let mut extra = String::new();
        for (target, b) in &p.bindings {
            if !valid_name(target) || !valid_name(&b.key) {
                return err("Invalid env binding name");
            }
            if bkeys.contains(target) {
                return err(format!("Base env also assigns {target}"));
            }
            if !cache.contains_key(&b.source) {
                cache.insert(b.source.clone(), read_env(Path::new(&b.source))?);
            }
            let hits: Vec<&str> = cache[&b.source]
                .lines()
                .filter_map(|l| parse_assign(l).filter(|(k, _)| *k == b.key).map(|(_, r)| r))
                .collect();
            if hits.is_empty() {
                if !b.optional {
                    let e = missing.entry(b.source.clone()).or_insert((
                        0,
                        BTreeSet::new(),
                        b.label.clone(),
                    ));
                    e.0 += 1;
                    e.1.insert(p.dest.clone());
                }
                continue;
            }
            let rhs = hits[0];
            if hits.len() > 1
                || (rhs.trim().starts_with(['\'', '"']) && !complete_quote(rhs.trim()))
            {
                return err(format!(
                    "Invalid/duplicate assignment for {} in {}",
                    b.key, b.source
                ));
            }
            extra.push_str(&format!("{target}={rhs}\n"));
        }
        if !out.is_empty() && !out.ends_with('\n') {
            out.push('\n');
        }
        out.push_str(&extra);
        rendered.push((p.dest.clone(), mode, out.into_bytes()));
    }
    for (dest, mode, bytes) in rendered {
        let dp = Path::new(&dest);
        if fs::read(dp).ok().as_deref() == Some(bytes.as_slice()) {
            ensure_mode(dp, mode)?;
        } else {
            if let Some(par) = dp
                .parent()
                .filter(|x| !x.as_os_str().is_empty() && !x.exists())
            {
                fs::create_dir_all(par)?;
                fs::set_permissions(par, fs::Permissions::from_mode(0o700))?;
            }
            atomic_write(dp, &bytes, mode)?;
        }
    }
    for (src, (n, ds, lbl)) in missing {
        let out: Vec<_> = ds.iter().take(3).cloned().collect();
        eprintln!(
            "Warning: {}: omitted {n} missing binding(s); outputs: {}",
            lbl.as_deref().unwrap_or(&src),
            out.join(", ")
        );
    }
    Ok(())
}

pub fn run_check(manifest_path: &Path) -> Result<()> {
    let m: CheckManifest = read_manifest(manifest_path)?;
    let (mut errs, mut counts, mut exported) = (Vec::new(), HashMap::new(), BTreeMap::new());
    let mut missing: BTreeMap<String, (BTreeSet<String>, String)> = BTreeMap::new();
    let paths: BTreeSet<&str> = m
        .collections
        .iter()
        .map(|c| c.path.as_str())
        .chain(m.env_files.iter().map(String::as_str))
        .collect();
    for path in paths {
        if let Ok(txt) = read_env(Path::new(path)) {
            let mut kc = HashMap::new();
            for (k, _) in txt.lines().filter_map(parse_assign) {
                *kc.entry(k.to_string()).or_insert(0usize) += 1;
            }
            counts.insert(path.to_string(), kc);
        } else {
            errs.push(format!("Cannot read secret env: {path}"));
        }
    }
    for e in &m.collections {
        let fc = counts.get(&e.path);
        let mut active: BTreeSet<&str> = e.required_keys.iter().map(String::as_str).collect();
        let mut owned = active.clone();
        for g in &e.optional_key_groups {
            let any = g.iter().any(|k| fc.is_some_and(|c| c.contains_key(k)));
            for k in g {
                owned.insert(k);
                if any {
                    active.insert(k);
                }
            }
        }
        if let Some(c) = fc {
            for &k in &owned {
                if c.get(k).copied().unwrap_or(0) > 1 {
                    errs.push(format!("Duplicate {k} in {}", e.path));
                }
            }
            for &k in &active {
                if !c.contains_key(k) {
                    let s = missing
                        .entry(e.path.clone())
                        .or_insert((BTreeSet::new(), e.source.clone()));
                    s.0.insert(k.into());
                }
            }
        }
        if e.exported {
            for k in owned {
                if exported.insert(k.to_string(), e.path.clone()).is_some() {
                    errs.push(format!("Multiple exported collections own {k}"));
                }
            }
        }
    }
    for ep in &m.env_files {
        if let Some(c) = counts.get(ep) {
            for (k, owner) in &exported {
                if ep != owner && c.contains_key(k) {
                    errs.push(format!("Owned key {k} also in {ep}"));
                }
            }
        }
    }
    for (_, (ks, src)) in missing {
        let p: Vec<_> = ks.iter().take(3).cloned().collect();
        eprintln!("Warning: {src}: {} missing ({})", ks.len(), p.join(", "));
    }
    for e in &errs {
        eprintln!("{e}");
    }
    if errs.is_empty() {
        Ok(())
    } else {
        err("Secret env validation failed")
    }
}
