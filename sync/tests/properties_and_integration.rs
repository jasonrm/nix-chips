use chips_sync::dirs::{self, DirEntry, DirsManifest};
use chips_sync::env::{
    self, BindingEntry, CollectionCheckEntry, EnvCheckManifest, EnvComposeManifest, ProjectionEntry,
};
use chips_sync::files::{
    self, BackupPolicy, BaseRoot, FileEntry, FilesManifest, Format, OnError,
    Strategy as FileStrategy, apply_json_patch, merge_toml_str, parse_json_or_jsonc,
};
use chips_sync::idea_workspace::{self, IdeaWorkspaceManifest, PhpIdeaConfig, RustIdeaConfig};
use chips_sync::retire::{self, RetireOutcome};
use chips_sync::safety::sha256_hex;
use chips_sync::serve_static::{self, ResolvedFile};
use chips_sync::shims::{self, ShimEntry, ShimsManifest};
use proptest::prelude::*;
use serde_json::json;
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};
use std::path::Path;
use tempfile::TempDir;

fn env_key_strategy() -> impl Strategy<Value = String> {
    "[A-Z][A-Z0-9_]{0,12}".prop_map(|s| s)
}

fn env_rhs_strategy() -> impl Strategy<Value = String> {
    prop_oneof![
        "[a-zA-Z0-9_./:=+-]{1,24}",
        "[a-zA-Z0-9_]{1,8} [a-zA-Z0-9_]{1,8}",
        "\"[a-zA-Z0-9_ #$/:=]{1,16}\"",
        "'[a-zA-Z0-9_ #$/:=]{1,16}'",
    ]
}

fn file_ident_strategy() -> impl Strategy<Value = String> {
    "[a-z][a-z0-9_-]{0,10}"
}

fn copy_entry(name: &str, targets: &[&str], src: &Path) -> FileEntry {
    FileEntry {
        name: name.to_string(),
        base: BaseRoot::Project,
        targets: targets.iter().map(|s| s.to_string()).collect(),
        strategy: FileStrategy::Copy,
        format: Format::Raw,
        source_path: Some(src.to_string_lossy().to_string()),
        patch: None,
        mode: None,
        backup: BackupPolicy::None,
        git_ignore: false,
        on_error: OnError::Fail,
    }
}

fn dir_sync_entry(name: &str, src: &Path) -> FileEntry {
    FileEntry {
        name: name.to_string(),
        base: BaseRoot::Project,
        targets: vec![".".to_string()],
        strategy: FileStrategy::DirSync,
        format: Format::Raw,
        source_path: Some(src.to_string_lossy().to_string()),
        patch: None,
        mode: None,
        backup: BackupPolicy::None,
        git_ignore: false,
        on_error: OnError::Fail,
    }
}

proptest! {
    #[test]
    fn prop_jsonc_strips_comments_and_trailing_commas_preserving_strings(
        k1 in "[a-z]{1,8}",
        k2 in "[a-z]{1,8}",
        val_with_markers in prop_oneof![
            Just("http://example.com/*not-a-comment*/".to_string()),
            Just("a, } // still string".to_string()),
            "[a-zA-Z0-9 _:/.,-]{0,20}",
        ],
        num in -1000i64..1000i64,
        flag in any::<bool>(),
    ) {
        prop_assume!(k1 != k2);
        let expected = json!({
            k1.clone(): val_with_markers.clone(),
            k2.clone(): [num, flag],
        });
        let jsonc = format!(
            "// leading comment\n{{\n  /* block comment */\n  {}: {}, // inline comment\n  {}: [\n    {},\n    {}, /* trailing comma next */\n  ],\n}}\n",
            serde_json::to_string(&k1).unwrap(),
            serde_json::to_string(&val_with_markers).unwrap(),
            serde_json::to_string(&k2).unwrap(),
            num,
            flag,
        );
        let parsed = parse_json_or_jsonc(jsonc.as_bytes(), true).unwrap();
        prop_assert_eq!(parsed, expected);
    }

    #[test]
    fn prop_toml_merge_preserves_comments_and_is_idempotent(
        existing_val in "[a-zA-Z0-9_-]{1,12}",
        overlay_val in "[a-zA-Z0-9_-]{1,12}",
        extra_key in "[a-z]{2,8}",
        extra_val in 0i64..10000i64,
    ) {
        prop_assume!(extra_key != "keep" && extra_key != "override_me");
        let existing = format!(
            "# Top header comment\n[section]\n# Keep this comment\nkeep = {:?}\noverride_me = \"old\"\n",
            existing_val
        );
        let overlay = format!(
            "[section]\noverride_me = {:?}\n{} = {}\n",
            overlay_val, extra_key, extra_val
        );

        let merged_once = merge_toml_str(Some(&existing), &overlay).unwrap();
        let has_keep = merged_once.contains(&format!("keep = {:?}", existing_val));
        let has_override = merged_once.contains(&format!("override_me = {:?}", overlay_val));
        let has_extra = merged_once.contains(&format!("{} = {}", extra_key, extra_val));
        prop_assert!(merged_once.contains("# Top header comment"));
        prop_assert!(merged_once.contains("# Keep this comment"));
        prop_assert!(has_keep);
        prop_assert!(has_override);
        prop_assert!(has_extra);

        let merged_twice = merge_toml_str(Some(&merged_once), &overlay).unwrap();
        prop_assert_eq!(merged_once, merged_twice);
    }

    #[test]
    fn prop_env_compose_copies_rhs_verbatim_and_preserves_mtime_on_noop(
        base_key in env_key_strategy(),
        src_key in env_key_strategy(),
        out_key in env_key_strategy(),
        rhs in env_rhs_strategy(),
        use_export in any::<bool>(),
    ) {
        prop_assume!(base_key != out_key);
        let tmp = TempDir::new().unwrap();
        let base_path = tmp.path().join("base.env");
        let src_path = tmp.path().join("src.env");
        let dest_path = tmp.path().join("out.env");

        fs::write(&base_path, format!("{}=base_val\n", base_key)).unwrap();
        let export_prefix = if use_export { "export " } else { "" };
        fs::write(&src_path, format!("{}{}={}\n", export_prefix, src_key, rhs)).unwrap();

        let mut bindings = BTreeMap::new();
        bindings.insert(
            out_key.clone(),
            BindingEntry {
                source: src_path.to_string_lossy().to_string(),
                key: src_key.clone(),
                optional: false,
                label: None,
            },
        );

        let manifest = EnvComposeManifest {
            projections: vec![ProjectionEntry {
                dest: dest_path.to_string_lossy().to_string(),
                mode: "0600".to_string(),
                base_path: Some(base_path.to_string_lossy().to_string()),
                bindings,
            }],
        };

        env::compose_manifest(&manifest).unwrap();
        let content = fs::read_to_string(&dest_path).unwrap();
        let expected_line = format!("{}={}\n", out_key, rhs);
        let has_base = content.contains(&format!("{}=base_val\n", base_key));
        prop_assert!(content.contains(&expected_line));
        prop_assert!(has_base);

        let meta1 = fs::metadata(&dest_path).unwrap();
        prop_assert_eq!(meta1.mode() & 0o777, 0o600);

        env::compose_manifest(&manifest).unwrap();
        let meta2 = fs::metadata(&dest_path).unwrap();
        prop_assert_eq!(meta1.ino(), meta2.ino());
        prop_assert_eq!(meta1.mtime(), meta2.mtime());
        prop_assert_eq!(meta1.mtime_nsec(), meta2.mtime_nsec());
    }

    #[test]
    fn prop_retire_removes_exact_hash_and_retains_mismatches(
        bytes in proptest::collection::vec(any::<u8>(), 1..256),
        flip_idx in any::<proptest::sample::Index>(),
    ) {
        let tmp = TempDir::new().unwrap();
        let exact_path = tmp.path().join("exact.env");
        let modified_path = tmp.path().join("modified.env");
        let link_path = tmp.path().join("link.env");

        fs::write(&exact_path, &bytes).unwrap();
        let mut altered = bytes.clone();
        let idx = flip_idx.index(altered.len());
        altered[idx] ^= 0x01;
        fs::write(&modified_path, &altered).unwrap();
        symlink(&exact_path, &link_path).unwrap();

        let digest_hex = sha256_hex(&bytes);
        let mut expected = [0u8; 32];
        for i in 0..32 {
            expected[i] = u8::from_str_radix(&digest_hex[i * 2..i * 2 + 2], 16).unwrap();
        }

        prop_assert_eq!(retire::retire_one(&link_path, &expected), RetireOutcome::RetainedMismatch);
        prop_assert!(fs::symlink_metadata(&link_path).is_ok());

        prop_assert_eq!(retire::retire_one(&modified_path, &expected), RetireOutcome::RetainedMismatch);
        prop_assert!(modified_path.exists());

        prop_assert_eq!(retire::retire_one(&exact_path, &expected), RetireOutcome::Removed);
        prop_assert!(!exact_path.exists());
    }

    #[test]
    fn prop_files_symlink_escape_and_protected_roots_rejected(
        sub_name in file_ident_strategy(),
        evil_name in file_ident_strategy(),
    ) {
        let tmp = TempDir::new().unwrap();
        let project_dir = tmp.path().join("project");
        let data_dir = tmp.path().join("data");
        let outside_dir = tmp.path().join("outside");
        let protected_dir = tmp.path().join("protected_claude");
        fs::create_dir_all(&project_dir).unwrap();
        fs::create_dir_all(&data_dir).unwrap();
        fs::create_dir_all(&outside_dir).unwrap();
        fs::create_dir_all(&protected_dir).unwrap();

        symlink(&outside_dir, project_dir.join(&sub_name)).unwrap();

        let src_file = tmp.path().join("src.txt");
        fs::write(&src_file, b"payload\n").unwrap();

        let escape_manifest = FilesManifest {
            project_dir: Some(project_dir.to_string_lossy().to_string()),
            data_dir: data_dir.to_string_lossy().to_string(),
            protected_roots: vec![protected_dir.to_string_lossy().to_string()],
            entries: vec![FileEntry {
                backup: BackupPolicy::DataDir,
                ..copy_entry(&format!("{}/{}.txt", sub_name, evil_name), &["."], &src_file)
            }],
        };
        let evil_out_exists = outside_dir.join(format!("{}.txt", evil_name)).exists();
        prop_assert!(files::run_manifest(&escape_manifest).is_err());
        prop_assert!(!evil_out_exists);

        let link_to_prot = format!("prot_{}", sub_name);
        symlink(&protected_dir, project_dir.join(&link_to_prot)).unwrap();
        let prot_manifest = FilesManifest {
            project_dir: Some(project_dir.to_string_lossy().to_string()),
            data_dir: data_dir.to_string_lossy().to_string(),
            protected_roots: vec![protected_dir.to_string_lossy().to_string()],
            entries: vec![copy_entry(&format!("{}/settings.json", link_to_prot), &["."], &src_file)],
        };
        prop_assert!(files::run_manifest(&prot_manifest).is_err());
        prop_assert!(!protected_dir.join("settings.json").exists());
    }

    #[test]
    fn prop_dir_sync_prunes_deleted_without_clobbering_user_files(
        initial_names in proptest::collection::btree_set(file_ident_strategy(), 1..6),
        keep_mask in proptest::collection::vec(any::<bool>(), 6),
        user_file in file_ident_strategy(),
    ) {
        prop_assume!(!initial_names.contains(&user_file));
        let tmp = TempDir::new().unwrap();
        let project_dir = tmp.path().join("project");
        let data_dir = tmp.path().join("data");
        let src_v1 = tmp.path().join("src_v1");
        let src_v2 = tmp.path().join("src_v2");
        let store_backing = tmp.path().join("store_backing");
        fs::create_dir_all(&project_dir).unwrap();
        fs::create_dir_all(&data_dir).unwrap();
        fs::create_dir_all(&src_v1).unwrap();
        fs::create_dir_all(&src_v2).unwrap();
        fs::create_dir_all(&store_backing).unwrap();

        let names_vec: Vec<String> = initial_names.iter().cloned().collect();
        let mut kept: BTreeSet<String> = BTreeSet::new();
        for (idx, name) in names_vec.iter().enumerate() {
            let backing = store_backing.join(format!("{}.md", name));
            fs::write(&backing, format!("skill {}\n", name)).unwrap();
            symlink(&backing, src_v1.join(format!("{}.md", name))).unwrap();
            if *keep_mask.get(idx).unwrap_or(&false) {
                symlink(&backing, src_v2.join(format!("{}.md", name))).unwrap();
                kept.insert(name.clone());
            }
        }

        let run_dir_sync = |src: &Path| {
            files::run_manifest(&FilesManifest {
                project_dir: Some(project_dir.to_string_lossy().to_string()),
                data_dir: data_dir.to_string_lossy().to_string(),
                protected_roots: vec![],
                entries: vec![dir_sync_entry(".agents/skills", src)],
            })
        };

        run_dir_sync(&src_v1).unwrap();

        let user_path = project_dir.join(".agents/skills").join(format!("{}.md", user_file));
        fs::write(&user_path, b"user custom skill\n").unwrap();

        for name in &names_vec {
            let p = project_dir.join(".agents/skills").join(format!("{}.md", name));
            let meta = fs::symlink_metadata(&p).unwrap();
            prop_assert!(meta.file_type().is_file());
            prop_assert!(!meta.file_type().is_symlink());
        }

        run_dir_sync(&src_v2).unwrap();

        prop_assert!(user_path.exists());
        prop_assert_eq!(fs::read_to_string(&user_path).unwrap(), "user custom skill\n");
        for name in &names_vec {
            let p = project_dir.join(".agents/skills").join(format!("{}.md", name));
            if kept.contains(name) {
                prop_assert!(p.exists());
            } else {
                prop_assert!(!p.exists());
            }
        }
    }

    #[test]
    fn prop_json_patch_object_deep_merge_preserves_siblings(
        existing_val in "[a-z]{1,8}",
        patch_val in "[a-z]{1,8}",
    ) {
        let base = format!("{{ \"untouched\": {:?}, \"nested\": {{ \"keep\": 1 }} }}", existing_val);
        let patch = json!({ "nested": { "added": patch_val } });
        let out_bytes = apply_json_patch(Some(base.as_bytes()), &patch).unwrap();
        let parsed: serde_json::Value = serde_json::from_slice(&out_bytes).unwrap();
        prop_assert_eq!(parsed["untouched"].clone(), json!(existing_val));
        prop_assert_eq!(parsed["nested"]["keep"].clone(), json!(1));
        prop_assert_eq!(parsed["nested"]["added"].clone(), json!(patch_val));
    }
}

#[test]
fn test_jsonc_root_array_merge_and_rfc6902_patch() {
    let tmp = TempDir::new().unwrap();
    let project_dir = tmp.path().join("project");
    let data_dir = tmp.path().join("data");
    fs::create_dir_all(&project_dir).unwrap();
    fs::create_dir_all(&data_dir).unwrap();

    let zed_dir = project_dir.join(".zed");
    fs::create_dir_all(&zed_dir).unwrap();
    fs::write(
        zed_dir.join("tasks.json"),
        "// user comment\n[{\"label\": \"old\"},]\n",
    )
    .unwrap();

    let src_tasks = tmp.path().join("tasks.json");
    fs::write(
        &src_tasks,
        "[{\"label\": \"build\", \"command\": \"cargo build\"}]\n",
    )
    .unwrap();

    let mcp_path = project_dir.join(".claude.json");
    fs::write(&mcp_path, "{\"existing\": true, \"items\": [1, 2]}\n").unwrap();

    files::run_manifest(&FilesManifest {
        project_dir: Some(project_dir.to_string_lossy().to_string()),
        data_dir: data_dir.to_string_lossy().to_string(),
        protected_roots: vec![],
        entries: vec![
            FileEntry {
                name: ".zed/tasks.json".to_string(),
                base: BaseRoot::Project,
                targets: vec![".".to_string()],
                strategy: FileStrategy::Merge,
                format: Format::Jsonc,
                source_path: Some(src_tasks.to_string_lossy().to_string()),
                patch: None,
                mode: None,
                backup: BackupPolicy::DataDir,
                git_ignore: false,
                on_error: OnError::Fail,
            },
            FileEntry {
                name: ".claude.json".to_string(),
                base: BaseRoot::Project,
                targets: vec![".".to_string()],
                strategy: FileStrategy::JsonPatch,
                format: Format::Json,
                source_path: None,
                patch: Some(json!([
                    { "op": "replace", "path": "/items/1", "value": 99 },
                    { "op": "add", "path": "/added", "value": "ok" }
                ])),
                mode: Some("0600".to_string()),
                backup: BackupPolicy::None,
                git_ignore: false,
                on_error: OnError::Fail,
            },
        ],
    })
    .unwrap();

    let tasks_val: serde_json::Value =
        serde_json::from_str(&fs::read_to_string(zed_dir.join("tasks.json")).unwrap()).unwrap();
    assert_eq!(
        tasks_val,
        json!([{"label": "build", "command": "cargo build"}])
    );

    let mcp_val: serde_json::Value =
        serde_json::from_str(&fs::read_to_string(&mcp_path).unwrap()).unwrap();
    assert_eq!(
        mcp_val,
        json!({"existing": true, "items": [1, 99], "added": "ok"})
    );
    assert_eq!(fs::metadata(&mcp_path).unwrap().mode() & 0o777, 0o600);
}

#[test]
fn test_copy_replaces_readonly_store_symlink_even_when_bytes_match() {
    let tmp = TempDir::new().unwrap();
    let project_dir = tmp.path().join("project");
    let data_dir = tmp.path().join("data");
    fs::create_dir_all(&project_dir).unwrap();
    fs::create_dir_all(&data_dir).unwrap();

    let store_src = tmp.path().join("store_file.txt");
    fs::write(&store_src, b"same-content\n").unwrap();
    fs::set_permissions(&store_src, fs::Permissions::from_mode(0o444)).unwrap();

    let dest = project_dir.join("config.txt");
    symlink(&store_src, &dest).unwrap();
    assert!(fs::symlink_metadata(&dest).unwrap().file_type().is_symlink());

    files::run_manifest(&FilesManifest {
        project_dir: Some(project_dir.to_string_lossy().to_string()),
        data_dir: data_dir.to_string_lossy().to_string(),
        protected_roots: vec![],
        entries: vec![FileEntry {
            backup: BackupPolicy::DataDir,
            ..copy_entry("config.txt", &["."], &store_src)
        }],
    })
    .unwrap();

    let meta = fs::symlink_metadata(&dest).unwrap();
    assert!(!meta.file_type().is_symlink());
    assert!(meta.file_type().is_file());
    assert_eq!(meta.mode() & 0o200, 0o200);
    assert_eq!(fs::read(&dest).unwrap(), b"same-content\n");
}

#[test]
fn test_dirs_and_shims_lifecycle() {
    let tmp = TempDir::new().unwrap();
    let root = tmp.path().join("proj");
    fs::create_dir_all(&root).unwrap();

    dirs::run_manifest(&DirsManifest {
        directories: vec![DirEntry {
            path: root.join("secrets").to_string_lossy().to_string(),
            mode: "0700".to_string(),
        }],
        root: Some(root.to_string_lossy().to_string()),
        protected_roots: vec![],
    })
    .unwrap();

    let sec_meta = fs::metadata(root.join("secrets")).unwrap();
    assert_eq!(sec_meta.mode() & 0o777, 0o700);

    let bin_dir = root.join("bin");
    fs::create_dir_all(&bin_dir).unwrap();
    let user_file = bin_dir.join("user-script");
    fs::write(&user_file, b"#!/bin/sh\n").unwrap();

    let tool_a = tmp.path().join("tool_a");
    let tool_b = tmp.path().join("tool_b");
    fs::write(&tool_a, b"a").unwrap();
    fs::write(&tool_b, b"b").unwrap();

    shims::run_manifest(&ShimsManifest {
        bin_dir: bin_dir.to_string_lossy().to_string(),
        shims: vec![
            ShimEntry {
                name: "a".to_string(),
                target: tool_a.to_string_lossy().to_string(),
            },
            ShimEntry {
                name: "b".to_string(),
                target: tool_b.to_string_lossy().to_string(),
            },
        ],
        protected_roots: vec![],
    })
    .unwrap();

    assert_eq!(fs::read_link(bin_dir.join("a")).unwrap(), tool_a);
    assert_eq!(fs::read_link(bin_dir.join("b")).unwrap(), tool_b);

    shims::run_manifest(&ShimsManifest {
        bin_dir: bin_dir.to_string_lossy().to_string(),
        shims: vec![ShimEntry {
            name: "a".to_string(),
            target: tool_a.to_string_lossy().to_string(),
        }],
        protected_roots: vec![],
    })
    .unwrap();

    assert!(fs::symlink_metadata(bin_dir.join("a")).is_ok());
    assert!(fs::symlink_metadata(bin_dir.join("b")).is_err());
    assert!(user_file.exists());
}

#[test]
fn test_env_check_optional_groups_and_collisions() {
    let tmp = TempDir::new().unwrap();
    let app_env = tmp.path().join("app.env");
    let extra_env = tmp.path().join("extra.env");

    fs::write(&app_env, "DB_PASS=secret\nSTRIPE_KEY=pk_123\n").unwrap();
    fs::write(&extra_env, "DB_PASS=conflict\n").unwrap();

    let diag = env::diagnose_env_check(&EnvCheckManifest {
        collections: vec![CollectionCheckEntry {
            name: "app".to_string(),
            path: app_env.to_string_lossy().to_string(),
            source: "secrets/app.env.age".to_string(),
            exported: true,
            required_keys: vec!["DB_PASS".to_string()],
            optional_key_groups: vec![
                vec!["STRIPE_KEY".to_string(), "STRIPE_SECRET".to_string()],
                vec!["OPT_A".to_string(), "OPT_B".to_string()],
            ],
        }],
        env_files: vec![
            app_env.to_string_lossy().to_string(),
            extra_env.to_string_lossy().to_string(),
        ],
    });

    assert_eq!(diag.warnings.len(), 1);
    assert!(diag.warnings[0].contains("STRIPE_SECRET"));
    assert!(!diag.warnings[0].contains("OPT_A"));
    assert_eq!(diag.errors.len(), 1);
    assert!(diag.errors[0].contains("DB_PASS"));
}

#[test]
fn test_idea_workspace_updates_rust_and_php_and_noop_if_missing() {
    let tmp = TempDir::new().unwrap();
    let ws = tmp.path().join(".idea/workspace.xml");
    let php_xml = tmp.path().join(".idea/php.xml");

    idea_workspace::run_manifest(&IdeaWorkspaceManifest {
        workspace_file: ws.to_string_lossy().to_string(),
        php_file: None,
        rust: Some(RustIdeaConfig {
            stdlib_path: "/nix/store/rust-std".to_string(),
            toolchain_bin: "/nix/store/rust/bin".to_string(),
        }),
        php: None,
    })
    .unwrap();
    assert!(!ws.exists());

    fs::create_dir_all(ws.parent().unwrap()).unwrap();
    fs::write(
        &ws,
        r#"<?xml version="1.0" encoding="UTF-8"?>
<project version="4">
  <component name="PhpWorkspaceProjectConfiguration" interpreter_name="Old" />
  <component name="ComposerSettings">
    <execution>
      <executable path="/old/composer" />
    </execution>
  </component>
</project>
"#,
    )
    .unwrap();
    fs::write(
        &php_xml,
        r#"<?xml version="1.0" encoding="UTF-8"?>
<project version="4">
  <component name="PhpInterpreters">
    <interpreters>
      <interpreter id="old" name="Old" home="/old/php" />
    </interpreters>
  </component>
  <component name="PhpInterpretersPhpInfoCache" />
</project>
"#,
    )
    .unwrap();

    idea_workspace::run_manifest(&IdeaWorkspaceManifest {
        workspace_file: ws.to_string_lossy().to_string(),
        php_file: Some(php_xml.to_string_lossy().to_string()),
        rust: Some(RustIdeaConfig {
            stdlib_path: "/nix/store/rust-std".to_string(),
            toolchain_bin: "/nix/store/rust/bin".to_string(),
        }),
        php: Some(PhpIdeaConfig {
            php_bin: "/nix/store/php/bin/php".to_string(),
            composer_bin: "/nix/store/composer/bin/composer".to_string(),
            php_version: "8.4.1".to_string(),
            interpreter_id: "11111111-2222-3333-4444-555555555555".to_string(),
            interpreter_name: "Project PHP 8.4.1".to_string(),
        }),
    })
    .unwrap();

    let ws_out = fs::read_to_string(&ws).unwrap();
    assert!(ws_out.contains("explicitPathToStdlib"));
    assert!(ws_out.contains("/nix/store/rust-std"));
    assert!(ws_out.contains("/nix/store/rust/bin"));
    assert!(ws_out.contains("Project PHP 8.4.1"));
    assert!(ws_out.contains("/nix/store/composer/bin/composer"));

    let php_out = fs::read_to_string(&php_xml).unwrap();
    assert!(php_out.contains("/nix/store/php/bin/php"));
    assert!(!php_out.contains("PhpInterpretersPhpInfoCache"));
}

#[test]
fn test_serve_static_containment_and_fallback() {
    let tmp = TempDir::new().unwrap();
    let root = tmp.path().join("site");
    let secret = tmp.path().join("secret.txt");
    fs::create_dir_all(&root).unwrap();
    fs::write(root.join("index.html"), "<html>ok</html>").unwrap();
    fs::write(root.join("config.json"), "{\"ok\":true}").unwrap();
    fs::write(&secret, "top-secret").unwrap();
    symlink(&secret, root.join("leak.txt")).unwrap();

    let canon_root = fs::canonicalize(&root).unwrap();
    assert_eq!(
        serve_static::resolve_request_file(&canon_root, "/config.json"),
        ResolvedFile::Serve(canon_root.join("config.json"))
    );
    assert_eq!(
        serve_static::resolve_request_file(&canon_root, "/missing/spa/route"),
        ResolvedFile::Serve(canon_root.join("index.html"))
    );
    assert_eq!(
        serve_static::resolve_request_file(&canon_root, "/../secret.txt"),
        ResolvedFile::Forbidden
    );
    assert_eq!(
        serve_static::resolve_request_file(&canon_root, "/%2e%2e/secret.txt"),
        ResolvedFile::Forbidden
    );
    assert_eq!(
        serve_static::resolve_request_file(&canon_root, "/leak.txt"),
        ResolvedFile::Forbidden
    );
}

#[test]
fn test_files_escape_and_destination_safety() {
    let tmp = TempDir::new().unwrap();
    let project_dir = tmp.path().join("project");
    let data_dir = tmp.path().join("data");
    let outside_dir = tmp.path().join("outside");
    let protected_dir = project_dir.join("protected");
    fs::create_dir_all(&project_dir).unwrap();
    fs::create_dir_all(&data_dir).unwrap();
    fs::create_dir_all(&outside_dir).unwrap();
    fs::create_dir_all(&protected_dir).unwrap();

    let src_file = tmp.path().join("src.json");
    fs::write(&src_file, b"{\"managed\":true}\n").unwrap();
    let outside_secret = outside_dir.join("secret.json");
    fs::write(&outside_secret, b"{\"leaked\":1}\n").unwrap();

    symlink(&outside_dir, project_dir.join("sub")).unwrap();
    symlink(&outside_secret, project_dir.join("dest_link.json")).unwrap();
    let ordinary_dir = project_dir.join("ordinary");
    fs::create_dir_all(&ordinary_dir).unwrap();
    symlink(&ordinary_dir, protected_dir.join("redirect")).unwrap();

    let run_single = |entry: FileEntry, roots: Vec<String>| {
        files::run_manifest(&FilesManifest {
            project_dir: Some(project_dir.to_string_lossy().to_string()),
            data_dir: data_dir.to_string_lossy().to_string(),
            protected_roots: roots,
            entries: vec![entry],
        })
    };

    // Symlinked target directory escaping project_dir
    assert!(run_single(copy_entry("escaped.txt", &["sub"], &src_file), vec![]).is_err());
    assert!(!outside_dir.join("escaped.txt").exists());

    // Merge on symlinked destination escaping project_dir must not read/overwrite external file
    assert!(run_single(
        FileEntry {
            strategy: FileStrategy::Merge,
            format: Format::Json,
            ..copy_entry("dest_link.json", &["."], &src_file)
        },
        vec![],
    )
    .is_err());

    // Directory-shaped destinations ending with `/` or `/.`
    for bad in ["generated/", "generated/."] {
        assert!(run_single(copy_entry(bad, &["."], &src_file), vec![]).is_err());
        assert!(!project_dir.join("generated").exists());
    }

    // Traversing through protected directory via outward symlink
    assert!(run_single(
        copy_entry("protected/redirect/out.json", &["."], &src_file),
        vec![protected_dir.to_string_lossy().to_string()],
    )
    .is_err());
    assert!(!ordinary_dir.join("out.json").exists());
}

#[test]
fn test_dir_sync_migration_and_manifest_safety() {
    let tmp = TempDir::new().unwrap();
    let project_dir = tmp.path().join("project");
    let data_dir = tmp.path().join("data");
    let legacy_target = tmp.path().join("external/legacy");
    let src_dir = tmp.path().join("src_dir");
    let outside_sentinel = tmp.path().join("outside_sentinel.txt");
    fs::create_dir_all(&project_dir).unwrap();
    fs::create_dir_all(&data_dir).unwrap();
    fs::create_dir_all(&legacy_target).unwrap();
    fs::create_dir_all(&src_dir).unwrap();
    fs::write(legacy_target.join("legacy.txt"), b"legacy\n").unwrap();
    fs::write(src_dir.join("skill.md"), b"# Skill\n").unwrap();
    fs::write(&outside_sentinel, b"keep-me\n").unwrap();

    let dest = project_dir.join("skills");
    symlink(&legacy_target, &dest).unwrap();

    let run_dir_sync = |src: &Path| {
        files::run_manifest(&FilesManifest {
            project_dir: Some(project_dir.to_string_lossy().to_string()),
            data_dir: data_dir.to_string_lossy().to_string(),
            protected_roots: vec![],
            entries: vec![dir_sync_entry("skills", src)],
        })
    };

    // Invalid source filename containing `\` fails before removing legacy symlink
    let bad_src = tmp.path().join("bad_src");
    fs::create_dir_all(&bad_src).unwrap();
    fs::write(bad_src.join(r"..\escape.txt"), b"bad\n").unwrap();
    assert!(run_dir_sync(&bad_src).is_err());
    assert!(fs::symlink_metadata(&dest).unwrap().file_type().is_symlink());

    // Valid source migrates legacy external symlink cleanly while leaving external dir untouched
    run_dir_sync(&src_dir).unwrap();
    assert!(!fs::symlink_metadata(&dest).unwrap().file_type().is_symlink());
    assert_eq!(fs::read(dest.join("skill.md")).unwrap(), b"# Skill\n");
    assert_eq!(fs::read(legacy_target.join("legacy.txt")).unwrap(), b"legacy\n");

    // Malformed prune manifest paths (relative escape or absolute) must be rejected without deleting sentinel
    let canon_dest = fs::canonicalize(&dest).unwrap();
    let key = sha256_hex(canon_dest.to_string_lossy().as_bytes());
    let manifest_path = data_dir.join("manifests").join(format!("{key}.json"));
    let tampered = json!({
        "dest": canon_dest.to_string_lossy(),
        "files": { "../../outside_sentinel.txt": sha256_hex(b"keep-me\n") }
    });
    fs::write(&manifest_path, tampered.to_string()).unwrap();

    assert!(run_dir_sync(&src_dir).is_err());
    assert_eq!(fs::read(&outside_sentinel).unwrap(), b"keep-me\n");
}

#[test]
fn test_env_compose_and_shims_safety() {
    let tmp = TempDir::new().unwrap();
    let src_env = tmp.path().join("src.env");
    fs::write(&src_env, b"TOKEN=secret\n").unwrap();

    let make_bindings = || {
        let mut bindings = BTreeMap::new();
        bindings.insert(
            "TOKEN".to_string(),
            BindingEntry {
                source: src_env.to_string_lossy().to_string(),
                key: "TOKEN".to_string(),
                optional: false,
                label: None,
            },
        );
        bindings
    };

    // Dangling parent symlink & trailing `/` & Unix socket destination rejected
    let absent = tmp.path().join("absent");
    let dangling = tmp.path().join("dangling");
    symlink(&absent, &dangling).unwrap();
    assert!(
        env::compose_manifest(&EnvComposeManifest {
            projections: vec![ProjectionEntry {
                dest: dangling.join("app.env").to_string_lossy().to_string(),
                mode: "0600".to_string(),
                base_path: None,
                bindings: make_bindings(),
            }],
        })
        .is_err()
    );
    assert!(!absent.exists());

    assert!(
        env::compose_manifest(&EnvComposeManifest {
            projections: vec![ProjectionEntry {
                dest: format!("{}/generated/", tmp.path().display()),
                mode: "0600".to_string(),
                base_path: None,
                bindings: make_bindings(),
            }],
        })
        .is_err()
    );
    assert!(!tmp.path().join("generated").exists());

    let sock_path = tmp.path().join("app.sock");
    let _listener = std::os::unix::net::UnixListener::bind(&sock_path).unwrap();
    let untouched = tmp.path().join("keep.env");
    fs::write(&untouched, b"KEEP=1\n").unwrap();
    assert!(
        env::compose_manifest(&EnvComposeManifest {
            projections: vec![
                ProjectionEntry {
                    dest: untouched.to_string_lossy().to_string(),
                    mode: "0600".to_string(),
                    base_path: None,
                    bindings: make_bindings(),
                },
                ProjectionEntry {
                    dest: sock_path.to_string_lossy().to_string(),
                    mode: "0600".to_string(),
                    base_path: None,
                    bindings: make_bindings(),
                },
            ],
        })
        .is_err()
    );
    assert_eq!(fs::read(&untouched).unwrap(), b"KEEP=1\n");

    // Shims: symlinked binDir, reserved manifest name, and protected target rejected
    let ext_bin = tmp.path().join("ext_bin");
    fs::create_dir_all(&ext_bin).unwrap();
    let link_bin = tmp.path().join("link_bin");
    symlink(&ext_bin, &link_bin).unwrap();
    let exe = tmp.path().join("exe");
    fs::write(&exe, b"#!/bin/sh\n").unwrap();

    assert!(
        shims::run_manifest(&ShimsManifest {
            bin_dir: link_bin.to_string_lossy().to_string(),
            shims: vec![ShimEntry {
                name: "tool".to_string(),
                target: exe.to_string_lossy().to_string(),
            }],
            protected_roots: vec![],
        })
        .is_err()
    );
    assert!(fs::read_dir(&ext_bin).unwrap().next().is_none());

    let real_bin = tmp.path().join("real_bin");
    fs::create_dir_all(&real_bin).unwrap();
    assert!(
        shims::run_manifest(&ShimsManifest {
            bin_dir: real_bin.to_string_lossy().to_string(),
            shims: vec![ShimEntry {
                name: ".CHIPS-SHIMS-MANIFEST".to_string(),
                target: exe.to_string_lossy().to_string(),
            }],
            protected_roots: vec![],
        })
        .is_err()
    );

    let prot_dir = tmp.path().join("prot_exec_dir");
    fs::create_dir_all(&prot_dir).unwrap();
    let prot_exe = prot_dir.join("secret_exe");
    fs::write(&prot_exe, b"#!/bin/sh\n").unwrap();
    assert!(
        shims::run_manifest(&ShimsManifest {
            bin_dir: real_bin.to_string_lossy().to_string(),
            shims: vec![ShimEntry {
                name: "tool".to_string(),
                target: prot_exe.to_string_lossy().to_string(),
            }],
            protected_roots: vec![prot_dir.to_string_lossy().to_string()],
        })
        .is_err()
    );
}
