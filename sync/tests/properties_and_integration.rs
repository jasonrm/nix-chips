use chips_sync::files::{apply_json_patch, merge_content};
use chips_sync::{dirs, env, files, idea_workspace, retire, safety, serve_static, shims};
use serde_json::{Value, json};
use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use tempfile::TempDir;

fn wr(d: &Path, n: &str, v: Value) -> PathBuf {
    let p = d.join(n);
    fs::write(&p, v.to_string()).unwrap();
    p
}

#[test]
fn dirs_and_shims() {
    let t = TempDir::new().unwrap();
    let (d, p) = (t.path(), |s: &str| t.path().join(s));
    for x in ["p", "o", "b"] {
        fs::create_dir_all(p(x)).unwrap();
    }
    symlink(p("o"), p("p/esc")).unwrap();
    let j1 = json!({"root": p("p"), "directories": [{"path": p("p/sec"), "mode": "0700"}]});
    let j2 = json!({"root": p("p"), "directories": [{"path": p("p/esc/x"), "mode": "0755"}]});
    dirs::run(&wr(d, "d1", j1)).unwrap();
    assert!(fs::metadata(p("p/sec")).unwrap().mode() & 0o777 == 0o700);
    assert!(dirs::run(&wr(d, "d2", j2)).is_err());

    for (f, c) in [("b1", "1"), ("b2", "2"), ("b/u", "u")] {
        fs::write(p(f), c).unwrap();
    }
    let s1 = json!({"binDir": p("b"), "shims": [{"name": "a", "target": p("b1")}, {"name": "b", "target": p("b2")}]});
    let s2 = json!({"binDir": p("b"), "shims": [{"name": "a", "target": p("b1")}]});
    let s3 = json!({"binDir": p("b"), "shims": [{"name": "u", "target": p("b1")}]});
    shims::run(&wr(d, "s1", s1)).unwrap();
    assert_eq!(fs::read_link(p("b/a")).unwrap(), p("b1"));
    shims::run(&wr(d, "s2", s2)).unwrap();
    assert!(!p("b/b").exists() && p("b/u").is_file() && shims::run(&wr(d, "s3", s3)).is_err());
}

#[test]
fn merge_and_patch() {
    let m = |f, a: &[u8], b: &[u8]| merge_content(f, Some(a), b).unwrap();
    let jc = m(
        "jsonc",
        b"// c\n{\"u\":\"http://x/*y*/\",}\n",
        br#"{"a":1}"#,
    );
    assert_eq!(
        serde_json::from_slice::<Value>(&jc).unwrap(),
        json!({"u": "http://x/*y*/", "a": 1})
    );
    let tm = m("toml", b"# h\n[s]\nk = 1\nv = \"a\"\n", b"[s]\nv = \"b\"\n");
    let ts = String::from_utf8(tm.clone()).unwrap();
    assert!(ts.contains("# h") && ts.contains("k = 1") && ts.contains("v = \"b\""));
    assert_eq!(tm, m("toml", &tm, b"[s]\nv = \"b\"\n"));
    let ys = String::from_utf8(m("yaml", b"a:\n  x: 1\n", b"a:\n  y: 2\n")).unwrap();
    assert!(ys.contains("x: 1") && ys.contains("y: 2"));
    let ops = json!([{"op": "add", "path": "/b", "value": 2}]);
    let pt = apply_json_patch(Some(b"{\"a\":1}"), &ops).unwrap();
    assert_eq!(
        serde_json::from_slice::<Value>(&pt).unwrap(),
        json!({"a": 1, "b": 2})
    );
}

#[test]
fn files_and_dir_sync() {
    let t = TempDir::new().unwrap();
    let (d, p) = (t.path(), |s: &str| t.path().join(s));
    for x in ["p", "d", "o", "sk/s1"] {
        fs::create_dir_all(p(x)).unwrap();
    }
    fs::write(p("src"), b"same\n").unwrap();
    fs::set_permissions(p("src"), fs::Permissions::from_mode(0o444)).unwrap();
    symlink(p("src"), p("p/f")).unwrap();
    symlink(p("o"), p("p/esc")).unwrap();
    fs::write(p("sk/s1/SKILL.md"), "v1").unwrap();

    let e1 = json!({"projectDir": p("p"), "dataDir": p("d"), "entries": [{"name": "f", "strategy": "copy", "sourcePath": p("src")}, {"name": "skills", "strategy": "dirSync", "sourcePath": p("sk")}]});
    files::run(&wr(d, "f1", e1), &[]).unwrap();
    assert!(
        !fs::symlink_metadata(p("p/f"))
            .unwrap()
            .file_type()
            .is_symlink()
    );
    fs::write(p("p/skills/u.md"), "u").unwrap();
    fs::remove_dir_all(p("sk/s1")).unwrap();
    let e2 = json!({"projectDir": p("p"), "dataDir": p("d"), "entries": [{"name": "skills", "strategy": "dirSync", "sourcePath": p("sk")}]});
    files::run(&wr(d, "f2", e2), &[]).unwrap();
    assert!(!p("p/skills/s1/SKILL.md").exists() && p("p/skills/u.md").is_file());
    let e3 = json!({"projectDir": p("p"), "dataDir": p("d"), "entries": [{"name": "esc/e", "strategy": "copy", "sourcePath": p("src")}]});
    assert!(files::run(&wr(d, "f3", e3), &[]).is_err() && !p("o/e").exists());
}

#[test]
fn retire_env_idea_static() {
    let t = TempDir::new().unwrap();
    let (d, p) = (t.path(), |s: &str| t.path().join(s));
    let rd = |s: &str| fs::read_to_string(p(s)).unwrap();
    for (f, c) in [
        ("ok", "exact"),
        ("mod", "diff"),
        ("b.env", "A=1\n"),
        ("s.env", "export S=\"x # y\"\n"),
    ] {
        fs::write(p(f), c).unwrap();
    }
    symlink(p("ok"), p("lnk")).unwrap();
    let h = safety::sha256_hex(b"exact");
    let r = json!({"entries": [{"path": p("lnk"), "sha256": h}, {"path": p("mod"), "sha256": h}, {"path": p("ok"), "sha256": h}]});
    retire::run(&wr(d, "r", r)).unwrap();
    assert!(!p("ok").exists() && p("mod").exists() && fs::symlink_metadata(p("lnk")).is_ok());

    let cm = wr(
        d,
        "c",
        json!({"projections": [{"dest": p("o.env"), "basePath": p("b.env"), "bindings": {"OUT": {"source": p("s.env"), "key": "S"}}}]}),
    );
    env::run_compose(&cm).unwrap();
    let m1 = fs::metadata(p("o.env")).unwrap();
    assert!(m1.mode() & 0o777 == 0o600 && rd("o.env").contains("OUT=\"x # y\"\n"));
    env::run_compose(&cm).unwrap();
    assert_eq!(m1.ino(), fs::metadata(p("o.env")).unwrap().ino());
    let k = json!({"collections": [{"name": "s", "path": p("s.env"), "source": "s.age", "exported": true, "requiredKeys": ["S"], "optionalKeyGroups": [["O1", "O2"]]}], "envFiles": [p("s.env")]});
    env::run_check(&wr(d, "k", k)).unwrap();

    fs::write(p("ws.xml"), "<project><component name=\"PhpWorkspaceProjectConfiguration\" interpreter_name=\"Old\"/></project>").unwrap();
    fs::write(p("php.xml"), "<project><component name=\"PhpInterpreters\"><interpreters/></component><component name=\"PhpInterpretersPhpInfoCache\"/></project>").unwrap();
    let i = json!({"workspaceFile": p("ws.xml"), "phpFile": p("php.xml"), "rust": {"stdlibPath": "/nix/std", "toolchainBin": "/nix/bin"}, "php": {"phpBin": "/nix/php", "composerBin": "/nix/c", "phpVersion": "8.4", "interpreterId": "id1", "interpreterName": "NixPHP"}});
    idea_workspace::run(&wr(d, "i", i)).unwrap();
    assert!(rd("ws.xml").contains("/nix/std") && rd("php.xml").contains("/nix/php"));
    assert!(!rd("php.xml").contains("PhpInterpretersPhpInfoCache"));

    for x in ["site", "out"] {
        fs::create_dir_all(p(x)).unwrap();
    }
    for (f, c) in [("site/index.html", "hi"), ("out/sec.txt", "no")] {
        fs::write(p(f), c).unwrap();
    }
    symlink(p("out/sec.txt"), p("site/leak.txt")).unwrap();
    let root = fs::canonicalize(p("site")).unwrap();
    assert_eq!(
        serve_static::resolve_request(&root, "/spa/x"),
        Ok(root.join("index.html"))
    );
    assert_eq!(
        serve_static::resolve_request(&root, "/../out/sec.txt"),
        Err(403)
    );
    assert_eq!(serve_static::resolve_request(&root, "/leak.txt"), Err(403));
}
