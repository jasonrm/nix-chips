use crate::error::{Result, SyncError};
use std::fs;
use std::path::{Path, PathBuf};
use tiny_http::{Header, Method, Response, Server, StatusCode};

pub fn run(root: &Path, bind: &str) -> Result<()> {
    let canon_root = fs::canonicalize(root).map_err(|e| {
        SyncError::new(format!(
            "Failed to resolve static root {}: {}",
            root.display(),
            e
        ))
    })?;
    if !canon_root.is_dir() {
        return Err(SyncError::new(format!(
            "Static root {} is not a directory",
            canon_root.display()
        )));
    }

    let server = Server::http(bind).map_err(|e| {
        SyncError::new(format!("Failed to bind static server on {}: {}", bind, e))
    })?;

    for request in server.incoming_requests() {
        let method = request.method().clone();
        if method != Method::Get && method != Method::Head {
            let resp = Response::from_string("Method Not Allowed\n")
                .with_status_code(StatusCode(405));
            let _ = request.respond(resp);
            continue;
        }

        let is_head = method == Method::Head;
        let url_path = request.url();
        match resolve_request_file(&canon_root, url_path) {
            ResolvedFile::Serve(file_path) => {
                serve_file(request, &file_path, is_head);
            }
            ResolvedFile::Forbidden => {
                let resp =
                    Response::from_string("Forbidden\n").with_status_code(StatusCode(403));
                let _ = request.respond(resp);
            }
            ResolvedFile::NotFound => {
                let resp =
                    Response::from_string("Not Found\n").with_status_code(StatusCode(404));
                let _ = request.respond(resp);
            }
        }
    }

    Ok(())
}

#[derive(Debug, PartialEq, Eq)]
pub enum ResolvedFile {
    Serve(PathBuf),
    Forbidden,
    NotFound,
}

pub fn resolve_request_file(canon_root: &Path, raw_url: &str) -> ResolvedFile {
    let path_only = raw_url
        .split(['?', '#'])
        .next()
        .unwrap_or("/");

    let Ok(decoded) = percent_decode(path_only) else {
        return ResolvedFile::Forbidden;
    };
    if decoded.contains('\0') || decoded.contains('\\') {
        return ResolvedFile::Forbidden;
    }

    let trimmed = decoded.trim_start_matches('/');
    let mut candidate = canon_root.to_path_buf();

    if trimmed.is_empty() {
        candidate.push("index.html");
    } else {
        for seg in trimmed.split('/') {
            if seg.is_empty() || seg == "." {
                continue;
            }
            if seg == ".." {
                return ResolvedFile::Forbidden;
            }
            candidate.push(seg);
        }
    }

    // Check existing ancestor containment first (catches symlink escapes even if target missing).
    if escapes_root(canon_root, &candidate) {
        return ResolvedFile::Forbidden;
    }

    if let Ok(meta) = fs::symlink_metadata(&candidate) {
        let Ok(canon_cand) = fs::canonicalize(&candidate) else {
            return ResolvedFile::NotFound;
        };
        if !canon_cand.starts_with(canon_root) {
            return ResolvedFile::Forbidden;
        }
        if meta.is_dir() || canon_cand.is_dir() {
            let dir_index = canon_cand.join("index.html");
            if let Ok(canon_idx) = fs::canonicalize(&dir_index)
                && canon_idx.starts_with(canon_root)
                && canon_idx.is_file()
            {
                return ResolvedFile::Serve(canon_idx);
            }
        } else if canon_cand.is_file() {
            return ResolvedFile::Serve(canon_cand);
        }
    }

    // SPA /index.html fallback (still verified under canon_root).
    let fallback = canon_root.join("index.html");
    if let Ok(canon_fallback) = fs::canonicalize(&fallback)
        && canon_fallback.starts_with(canon_root)
        && canon_fallback.is_file()
    {
        return ResolvedFile::Serve(canon_fallback);
    }

    ResolvedFile::NotFound
}

fn escapes_root(canon_root: &Path, candidate: &Path) -> bool {
    let mut probe = candidate.to_path_buf();
    loop {
        if fs::symlink_metadata(&probe).is_ok() {
            return match fs::canonicalize(&probe) {
                Ok(c) => !c.starts_with(canon_root),
                Err(_) => true,
            };
        }
        if !probe.pop() {
            return false;
        }
    }
}

fn percent_decode(input: &str) -> std::result::Result<String, ()> {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() {
                return Err(());
            }
            let h1 = (bytes[i + 1] as char).to_digit(16).ok_or(())?;
            let h2 = (bytes[i + 2] as char).to_digit(16).ok_or(())?;
            out.push(((h1 << 4) | h2) as u8);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).map_err(|_| ())
}

pub fn mime_type_for_path(path: &Path) -> &'static str {
    match path
        .extension()
        .and_then(|e| e.to_str())
        .map(|s| s.to_ascii_lowercase())
        .as_deref()
    {
        Some("html" | "htm") => "text/html; charset=utf-8",
        Some("css") => "text/css; charset=utf-8",
        Some("js" | "mjs") => "application/javascript; charset=utf-8",
        Some("json") => "application/json; charset=utf-8",
        Some("svg") => "image/svg+xml",
        Some("png") => "image/png",
        Some("jpg" | "jpeg") => "image/jpeg",
        Some("webp") => "image/webp",
        Some("ico") => "image/x-icon",
        Some("txt") => "text/plain; charset=utf-8",
        Some("wasm") => "application/wasm",
        _ => "application/octet-stream",
    }
}

fn serve_file(request: tiny_http::Request, path: &Path, is_head: bool) {
    let Ok(bytes) = fs::read(path) else {
        let resp = Response::from_string("Not Found\n").with_status_code(StatusCode(404));
        let _ = request.respond(resp);
        return;
    };
    let mime = mime_type_for_path(path);
    let len = bytes.len();
    let content_type = Header::from_bytes(&b"Content-Type"[..], mime.as_bytes()).unwrap();
    if is_head {
        let content_len =
            Header::from_bytes(&b"Content-Length"[..], len.to_string().as_bytes()).unwrap();
        let resp = Response::empty(StatusCode(200))
            .with_header(content_type)
            .with_header(content_len);
        let _ = request.respond(resp);
    } else {
        let resp = Response::from_data(bytes)
            .with_status_code(StatusCode(200))
            .with_header(content_type);
        let _ = request.respond(resp);
    }
}
