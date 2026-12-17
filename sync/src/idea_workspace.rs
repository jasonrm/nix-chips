use crate::Result;
use crate::safety::{atomic_write, read_manifest};
use quick_xml::{Reader, events::Event};
use serde::Deserialize;
use std::fs;
use std::path::Path;

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct Manifest {
    workspace_file: String,
    php_file: Option<String>,
    rust: Option<RustCfg>,
    php: Option<PhpCfg>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RustCfg {
    stdlib_path: String,
    toolchain_bin: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PhpCfg {
    php_bin: String,
    composer_bin: String,
    interpreter_id: String,
    interpreter_name: String,
}

pub fn run(manifest_path: &Path) -> Result<()> {
    let m: Manifest = read_manifest(manifest_path)?;
    let ws_path = Path::new(&m.workspace_file);
    if !ws_path.exists() {
        return Ok(());
    }
    let mut ws = fs::read_to_string(ws_path)?;
    check_xml(&ws)?;
    if let Some(r) = &m.rust {
        let cp = r#"<cargoProject FILE="$PROJECT_DIR$/Cargo.toml" />"#;
        let mut cargo = get_comp(&ws, "CargoProjects");
        if !cargo.contains("$PROJECT_DIR$/Cargo.toml") {
            cargo = cargo.replacen("</component>", &format!("  {cp}\n  </component>"), 1);
            ws = upsert_comp(ws, "CargoProjects", &cargo);
        }
        let mut cfg = get_comp(&ws, "RustProjectSettings");
        for (k, v) in [
            ("explicitPathToStdlib", &r.stdlib_path),
            ("toolchainHomeDirectory", &r.toolchain_bin),
        ] {
            if let Some((s, e)) = find_tag(&cfg, "option", &format!("name=\"{k}\"")) {
                let rep = set_attr(&cfg[s..e], "value", v);
                cfg.replace_range(s..e, &rep);
            } else {
                let opt = format!(
                    "  <option name=\"{k}\" value=\"{}\" />\n  </component>",
                    esc(v)
                );
                cfg = cfg.replacen("</component>", &opt, 1);
            }
        }
        ws = upsert_comp(ws, "RustProjectSettings", &cfg);
    }
    if let Some(p) = &m.php {
        if let Some((s, e)) = find_tag(
            &ws,
            "component",
            r#"name="PhpWorkspaceProjectConfiguration""#,
        ) {
            let gt = s + ws[s..e].find('>').unwrap();
            let rep = set_attr(&ws[s..=gt], "interpreter_name", &p.interpreter_name);
            ws.replace_range(s..=gt, &rep);
        }
        if let Some((s, e)) = find_tag(&ws, "component", r#"name="ComposerSettings""#)
            && let Some((es, ee)) = find_tag(&ws[s..e], "executable", "")
        {
            let rep = set_attr(&ws[s + es..s + ee], "path", &p.composer_bin);
            ws.replace_range(s + es..s + ee, &rep);
        }
        if let Some(pf) = m.php_file.as_deref().map(Path::new).filter(|x| x.exists()) {
            let mut px = fs::read_to_string(pf)?;
            check_xml(&px)?;
            if let Some((s, e)) =
                find_tag(&px, "component", r#"name="PhpInterpretersPhpInfoCache""#)
            {
                px.replace_range(s..e, "");
            }
            let (id, nm, bin) = (
                esc(&p.interpreter_id),
                esc(&p.interpreter_name),
                esc(&p.php_bin),
            );
            let blk = format!(
                "<component name=\"PhpInterpreters\"><interpreters><interpreter id=\"{id}\" name=\"{nm}\" home=\"{bin}\" auto=\"true\" debugger_id=\"php.debugger.XDebug\" /></interpreters></component>"
            );
            px = upsert_comp(px, "PhpInterpreters", &blk);
            if fs::read(pf).ok().as_deref() != Some(px.as_bytes()) {
                atomic_write(pf, px.as_bytes(), 0o644)?;
            }
        }
    }
    if fs::read(ws_path).ok().as_deref() != Some(ws.as_bytes()) {
        atomic_write(ws_path, ws.as_bytes(), 0o644)?;
    }
    Ok(())
}

fn check_xml(xml: &str) -> Result<()> {
    let mut r = Reader::from_str(xml);
    while !matches!(r.read_event()?, Event::Eof) {}
    Ok(())
}

fn esc(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('"', "&quot;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

fn get_comp(xml: &str, name: &str) -> String {
    find_tag(xml, "component", &format!("name=\"{name}\""))
        .filter(|(s, e)| xml[*s..*e].ends_with("</component>"))
        .map(|(s, e)| xml[s..e].to_string())
        .unwrap_or_else(|| format!("<component name=\"{name}\">\n  </component>"))
}

fn find_tag(xml: &str, tag: &str, needle: &str) -> Option<(usize, usize)> {
    let (open, close, mut pos) = (format!("<{tag}"), format!("</{tag}>"), 0);
    while let Some(rel) = xml[pos..].find(&open) {
        let s = pos + rel;
        let gt = s + xml[s..].find('>')?;
        if needle.is_empty() || xml[s..=gt].contains(needle) {
            let end = if xml[s..=gt].ends_with("/>") {
                gt + 1
            } else {
                gt + 1 + xml[gt + 1..].find(&close)? + close.len()
            };
            return Some((s, end));
        }
        pos = gt + 1;
    }
    None
}

fn set_attr(tag: &str, attr: &str, val: &str) -> String {
    let (ev, pat) = (esc(val), format!("{attr}=\""));
    if let Some(s) = tag.find(&pat)
        && let Some(e) = tag[s + pat.len()..].find('"')
    {
        return format!("{}{ev}{}", &tag[..s + pat.len()], &tag[s + pat.len() + e..]);
    }
    let i = tag
        .rfind("/>")
        .or_else(|| tag.rfind('>'))
        .unwrap_or(tag.len());
    format!("{} {attr}=\"{ev}\"{}", &tag[..i], &tag[i..])
}

fn upsert_comp(mut xml: String, name: &str, block: &str) -> String {
    if let Some((s, e)) = find_tag(&xml, "component", &format!("name=\"{name}\"")) {
        xml.replace_range(s..e, block);
    } else if let Some(pos) = xml.rfind("</project>") {
        xml.insert_str(pos, &format!("  {block}\n"));
    }
    xml
}
