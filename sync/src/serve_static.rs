use crate::{Result, err};
use std::fs;
use std::path::{Path, PathBuf};
use tiny_http::{Header, Method, Response, Server, StatusCode};

pub fn run(root: &Path, bind: &str) -> Result<()> {
    let canon = fs::canonicalize(root)?;
    if !canon.is_dir() {
        return err(format!("Not a directory: {}", canon.display()));
    }
    let server = Server::http(bind).map_err(|e| format!("Bind {bind}: {e}"))?;
    for req in server.incoming_requests() {
        let m = req.method().clone();
        if m != Method::Get && m != Method::Head {
            let _ = req.respond(
                Response::from_string("Method Not Allowed\n").with_status_code(StatusCode(405)),
            );
            continue;
        }
        let res = resolve_request(&canon, req.url())
            .and_then(|p| fs::read(&p).map(|b| (p, b)).map_err(|_| 404));
        match res {
            Ok((p, b)) => {
                let ct = Header::from_bytes(&b"Content-Type"[..], mime(&p).as_bytes()).unwrap();
                let cl = Header::from_bytes(&b"Content-Length"[..], b.len().to_string().as_bytes())
                    .unwrap();
                let _ = if m == Method::Head {
                    req.respond(
                        Response::empty(StatusCode(200))
                            .with_header(ct)
                            .with_header(cl),
                    )
                } else {
                    req.respond(
                        Response::from_data(b)
                            .with_status_code(StatusCode(200))
                            .with_header(ct),
                    )
                };
            }
            Err(c) => {
                let msg = if c == 403 {
                    "Forbidden\n"
                } else {
                    "Not Found\n"
                };
                let _ = req.respond(Response::from_string(msg).with_status_code(StatusCode(c)));
            }
        }
    }
    Ok(())
}

pub fn resolve_request(root: &Path, raw_url: &str) -> std::result::Result<PathBuf, u16> {
    let dec = pct_decode(raw_url.split(['?', '#']).next().unwrap_or("/")).ok_or(403u16)?;
    if dec.contains(['\0', '\\']) {
        return Err(403);
    }
    let mut cand = root.to_path_buf();
    let trimmed = dec.trim_start_matches('/');
    let path = if trimmed.is_empty() {
        "index.html"
    } else {
        trimmed
    };
    for seg in path.split('/').filter(|s| !s.is_empty() && *s != ".") {
        if seg == ".." {
            return Err(403);
        }
        cand.push(seg);
    }
    let esc = cand
        .ancestors()
        .take_while(|a| a.starts_with(root))
        .find(|a| fs::symlink_metadata(a).is_ok())
        .is_some_and(|a| !fs::canonicalize(a).is_ok_and(|c| c.starts_with(root)));
    if esc {
        return Err(403);
    }
    let ok = |p: PathBuf| {
        fs::canonicalize(p)
            .ok()
            .filter(|f| f.starts_with(root) && f.is_file())
    };
    if let Ok(c) = fs::canonicalize(&cand) {
        if !c.starts_with(root) {
            return Err(403);
        }
        if let Some(f) = ok(if c.is_dir() { c.join("index.html") } else { c }) {
            return Ok(f);
        }
    }
    ok(root.join("index.html")).ok_or(404)
}

fn pct_decode(s: &str) -> Option<String> {
    let (b, mut out, mut i) = (s.as_bytes(), Vec::with_capacity(s.len()), 0);
    while i < b.len() {
        if b[i] == b'%' {
            let h = (*b.get(i + 1)? as char).to_digit(16)?;
            let l = (*b.get(i + 2)? as char).to_digit(16)?;
            out.push(((h << 4) | l) as u8);
            i += 3;
        } else {
            out.push(b[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

fn mime(p: &Path) -> &'static str {
    let ext = p
        .extension()
        .and_then(|e| e.to_str())
        .map(str::to_ascii_lowercase);
    match ext.as_deref() {
        Some("html" | "htm") => "text/html; charset=utf-8",
        Some("css") => "text/css; charset=utf-8",
        Some("js" | "mjs") => "application/javascript; charset=utf-8",
        Some("json") => "application/json; charset=utf-8",
        Some("svg") => "image/svg+xml",
        Some("png") => "image/png",
        Some("jpg" | "jpeg") => "image/jpeg",
        Some("ico") => "image/x-icon",
        Some("txt") => "text/plain; charset=utf-8",
        Some("wasm") => "application/wasm",
        _ => "application/octet-stream",
    }
}
