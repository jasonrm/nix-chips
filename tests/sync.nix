{
  pkgs ? let
    fl = builtins.getFlake ("path:" + toString ../.);
  in
    fl.inputs.nixpkgs.legacyPackages.${builtins.currentSystem},
  ...
}: let
  inherit (pkgs) lib;
  chipsSync = pkgs.callPackage ../sync {};

  evalWithSync = extraModule: let
    pkgsWithSync = pkgs.extend (_: _: {chips-sync = chipsSync;});
    raw = lib.evalModules {
      specialArgs = {
        pkgs = pkgsWithSync;
        system = pkgs.stdenv.hostPlatform.system;
        chips = ../.;
        inputs = {};
      };
      modules = [
        (pkgs.path + "/lib/modules/generic/assertions.nix")
        (pkgs.path + "/lib/modules/generic/meta-maintainers.nix")
        ../modules/chips/config/dir.nix
        ../modules/chips/config/shell.nix
        ../modules/chips/config/directories.nix
        ../modules/chips/config/shims.nix
        ../modules/chips/config/files.nix
        ../modules/chips/config/secrets.nix
        extraModule
      ];
    };
    failed = map (a: a.message) (builtins.filter (a: !a.assertion) raw.config.assertions);
  in
    if failed != []
    then throw "Failed assertions: ${lib.concatStringsSep "; " failed}"
    else raw.config;

  dummySecretRoot = pkgs.runCommand "dummy-secret-root" {} ''
    mkdir -p "$out/secrets/shared" "$out/secrets/local"
    printf 'AGE-CIPHERTEXT-DB\n' > "$out/secrets/shared/db.env.age"
    printf 'AGE-CIPHERTEXT-APP\n' > "$out/secrets/local/app.env.age"
  '';

  dummySkillsTree = pkgs.linkFarm "dummy-skills-tree" [
    {
      name = "alpha/SKILL.md";
      path = pkgs.writeText "alpha-skill.md" "# Alpha\n";
    }
  ];

  positiveCfg = evalWithSync {
    dir.project = "/tmp/chips-sync-eval-project";
    project.directories."/tmp/chips-sync-eval-project/custom" = {mode = "0750";};
    project.shims.hello = pkgs.hello;
    project.files = {
      "hello.txt" = {
        strategy = "copy";
        text = "hello\n";
      };
      ".zed/settings.json" = {
        strategy = "merge";
        format = "jsonc";
        text = ''{"tab_size": 2}'';
        gitIgnore = true;
      };
      ".claude.json" = {
        base = "data";
        strategy = "jsonPatch";
        patch = {mcpServers.demo.command = "demo";};
        mode = "0600";
        onError = "warn";
      };
      ".agents/skills" = {
        strategy = "dirSync";
        source = dummySkillsTree;
      };
    };
    project.retireFiles = [
      {
        path = "/tmp/chips-sync-eval-project/obsolete.env";
        sha256 = "0000000000000000000000000000000000000000000000000000000000000000";
      }
    ];
    secrets = {
      enable = true;
      sources = {
        shared = dummySecretRoot;
      };
      decryptCommand = "cp";
      collections = {
        db = {
          source = "secrets/shared/db.env.age";
          export = true;
          requiredKeys = ["DB_PASS"];
        };
        app = {
          source = "secrets/local/app.env.age";
          export = false;
          requiredKeys = ["APP_KEY"];
          optionalKeyGroups = [["OPT_1" "OPT_2"]];
        };
      };
      composedEnv.backend = {
        dest = "/tmp/chips-sync-eval-project/.env";
        baseFile = "app";
        bindings = {
          DB_PASSWORD = {
            from = "db";
            key = "DB_PASS";
          };
          OPT_TOKEN = {
            from = "app";
            key = "OPT_1";
            optional = true;
          };
        };
      };
    };
  };

  # Negative assertion probes
  negAbsFile = builtins.tryEval (builtins.seq
    (evalWithSync {
      dir.project = "/tmp/p";
      project.files."/etc/passwd" = {
        strategy = "copy";
        text = "x";
      };
    }).devShell.hooks
    true);

  negDotDotFile = builtins.tryEval (builtins.seq
    (evalWithSync {
      dir.project = "/tmp/p";
      project.files."../escape.txt" = {
        strategy = "copy";
        text = "x";
      };
    }).devShell.hooks
    true);

  negPatchNull = builtins.tryEval (builtins.seq
    (evalWithSync {
      dir.project = "/tmp/p";
      project.files."a.json" = {
        strategy = "jsonPatch";
      };
    }).devShell.hooks
    true);

  negBaseConflict = builtins.tryEval (builtins.seq
    (evalWithSync {
      dir.project = "/tmp/p";
      secrets = {
        enable = true;
        sources.root = dummySecretRoot;
        collections.db.source = "secrets/shared/db.env.age";
        composedEnv.bad = {
          dest = "/tmp/p/.env";
          baseFile = "db";
          basePath = pkgs.writeText "base" "A=1\n";
        };
      };
    }).devShell.hooks
    true);

  negExportKeyCollision = builtins.tryEval (builtins.seq
    (evalWithSync {
      dir.project = "/tmp/p";
      secrets = {
        enable = true;
        sources.root = dummySecretRoot;
        collections = {
          c1 = {
            source = "secrets/shared/db.env.age";
            export = true;
            requiredKeys = ["SHARED_KEY"];
          };
          c2 = {
            source = "secrets/local/app.env.age";
            export = true;
            requiredKeys = ["SHARED_KEY"];
          };
        };
      };
    }).devShell.hooks
    true);

  evalChecksOk = assert !negAbsFile.success;
  assert !negDotDotFile.success;
  assert !negPatchNull.success;
  assert !negBaseConflict.success;
  assert !negExportKeyCollision.success;
  assert positiveCfg.devShell.hooks.chips-dirs.phase == "dirs";
  assert positiveCfg.devShell.hooks.chips-shims.phase == "files";
  assert positiveCfg.devShell.hooks.chips-files.phase == "files";
  assert positiveCfg.devShell.hooks.chips-files.after == ["chips-shims"];
  assert positiveCfg.devShell.hooks.chips-retire.onError == "warn";
  assert positiveCfg.devShell.hooks.secrets-decrypt.phase == "secrets";
  assert positiveCfg.devShell.hooks.secrets-compose.phase == "secrets";
  assert positiveCfg.devShell.hooks.secrets-check.phase == "secrets";
  assert positiveCfg.devShell.hooks.secrets-activate.phase == "activate";
  assert lib.all (p: !(lib.hasPrefix "/nix/store/" p)) positiveCfg.devShell.hooks.secrets-compose.when.watchFiles; true;

  dummySourceTree = positiveCfg.secrets.sourceTree;
in
  assert evalChecksOk;
    pkgs.runCommand "chips-sync-integration-test" {
      nativeBuildInputs = [
        chipsSync
        pkgs.curl
        pkgs.git
        pkgs.jq
        pkgs.coreutils
      ];
    } ''
      set -euo pipefail

      work="$TMPDIR/work"
      mkdir -p "$work/proj" "$work/data" "$work/home/.claude" "$work/outside"
      export HOME="$work/home"

      # Verify secrets.sourceTree materialized relative paths
      test -f "${dummySourceTree}/secrets/shared/db.env.age"
      test -f "${dummySourceTree}/secrets/local/app.env.age"

      # 1. dirs
      cat > "$work/dirs.json" <<EOF
      {
        "root": "$work/proj",
        "directories": [
          { "path": "$work/proj/sec", "mode": "0700" },
          { "path": "$work/proj/sub/dir", "mode": "0755" }
        ]
      }
      EOF
      chips-sync dirs --manifest "$work/dirs.json"
      test -d "$work/proj/sec"
      test -d "$work/proj/sub/dir"
      ln -s "$work/outside" "$work/proj/badlink"
      cat > "$work/dirs-bad.json" <<EOF
      {
        "root": "$work/proj",
        "directories": [
          { "path": "$work/proj/badlink/inner", "mode": "0755" }
        ]
      }
      EOF
      if chips-sync dirs --manifest "$work/dirs-bad.json" 2>/dev/null; then
        echo "Expected dirs to reject symlinked component" >&2
        exit 1
      fi

      # 2. shims
      printf '#!/bin/sh\necho one\n' > "$work/bin1"
      printf '#!/bin/sh\necho two\n' > "$work/bin2"
      chmod +x "$work/bin1" "$work/bin2"
      mkdir -p "$work/data/bin"
      printf 'keep-me\n' > "$work/data/bin/user-tool"
      cat > "$work/shims1.json" <<EOF
      {
        "binDir": "$work/data/bin",
        "shims": [
          { "name": "one", "target": "$work/bin1" },
          { "name": "two", "target": "$work/bin2" }
        ]
      }
      EOF
      chips-sync shims --manifest "$work/shims1.json"
      test "$(readlink "$work/data/bin/one")" = "$work/bin1"
      test "$(readlink "$work/data/bin/two")" = "$work/bin2"
      cat > "$work/shims2.json" <<EOF
      {
        "binDir": "$work/data/bin",
        "shims": [
          { "name": "one", "target": "$work/bin1" }
        ]
      }
      EOF
      chips-sync shims --manifest "$work/shims2.json"
      test -L "$work/data/bin/one"
      test ! -e "$work/data/bin/two"
      test -f "$work/data/bin/user-tool"

      # 3. files (gitIgnore, jsonc, toml, yaml, jsonPatch, copy over store symlink, dirSync, protectedRoots)
      git -C "$work/proj" init -q
      printf 'hello-store\n' > "$work/store-copy.txt"
      chmod 0444 "$work/store-copy.txt"
      ln -s "$work/store-copy.txt" "$work/proj/copied.txt"
      printf '{\n  // user comment\n  "user": true,\n}\n' > "$work/proj/settings.json"
      printf '{"tab_size": 2, "nested": {"a": 1}}\n' > "$work/overlay.json"
      printf '# keep comment\n[app]\n# key comment\nkeep = "yes"\nreplace = "old"\n' > "$work/proj/app.toml"
      printf '[app]\nreplace = "new"\nadded = 42\n' > "$work/overlay.toml"
      printf 'a:\n  x: 1\n' > "$work/proj/cfg.yaml"
      printf 'a:\n  y: 2\n' > "$work/overlay.yaml"
      mkdir -p "$work/skills-src/s1"
      printf '# Skill 1\n' > "$work/skills-src/s1/SKILL.md"
      ln -s "$work/home/.claude" "$work/proj/claude-escape"

      cat > "$work/files.json" <<EOF
      {
        "projectDir": "$work/proj",
        "dataDir": "$work/data",
        "protectedRoots": ["$work/home/.claude", "$work/home/.claude.json"],
        "entries": [
          {
            "name": "copied.txt",
            "base": "project",
            "targets": ["."],
            "strategy": "copy",
            "format": "raw",
            "sourcePath": "$work/store-copy.txt",
            "patch": null,
            "mode": null,
            "backup": "dataDir",
            "gitIgnore": true,
            "onError": "fail"
          },
          {
            "name": "settings.json",
            "base": "project",
            "targets": ["."],
            "strategy": "merge",
            "format": "jsonc",
            "sourcePath": "$work/overlay.json",
            "patch": null,
            "mode": null,
            "backup": "dataDir",
            "gitIgnore": false,
            "onError": "fail"
          },
          {
            "name": "app.toml",
            "base": "project",
            "targets": ["."],
            "strategy": "merge",
            "format": "toml",
            "sourcePath": "$work/overlay.toml",
            "patch": null,
            "mode": null,
            "backup": "dataDir",
            "gitIgnore": false,
            "onError": "fail"
          },
          {
            "name": "cfg.yaml",
            "base": "project",
            "targets": ["."],
            "strategy": "merge",
            "format": "yaml",
            "sourcePath": "$work/overlay.yaml",
            "patch": null,
            "mode": null,
            "backup": "dataDir",
            "gitIgnore": false,
            "onError": "fail"
          },
          {
            "name": "patched.json",
            "base": "data",
            "targets": ["."],
            "strategy": "jsonPatch",
            "format": "json",
            "sourcePath": null,
            "patch": {"mcp": {"enabled": true}},
            "mode": "0600",
            "backup": "none",
            "gitIgnore": false,
            "onError": "fail"
          },
          {
            "name": ".agents/skills",
            "base": "project",
            "targets": ["."],
            "strategy": "dirSync",
            "format": "raw",
            "sourcePath": "$work/skills-src",
            "patch": null,
            "mode": null,
            "backup": "none",
            "gitIgnore": false,
            "onError": "fail"
          },
          {
            "name": "claude-escape/evil.json",
            "base": "project",
            "targets": ["."],
            "strategy": "copy",
            "format": "raw",
            "sourcePath": "$work/store-copy.txt",
            "patch": null,
            "mode": null,
            "backup": "none",
            "gitIgnore": false,
            "onError": "warn"
          }
        ]
      }
      EOF
      chips-sync files --manifest "$work/files.json"
      test ! -L "$work/proj/copied.txt"
      test -w "$work/proj/copied.txt"
      grep -q '^/copied\.txt$' "$work/proj/.git/info/exclude"
      test "$(jq -r '.user' "$work/proj/settings.json")" = "true"
      test "$(jq -r '.tab_size' "$work/proj/settings.json")" = "2"
      grep -q '# keep comment' "$work/proj/app.toml"
      grep -q 'replace = "new"' "$work/proj/app.toml"
      grep -q 'x: 1' "$work/proj/cfg.yaml"
      grep -q 'y: 2' "$work/proj/cfg.yaml"
      test "$(jq -r '.mcp.enabled' "$work/data/patched.json")" = "true"
      test ! -L "$work/proj/.agents/skills/s1/SKILL.md"
      test ! -e "$work/home/.claude/evil.json"

      # 4. retire
      printf 'obsolete-exact\n' > "$work/retire-ok.env"
      printf 'user-edited\n' > "$work/retire-keep.env"
      ok_hash="$(sha256sum "$work/retire-ok.env" | cut -d' ' -f1)"
      cat > "$work/retire.json" <<EOF
      {
        "entries": [
          { "path": "$work/retire-ok.env", "sha256": "$ok_hash" },
          { "path": "$work/retire-keep.env", "sha256": "$ok_hash" }
        ]
      }
      EOF
      chips-sync retire --manifest "$work/retire.json"
      test ! -e "$work/retire-ok.env"
      test -f "$work/retire-keep.env"

      # 5. env-compose & 6. env-check
      printf 'BASE_A=base\n' > "$work/base.env"
      printf 'SECRET_ONE="hello # world"\nexport OPT_KEY=val\n' > "$work/src.env"
      cat > "$work/compose.json" <<EOF
      {
        "projections": [
          {
            "dest": "$work/composed.env",
            "mode": "0600",
            "basePath": "$work/base.env",
            "bindings": {
              "OUT_SECRET": { "source": "$work/src.env", "key": "SECRET_ONE", "optional": false },
              "MISSING_OPT": { "source": "$work/src.env", "key": "NO_SUCH_KEY", "optional": true }
            }
          }
        ]
      }
      EOF
      chips-sync env-compose --manifest "$work/compose.json"
      grep -q '^BASE_A=base$' "$work/composed.env"
      grep -q '^OUT_SECRET="hello # world"$' "$work/composed.env"

      cat > "$work/check.json" <<EOF
      {
        "collections": [
          {
            "name": "src",
            "path": "$work/src.env",
            "source": "secrets/src.env.age",
            "exported": true,
            "requiredKeys": ["SECRET_ONE"],
            "optionalKeyGroups": [["ABSENT_1", "ABSENT_2"]]
          }
        ],
        "envFiles": ["$work/src.env"]
      }
      EOF
      chips-sync env-check --manifest "$work/check.json"

      # 7. idea-workspace
      mkdir -p "$work/proj/.idea"
      cat > "$work/proj/.idea/workspace.xml" <<'EOF'
      <?xml version="1.0" encoding="UTF-8"?>
      <project version="4">
        <component name="PhpWorkspaceProjectConfiguration" interpreter_name="Old" />
        <component name="ComposerSettings">
          <execution><executable path="/old/composer" /></execution>
        </component>
      </project>
      EOF
      cat > "$work/proj/.idea/php.xml" <<'EOF'
      <?xml version="1.0" encoding="UTF-8"?>
      <project version="4">
        <component name="PhpInterpreters">
          <interpreters />
        </component>
        <component name="PhpInterpretersPhpInfoCache" />
      </project>
      EOF
      cat > "$work/idea.json" <<EOF
      {
        "workspaceFile": "$work/proj/.idea/workspace.xml",
        "phpFile": "$work/proj/.idea/php.xml",
        "rust": { "stdlibPath": "/nix/store/stdlib", "toolchainBin": "/nix/store/rust/bin" },
        "php": {
          "phpBin": "/nix/store/php/bin/php",
          "composerBin": "/nix/store/php/bin/composer",
          "phpVersion": "8.4.1",
          "interpreterId": "00000000-0000-0000-0000-000000000001",
          "interpreterName": "Nix PHP"
        }
      }
      EOF
      chips-sync idea-workspace --manifest "$work/idea.json"
      grep -q '/nix/store/stdlib' "$work/proj/.idea/workspace.xml"
      grep -q 'Nix PHP' "$work/proj/.idea/workspace.xml"
      grep -q '/nix/store/php/bin/php' "$work/proj/.idea/php.xml"
      if grep -q 'PhpInterpretersPhpInfoCache' "$work/proj/.idea/php.xml"; then
        echo "PhpInterpretersPhpInfoCache should have been removed" >&2
        exit 1
      fi

      # 8. serve-static
      mkdir -p "$work/site"
      printf '<html>hello</html>' > "$work/site/index.html"
      printf '{"ok":true}' > "$work/site/config.json"
      printf 'secret' > "$work/outside/secret.txt"
      ln -s "$work/outside/secret.txt" "$work/site/leak.txt"

      port=18923
      chips-sync serve-static --root "$work/site" --bind "127.0.0.1:$port" &
      srv_pid=$!
      trap 'kill "$srv_pid" 2>/dev/null || true' EXIT

      for _ in $(seq 1 50); do
        if curl -sf "http://127.0.0.1:$port/config.json" >/dev/null 2>&1; then
          break
        fi
        sleep 0.05
      done

      test "$(curl -sf "http://127.0.0.1:$port/")" = "<html>hello</html>"
      test "$(curl -sf "http://127.0.0.1:$port/config.json")" = '{"ok":true}'
      test "$(curl -sf "http://127.0.0.1:$port/spa/route")" = "<html>hello</html>"
      code_dotdot="$(curl -s -o /dev/null -w '%{http_code}' --path-as-is "http://127.0.0.1:$port/../outside/secret.txt")"
      test "$code_dotdot" = "403"
      code_symlink="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port/leak.txt")"
      test "$code_symlink" = "403"

      touch "$out"
    ''
