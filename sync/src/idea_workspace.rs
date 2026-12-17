use crate::error::{Result, SyncError};
use crate::safety::atomic_write_file;
use quick_xml::events::{BytesDecl, BytesEnd, BytesPI, BytesStart, BytesText, Event};
use quick_xml::{Reader, Writer};
use serde::Deserialize;
use std::fs;
use std::io::Cursor;
use std::path::Path;

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IdeaWorkspaceManifest {
    pub workspace_file: String,
    #[serde(default)]
    pub php_file: Option<String>,
    #[serde(default)]
    pub rust: Option<RustIdeaConfig>,
    #[serde(default)]
    pub php: Option<PhpIdeaConfig>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RustIdeaConfig {
    pub stdlib_path: String,
    pub toolchain_bin: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PhpIdeaConfig {
    pub php_bin: String,
    pub composer_bin: String,
    #[allow(dead_code)]
    pub php_version: String,
    pub interpreter_id: String,
    pub interpreter_name: String,
}

#[derive(Debug, Clone)]
struct XmlDoc {
    decl: Option<(String, Option<String>, Option<String>)>,
    prolog: Vec<XmlNode>,
    root: XmlElement,
}

#[derive(Debug, Clone)]
enum XmlNode {
    Element(XmlElement),
    Text(String),
    Comment(String),
    CData(String),
    PI(String),
}

#[derive(Debug, Clone)]
struct XmlElement {
    name: String,
    attrs: Vec<(String, String)>,
    children: Vec<XmlNode>,
}

impl XmlElement {
    fn new(name: impl Into<String>) -> Self {
        Self {
            name: name.into(),
            attrs: Vec::new(),
            children: Vec::new(),
        }
    }

    fn attr(&self, key: &str) -> Option<&str> {
        self.attrs
            .iter()
            .find(|(k, _)| k == key)
            .map(|(_, v)| v.as_str())
    }

    fn set_attr(&mut self, key: &str, val: &str) {
        if let Some((_, existing)) = self.attrs.iter_mut().find(|(k, _)| k == key) {
            *existing = val.to_string();
        } else {
            self.attrs.push((key.to_string(), val.to_string()));
        }
    }
}

fn parse_xml(input: &str) -> Result<XmlDoc> {
    let mut reader = Reader::from_str(input);
    reader.config_mut().trim_text(true);

    let mut decl = None;
    let mut prolog = Vec::new();
    let mut stack: Vec<XmlElement> = Vec::new();
    let mut root: Option<XmlElement> = None;

    loop {
        match reader.read_event() {
            Ok(Event::Decl(e)) => {
                let version_bytes = e
                    .version()
                    .map_err(|err| SyncError::new(format!("XML version attr error: {}", err)))?;
                let version = String::from_utf8_lossy(version_bytes.as_ref()).to_string();
                let encoding = e
                    .encoding()
                    .transpose()
                    .map_err(|err| SyncError::new(format!("XML encoding attr error: {}", err)))?
                    .map(|b| String::from_utf8_lossy(b.as_ref()).to_string());
                let standalone = e
                    .standalone()
                    .transpose()
                    .map_err(|err| SyncError::new(format!("XML standalone attr error: {}", err)))?
                    .map(|b| String::from_utf8_lossy(b.as_ref()).to_string());
                decl = Some((version, encoding, standalone));
            }
            Ok(Event::Start(e)) => {
                let el = element_from_start(&e, &reader)?;
                stack.push(el);
            }
            Ok(Event::Empty(e)) => {
                let el = element_from_start(&e, &reader)?;
                if let Some(parent) = stack.last_mut() {
                    parent.children.push(XmlNode::Element(el));
                } else if root.is_none() {
                    root = Some(el);
                } else {
                    return Err(SyncError::new("Multiple root elements in XML"));
                }
            }
            Ok(Event::End(e)) => {
                let end_name = String::from_utf8_lossy(e.name().as_ref()).to_string();
                let completed = stack.pop().ok_or_else(|| {
                    SyncError::new(format!("Unexpected closing tag </{}>", end_name))
                })?;
                if completed.name != end_name {
                    return Err(SyncError::new(format!(
                        "Mismatched closing tag </{}> for <{}>",
                        end_name, completed.name
                    )));
                }
                if let Some(parent) = stack.last_mut() {
                    parent.children.push(XmlNode::Element(completed));
                } else if root.is_none() {
                    root = Some(completed);
                } else {
                    return Err(SyncError::new("Multiple root elements in XML"));
                }
            }
            Ok(Event::Text(e)) => {
                let t = e
                    .unescape()
                    .map_err(|err| SyncError::new(format!("XML text decode error: {}", err)))?
                    .to_string();
                if !t.is_empty()
                    && let Some(parent) = stack.last_mut()
                {
                    parent.children.push(XmlNode::Text(t));
                }
            }
            Ok(Event::Comment(e)) => {
                let c = String::from_utf8_lossy(e.as_ref()).to_string();
                if let Some(parent) = stack.last_mut() {
                    parent.children.push(XmlNode::Comment(c));
                } else {
                    prolog.push(XmlNode::Comment(c));
                }
            }
            Ok(Event::CData(e)) => {
                let c = String::from_utf8_lossy(e.as_ref()).to_string();
                if let Some(parent) = stack.last_mut() {
                    parent.children.push(XmlNode::CData(c));
                }
            }
            Ok(Event::PI(e)) => {
                let pi = String::from_utf8_lossy(e.as_ref()).to_string();
                if let Some(parent) = stack.last_mut() {
                    parent.children.push(XmlNode::PI(pi));
                } else {
                    prolog.push(XmlNode::PI(pi));
                }
            }
            Ok(Event::Eof) => break,
            Ok(_) => {}
            Err(err) => {
                return Err(SyncError::new(format!("Invalid XML: {}", err)));
            }
        }
    }

    if !stack.is_empty() {
        return Err(SyncError::new("Unclosed XML element"));
    }

    let root = root.ok_or_else(|| SyncError::new("XML document has no root element"))?;
    Ok(XmlDoc { decl, prolog, root })
}

fn element_from_start(e: &BytesStart<'_>, reader: &Reader<&[u8]>) -> Result<XmlElement> {
    let name = String::from_utf8_lossy(e.name().as_ref()).to_string();
    let mut attrs = Vec::new();
    for attr_res in e.attributes() {
        let attr = attr_res.map_err(|err| SyncError::new(format!("XML attr error: {}", err)))?;
        let k = String::from_utf8_lossy(attr.key.as_ref()).to_string();
        let v = attr
            .decode_and_unescape_value(reader.decoder())
            .map_err(|err| SyncError::new(format!("XML attr decode error: {}", err)))?
            .to_string();
        attrs.push((k, v));
    }
    Ok(XmlElement {
        name,
        attrs,
        children: Vec::new(),
    })
}

fn serialize_xml(doc: &XmlDoc) -> Result<Vec<u8>> {
    let mut writer = Writer::new_with_indent(Cursor::new(Vec::new()), b' ', 2);

    if let Some((ver, enc, sa)) = &doc.decl {
        writer
            .write_event(Event::Decl(BytesDecl::new(
                ver,
                enc.as_deref(),
                sa.as_deref(),
            )))
            .map_err(|e| SyncError::new(e.to_string()))?;
    } else {
        writer
            .write_event(Event::Decl(BytesDecl::new("1.0", Some("UTF-8"), None)))
            .map_err(|e| SyncError::new(e.to_string()))?;
    }

    for node in &doc.prolog {
        write_node(&mut writer, node)?;
    }
    write_element(&mut writer, &doc.root)?;

    let mut out = writer.into_inner().into_inner();
    if !out.ends_with(b"\n") {
        out.push(b'\n');
    }
    Ok(out)
}

fn write_node<W: std::io::Write>(writer: &mut Writer<W>, node: &XmlNode) -> Result<()> {
    match node {
        XmlNode::Element(el) => write_element(writer, el),
        XmlNode::Text(t) => writer
            .write_event(Event::Text(BytesText::new(t)))
            .map_err(|e| SyncError::new(e.to_string())),
        XmlNode::Comment(c) => writer
            .write_event(Event::Comment(BytesText::from_escaped(c)))
            .map_err(|e| SyncError::new(e.to_string())),
        XmlNode::CData(c) => writer
            .write_event(Event::CData(quick_xml::events::BytesCData::new(c)))
            .map_err(|e| SyncError::new(e.to_string())),
        XmlNode::PI(pi) => writer
            .write_event(Event::PI(BytesPI::new(pi)))
            .map_err(|e| SyncError::new(e.to_string())),
    }
}

fn write_element<W: std::io::Write>(writer: &mut Writer<W>, el: &XmlElement) -> Result<()> {
    let mut start = BytesStart::new(&el.name);
    for (k, v) in &el.attrs {
        start.push_attribute((k.as_str(), v.as_str()));
    }
    if el.children.is_empty() {
        writer
            .write_event(Event::Empty(start))
            .map_err(|e| SyncError::new(e.to_string()))?;
    } else {
        writer
            .write_event(Event::Start(start))
            .map_err(|e| SyncError::new(e.to_string()))?;
        for child in &el.children {
            write_node(writer, child)?;
        }
        writer
            .write_event(Event::End(BytesEnd::new(&el.name)))
            .map_err(|e| SyncError::new(e.to_string()))?;
    }
    Ok(())
}

fn find_or_create_component<'a>(root: &'a mut XmlElement, comp_name: &str) -> &'a mut XmlElement {
    let idx = root.children.iter().position(|n| match n {
        XmlNode::Element(el) => el.name == "component" && el.attr("name") == Some(comp_name),
        _ => false,
    });
    let pos = match idx {
        Some(i) => i,
        None => {
            let mut comp = XmlElement::new("component");
            comp.set_attr("name", comp_name);
            root.children.push(XmlNode::Element(comp));
            root.children.len() - 1
        }
    };
    match &mut root.children[pos] {
        XmlNode::Element(el) => el,
        _ => unreachable!(),
    }
}

fn upsert_option(parent: &mut XmlElement, opt_name: &str, opt_value: &str) {
    for node in &mut parent.children {
        if let XmlNode::Element(el) = node
            && el.name == "option"
            && el.attr("name") == Some(opt_name)
        {
            el.set_attr("value", opt_value);
            return;
        }
    }
    let mut opt = XmlElement::new("option");
    opt.set_attr("name", opt_name);
    opt.set_attr("value", opt_value);
    parent.children.push(XmlNode::Element(opt));
}

pub fn run(manifest_path: &Path) -> Result<()> {
    let raw = fs::read_to_string(manifest_path).map_err(|e| {
        SyncError::new(format!(
            "Failed to read idea-workspace manifest {}: {}",
            manifest_path.display(),
            e
        ))
    })?;
    let manifest: IdeaWorkspaceManifest = serde_json::from_str(&raw)?;
    run_manifest(&manifest)
}

pub fn run_manifest(manifest: &IdeaWorkspaceManifest) -> Result<()> {
    let ws_path = Path::new(&manifest.workspace_file);
    if !ws_path.exists() {
        return Ok(());
    }

    let ws_raw = fs::read_to_string(ws_path)?;
    let mut ws_doc = parse_xml(&ws_raw)?;

    if let Some(rust) = &manifest.rust {
        let cargo = find_or_create_component(&mut ws_doc.root, "CargoProjects");
        let has_cargo_project = cargo.children.iter().any(|n| match n {
            XmlNode::Element(el) => {
                el.name == "cargoProject" && el.attr("FILE") == Some("$PROJECT_DIR$/Cargo.toml")
            }
            _ => false,
        });
        if !has_cargo_project {
            let mut cp = XmlElement::new("cargoProject");
            cp.set_attr("FILE", "$PROJECT_DIR$/Cargo.toml");
            cargo.children.push(XmlNode::Element(cp));
        }

        let rust_settings = find_or_create_component(&mut ws_doc.root, "RustProjectSettings");
        upsert_option(rust_settings, "explicitPathToStdlib", &rust.stdlib_path);
        upsert_option(
            rust_settings,
            "toolchainHomeDirectory",
            &rust.toolchain_bin,
        );
    }

    if let Some(php) = &manifest.php {
        update_workspace_php(&mut ws_doc.root, php);
        if let Some(php_file) = &manifest.php_file {
            let php_path = Path::new(php_file);
            if php_path.exists() {
                let php_raw = fs::read_to_string(php_path)?;
                let mut php_doc = parse_xml(&php_raw)?;
                update_php_xml(&mut php_doc.root, php);
                let out = serialize_xml(&php_doc)?;
                write_if_changed(php_path, &out)?;
            }
        }
    }

    let ws_out = serialize_xml(&ws_doc)?;
    write_if_changed(ws_path, &ws_out)?;
    Ok(())
}

fn update_workspace_php(el: &mut XmlElement, php: &PhpIdeaConfig) {
    if el.name == "component" && el.attr("name") == Some("PhpWorkspaceProjectConfiguration") {
        el.set_attr("interpreter_name", &php.interpreter_name);
    }
    if el.name == "component" && el.attr("name") == Some("ComposerSettings") {
        for child in &mut el.children {
            if let XmlNode::Element(exec_el) = child
                && exec_el.name == "execution"
            {
                for sub in &mut exec_el.children {
                    if let XmlNode::Element(exe_el) = sub
                        && exe_el.name == "executable"
                    {
                        exe_el.set_attr("path", &php.composer_bin);
                    }
                }
            }
        }
    }
    for child in &mut el.children {
        if let XmlNode::Element(sub) = child {
            update_workspace_php(sub, php);
        }
    }
}

fn update_php_xml(root: &mut XmlElement, php: &PhpIdeaConfig) {
    let mut interpreter = XmlElement::new("interpreter");
    interpreter.set_attr("id", &php.interpreter_id);
    interpreter.set_attr("name", &php.interpreter_name);
    interpreter.set_attr("home", &php.php_bin);
    interpreter.set_attr("auto", "true");
    interpreter.set_attr("debugger_id", "php.debugger.XDebug");

    let comp = find_or_create_component(root, "PhpInterpreters");
    let interps_pos = comp.children.iter().position(|n| match n {
        XmlNode::Element(el) => el.name == "interpreters",
        _ => false,
    });
    match interps_pos {
        Some(pos) => {
            if let XmlNode::Element(interps) = &mut comp.children[pos] {
                interps.children.clear();
                interps.children.push(XmlNode::Element(interpreter));
            }
        }
        None => {
            let mut interps = XmlElement::new("interpreters");
            interps.children.push(XmlNode::Element(interpreter));
            comp.children.push(XmlNode::Element(interps));
        }
    }

    root.children.retain(|n| match n {
        XmlNode::Element(el) => {
            !(el.name == "component" && el.attr("name") == Some("PhpInterpretersPhpInfoCache"))
        }
        _ => true,
    });
}

fn write_if_changed(path: &Path, bytes: &[u8]) -> Result<()> {
    if let Ok(existing) = fs::read(path)
        && existing == bytes
    {
        return Ok(());
    }
    atomic_write_file(path, bytes, 0o644)
}
