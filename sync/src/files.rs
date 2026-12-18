use crate::safety::*;
use crate::shims::atomic_symlink;
use crate::{Result, err};
use fs2::FileExt;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use serde_yaml_ng as yaml;
use similar::TextDiff;
use std::collections::{BTreeMap, HashSet};
use std::fs::{self, OpenOptions};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::Command;

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct Manifest {
    project_dir: Option<String>,
    data_dir: String,
    protected_roots: Vec<String>,
    entries: Vec<Entry>,
}

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct Entry {
    name: String,
    base: String,
    targets: Vec<String>,
    strategy: String,
    format: String,
    source_path: Option<String>,
    patch: Option<Value>,
    mode: Option<String>,
    backup: String,
    git_ignore: bool,
    on_error: String,
}

#[derive(Default, Serialize, Deserialize)]
struct DirState {
    dest: String,
    files: BTreeMap<String, String>,
}

struct Ctx<'a> {
    proj: &'a Path,
    data: &'a Path,
    prot: &'a [PathBuf],
}

pub fn run(manifest_path: &Path, extra_prot: &[String]) -> Result<()> {
    let mut m: Manifest = read_manifest(manifest_path)?;
    m.protected_roots.extend(extra_prot.iter().cloned());
    let prot = protected_roots(&m.protected_roots);
    let data = resolve_path(Path::new(&m.data_dir))?;
    let proj = match m.project_dir.as_deref() {
        Some(p) if !p.is_empty() && p != "/dev/null" => resolve_path(Path::new(p))?,
        _ => resolve_path(&std::env::current_dir()?)?,
    };
    check_not_inside_protected(&data, &prot)?;
    check_not_inside_protected(&proj, &prot)?;
    fs::create_dir_all(&data)?;
    let lock = OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .open(data.join(".chips-sync.lock"))?;
    lock.lock_exclusive()?;
    let ctx = Ctx {
        proj: &proj,
        data: &data,
        prot: &prot,
    };
    let mut errs = Vec::new();
    for e in &m.entries {
        if let Err(er) = ctx.process(e) {
            if e.on_error == "warn" {
                eprintln!("Warning: {}: {er}", e.name);
            } else {
                errs.push(format!("{}: {er}", e.name));
            }
        }
    }
    let _ = lock.unlock();
    if errs.is_empty() {
        Ok(())
    } else {
        err(errs.join("\n"))
    }
}

impl Ctx<'_> {
    fn process(&self, e: &Entry) -> Result<()> {
        validate_rel(&e.name, false)?;
        let targets: Vec<&str> = if e.targets.is_empty() {
            vec!["."]
        } else {
            e.targets.iter().map(String::as_str).collect()
        };
        let mode_ov = e.mode.as_deref().map(parse_mode).transpose()?;
        let base = if e.base == "data" {
            self.data
        } else {
            self.proj
        };
        let fmt = if e.format.is_empty() {
            "raw"
        } else {
            &e.format
        };
        let src = || {
            e.source_path
                .as_deref()
                .map(Path::new)
                .ok_or("Missing sourcePath")
        };

        for t in targets {
            validate_rel(t, true)?;
            let tr = if t == "." {
                base.into()
            } else {
                ensure_within(&base.join(t), base)?
            };
            let raw = tr.join(&e.name);
            let par = ensure_within(raw.parent().ok_or("No parent")?, &tr)?;
            ensure_within(&par, base)?;
            let dest = par.join(raw.file_name().ok_or("No name")?);
            check_unprotected(&dest, self.prot)?;
            let rel = if t == "." {
                e.name.clone()
            } else {
                format!("{t}/{}", e.name)
            };

            match e.strategy.as_str() {
                "symlink" => {
                    let s = src()?;
                    if fs::read_link(&dest).ok().as_deref() != Some(s) {
                        if fs::symlink_metadata(&dest).is_ok_and(|m| m.file_type().is_dir()) {
                            return err("Destination is a dir");
                        }
                        self.backup(&dest, &rel, &e.backup)?;
                        atomic_symlink(s, &dest)?;
                    }
                }
                "copy" => {
                    let s = src()?;
                    let exec = fs::metadata(s).is_ok_and(|m| m.mode() & 0o111 != 0);
                    self.write_reg(
                        &dest,
                        &fs::read(s)?,
                        mode_ov.unwrap_or(if exec { 0o755 } else { 0o644 }),
                        e,
                        &rel,
                    )?;
                }
                "merge" => {
                    let ex = self.read_existing(&dest, base)?;
                    let bytes = merge_content(fmt, ex.as_deref(), &fs::read(src()?)?)?;
                    self.write_reg(&dest, &bytes, mode_ov.unwrap_or(0o644), e, &rel)?;
                }
                "jsonPatch" => {
                    let patch = e.patch.as_ref().ok_or("jsonPatch requires patch")?;
                    if !matches!(fmt, "raw" | "json" | "jsonc") {
                        return err("jsonPatch supports raw/json/jsonc");
                    }
                    let bytes =
                        apply_json_patch(self.read_existing(&dest, base)?.as_deref(), patch)?;
                    self.write_reg(&dest, &bytes, mode_ov.unwrap_or(0o644), e, &rel)?;
                }
                "dirSync" => self.sync_dir(src()?, &dest, mode_ov, e)?,
                other => return err(format!("Unknown strategy: {other}")),
            }
            if e.git_ignore {
                ensure_git_exclude(&tr, &e.name)?;
            }
        }
        Ok(())
    }

    fn read_existing(&self, dest: &Path, base: &Path) -> Result<Option<Vec<u8>>> {
        let Ok(m) = fs::symlink_metadata(dest) else {
            return Ok(None);
        };
        if m.file_type().is_dir() {
            return err("Destination is a dir");
        }
        if m.file_type().is_symlink() {
            // Previous generations linked generated files into the project. Read the
            // immutable input, but let write_reg replace the link, never its target.
            let r = match fs::canonicalize(dest) {
                Ok(path) if path.starts_with("/nix/store") => path,
                _ => ensure_within(dest, base)?,
            };
            check_unprotected(&r, self.prot)?;
            return Ok(fs::read(r).ok());
        }
        Ok(Some(fs::read(dest)?))
    }

    fn backup(&self, dest: &Path, rel: &str, policy: &str) -> Result<()> {
        if policy == "none" || !fs::symlink_metadata(dest).is_ok_and(|m| m.file_type().is_file()) {
            return Ok(());
        }
        let bytes = fs::read(dest)?;
        let h8 = &sha256_hex(&bytes)[..8];
        let path = if policy == "sibling" {
            let n = dest.file_name().and_then(|x| x.to_str()).unwrap_or("bak");
            dest.with_file_name(format!("{n}.{h8}.bak"))
        } else {
            let clean = rel.replace(
                |c: char| !c.is_ascii_alphanumeric() && !".-_".contains(c),
                "_",
            );
            self.data.join("backups").join(format!("{clean}.{h8}.bak"))
        };
        check_unprotected(&path, self.prot)?;
        atomic_write(&path, &bytes, 0o600)
    }

    fn write_reg(&self, dest: &Path, data: &[u8], mode: u32, e: &Entry, rel: &str) -> Result<()> {
        if let Ok(m) = fs::symlink_metadata(dest) {
            if m.file_type().is_dir() {
                return err("Destination is a dir");
            }
            if m.file_type().is_file() {
                let ex = fs::read(dest)?;
                if ex == data {
                    let t = match (e.mode.is_some(), m.mode() & 0o200 == 0) {
                        (true, _) => mode,
                        (false, true) => m.mode() | 0o200,
                        _ => return Ok(()),
                    };
                    return ensure_mode(dest, t);
                }
                if matches!(e.strategy.as_str(), "copy" | "merge") {
                    let (o, n) = (String::from_utf8_lossy(&ex), String::from_utf8_lossy(data));
                    print!(
                        "file changed: {}\n{}",
                        dest.display(),
                        TextDiff::from_lines(&o, &n).unified_diff()
                    );
                }
                self.backup(dest, rel, &e.backup)?;
            }
        }
        atomic_write(dest, data, mode)
    }

    fn sync_dir(&self, src: &Path, dest: &Path, mode_ov: Option<u32>, e: &Entry) -> Result<()> {
        if !fs::metadata(src).is_ok_and(|m| m.is_dir()) {
            return err("dirSync source is not a dir");
        }
        let mut src_files = BTreeMap::new();
        collect_tree(src, "", &mut HashSet::new(), &mut src_files)?;
        if let Ok(m) = fs::symlink_metadata(dest) {
            if m.file_type().is_symlink() {
                fs::remove_file(dest)?;
            } else if !m.file_type().is_dir() {
                return err("dirSync dest is not a dir");
            }
        }
        fs::create_dir_all(dest)?;
        let cdest = resolve_path(dest)?;
        let mp = self.data.join("manifests").join(format!(
            "{}.json",
            sha256_hex(cdest.to_string_lossy().as_bytes())
        ));
        let prev: DirState = if mp.exists() {
            read_manifest(&mp)?
        } else {
            Default::default()
        };
        let mut new_files = BTreeMap::new();
        for (rel, (bytes, sm)) in &src_files {
            let df = cdest.join(rel);
            ensure_within(df.parent().unwrap(), &cdest)?;
            check_unprotected(&df, self.prot)?;
            self.write_reg(&df, bytes, mode_ov.unwrap_or(*sm), e, rel)?;
            new_files.insert(rel.clone(), sha256_hex(bytes));
        }
        for (old, hash) in &prev.files {
            if new_files.contains_key(old) || validate_rel(old, false).is_err() {
                continue;
            }
            let p = cdest.join(old);
            let ok = fs::symlink_metadata(&p).is_ok_and(|m| m.file_type().is_file())
                && ensure_within(&p, &cdest).is_ok()
                && fs::read(&p).is_ok_and(|b| sha256_hex(&b) == *hash);
            if ok && fs::remove_file(&p).is_ok() {
                let mut cur = p.parent().map(Path::to_path_buf);
                while let Some(d) = cur.filter(|d| *d != cdest && d.starts_with(&cdest)) {
                    if fs::remove_dir(&d).is_err() {
                        break;
                    }
                    cur = d.parent().map(Path::to_path_buf);
                }
            }
        }
        let st = DirState {
            dest: cdest.to_string_lossy().into(),
            files: new_files,
        };
        atomic_write(
            &mp,
            format!("{}\n", serde_json::to_string_pretty(&st)?).as_bytes(),
            0o644,
        )
    }
}

pub fn strip_jsonc(s: &str) -> Result<String> {
    let b = s.as_bytes();
    let (mut out, mut i, mut in_s, mut comma) = (Vec::with_capacity(b.len()), 0, false, None);
    while i < b.len() {
        match (in_s, b[i]) {
            (true, b'\\') if i + 1 < b.len() => {
                out.extend_from_slice(&b[i..i + 2]);
                i += 2;
                continue;
            }
            (true, b'"') => {
                in_s = false;
                out.push(b'"');
            }
            (true, c) => out.push(c),
            (false, b'"') => {
                (in_s, comma) = (true, None);
                out.push(b'"');
            }
            (false, b'/') if b[i..].starts_with(b"//") => {
                i += b[i..]
                    .iter()
                    .position(|&x| x == b'\n')
                    .unwrap_or(b.len() - i);
                continue;
            }
            (false, b'/') if b[i..].starts_with(b"/*") => {
                let end = b[i + 2..]
                    .windows(2)
                    .position(|w| w == b"*/")
                    .ok_or("Unterminated /*")?;
                i += end + 4;
                continue;
            }
            (false, b',') => {
                comma = Some(out.len());
                out.push(b',');
            }
            (false, b'}' | b']') => {
                if let Some(k) = comma.take() {
                    out[k] = b' ';
                }
                out.push(b[i]);
            }
            (false, c) => {
                if !c.is_ascii_whitespace() {
                    comma = None;
                }
                out.push(c);
            }
        }
        i += 1;
    }
    Ok(String::from_utf8(out)?)
}

fn parse_json(b: Option<&[u8]>, jc: bool) -> Result<Value> {
    let Some(raw) = b else { return Ok(json!({})) };
    let s = std::str::from_utf8(raw)?.trim();
    if s.is_empty() {
        return Ok(json!({}));
    }
    Ok(serde_json::from_str(&if jc {
        strip_jsonc(s)?
    } else {
        s.into()
    })?)
}

fn merge_json(base: &mut Value, ov: &Value) {
    match (base, ov) {
        (Value::Object(bm), Value::Object(om)) => {
            for (k, v) in om {
                match bm.get_mut(k) {
                    Some(ex) if ex.is_object() && v.is_object() => merge_json(ex, v),
                    _ => {
                        bm.insert(k.clone(), v.clone());
                    }
                }
            }
        }
        (slot, v) => *slot = v.clone(),
    }
}

fn merge_toml(base: &mut toml_edit::Table, ov: &toml_edit::Table) {
    use toml_edit::Item;
    for (k, src) in ov.iter() {
        match (base.get_mut(k), src) {
            (Some(Item::Table(dt)), Item::Table(st)) => merge_toml(dt, st),
            (Some(Item::Value(dv)), Item::Value(sv)) => {
                let mut rep = sv.clone();
                *rep.decor_mut() = dv.decor().clone();
                *dv = rep;
            }
            (Some(slot), other) => *slot = other.clone(),
            (None, other) => {
                base.insert(k, other.clone());
                if let (Some(mut dk), Some(sk)) = (base.key_mut(k), ov.key(k)) {
                    *dk.leaf_decor_mut() = sk.leaf_decor().clone();
                }
            }
        }
    }
}

pub fn merge_content(fmt: &str, ex: Option<&[u8]>, src: &[u8]) -> Result<Vec<u8>> {
    match fmt {
        "raw" => Ok(src.to_vec()),
        "json" | "jsonc" => {
            let mut base = parse_json(ex, fmt == "jsonc")?;
            merge_json(&mut base, &parse_json(Some(src), fmt == "jsonc")?);
            Ok(format!("{}\n", serde_json::to_string_pretty(&base)?).into_bytes())
        }
        "toml" => {
            let mut base: toml_edit::DocumentMut = match ex.map(std::str::from_utf8).transpose()? {
                Some(s) if !s.trim().is_empty() => s.parse()?,
                _ => Default::default(),
            };
            let ov: toml_edit::DocumentMut = std::str::from_utf8(src)?.parse()?;
            merge_toml(base.as_table_mut(), ov.as_table());
            Ok(base.to_string().into_bytes())
        }
        "yaml" => {
            let mut base: Value = match ex.map(std::str::from_utf8).transpose()? {
                Some(s) if !s.trim().is_empty() => yaml::from_str(s)?,
                _ => json!({}),
            };
            merge_json(&mut base, &yaml::from_str(std::str::from_utf8(src)?)?);
            Ok(yaml::to_string(&base)?.into_bytes())
        }
        other => err(format!("Unknown format: {other}")),
    }
}

pub fn apply_json_patch(ex: Option<&[u8]>, patch: &Value) -> Result<Vec<u8>> {
    let mut doc = parse_json(ex, true)?;
    match patch {
        Value::Object(_) => merge_json(&mut doc, patch),
        Value::Array(_) => {
            let ops: json_patch::Patch = serde_json::from_value(patch.clone())?;
            json_patch::patch(&mut doc, &ops)?;
        }
        _ => return err("jsonPatch requires object or array"),
    }
    Ok(format!("{}\n", serde_json::to_string_pretty(&doc)?).into_bytes())
}

fn collect_tree(
    cur: &Path,
    pre: &str,
    seen: &mut HashSet<(u64, u64)>,
    out: &mut BTreeMap<String, (Vec<u8>, u32)>,
) -> Result<()> {
    let canon = fs::canonicalize(cur)?;
    let meta = fs::metadata(&canon)?;
    let id = (meta.dev(), meta.ino());
    if !seen.insert(id) {
        return err("Symlink cycle in dirSync");
    }
    for e in fs::read_dir(&canon)? {
        let e = e?;
        let s = e.file_name().into_string().map_err(|_| "Non-UTF-8 entry")?;
        let rel = if pre.is_empty() {
            s
        } else {
            format!("{pre}/{s}")
        };
        validate_rel(&rel, false)?;
        let tm = fs::metadata(e.path())?;
        if tm.is_dir() {
            collect_tree(&e.path(), &rel, seen, out)?;
        } else if tm.is_file() {
            let m = if tm.mode() & 0o111 != 0 { 0o755 } else { 0o644 };
            out.insert(rel, (fs::read(e.path())?, m));
        }
    }
    seen.remove(&id);
    Ok(())
}

fn ensure_git_exclude(root: &Path, name: &str) -> Result<()> {
    let git = |a: &[&str]| {
        Command::new("git")
            .arg("-C")
            .arg(root)
            .args(a)
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
    };
    let Some(rel) = git(&["rev-parse", "--git-path", "info/exclude"]).filter(|s| !s.is_empty())
    else {
        return Ok(());
    };
    let ex_path = if Path::new(&rel).is_absolute() {
        rel.into()
    } else {
        root.join(&rel)
    };
    let norm = name.trim_start_matches("./");
    let line = format!(
        "/{}{norm}",
        git(&["rev-parse", "--show-prefix"]).unwrap_or_default()
    );
    let mut txt = fs::read_to_string(&ex_path).unwrap_or_default();
    if txt.lines().any(|l| l.trim() == line || l.trim() == norm) {
        return Ok(());
    }
    if !txt.is_empty() && !txt.ends_with('\n') {
        txt.push('\n');
    }
    txt.push_str(&format!("{line}\n"));
    atomic_write(&ex_path, txt.as_bytes(), 0o644)
}
