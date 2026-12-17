import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

const task = process.env.TASK_BIN;
const yq = process.env.YQ_BIN;
const taskfile = process.env.TASKFILE;
assert.ok(
  task && yq && taskfile,
  "Run via the taskfile Nix check (TASK_BIN, YQ_BIN, TASKFILE required)",
);

const rawYaml = readFileSync(taskfile, "utf8");
const parsedYaml = spawnSync(yq, ["-o=json", taskfile], { encoding: "utf8" });
assert.equal(parsedYaml.error, undefined);
assert.equal(parsedYaml.status, 0, parsedYaml.stderr);
const config = JSON.parse(parsedYaml.stdout);

function run(name, { terminal = false, env = {}, cwd } = {}) {
  const args = ["--taskfile", taskfile, name];
  const quote = (value) => `'${value.replaceAll("'", "'\\''")}'`;
  const options = {
    encoding: "utf8",
    timeout: 10000,
    cwd,
    env: { ...process.env, TERM: "xterm-256color", CI: "", ...env },
  };
  const result = terminal
    ? spawnSync(
        "script",
        process.platform === "darwin"
          ? ["-q", "/dev/null", task, ...args]
          : ["-qec", [task, ...args].map(quote).join(" "), "/dev/null"],
        {
          ...options,
          stdio: ["ignore", "pipe", "pipe"],
        },
      )
    : spawnSync(task, args, options);
  assert.equal(result.error, undefined);
  return result;
}

const ESC = String.fromCharCode(0x1b);
const BEL = String.fromCharCode(0x07);
const osc7501Regex = new RegExp(
  `${ESC}\\]7501;([^${BEL}${ESC}]*)(?:${BEL}|${ESC}\\\\)`,
  "g",
);
const osc0Regex = new RegExp(
  `${ESC}\\]0;([^${BEL}${ESC}]*)(?:${BEL}|${ESC}\\\\)`,
  "g",
);
const osc7501 = (output) =>
  [...output.matchAll(osc7501Regex)].map((match) => match[1]);
const osc0 = (output) =>
  [...output.matchAll(osc0Regex)].map((match) => match[1]);

test("generated Taskfile is valid YAML and preserves tasks without Nix-only fields", () => {
  assert.ok(
    !rawYaml.trimStart().startsWith("{"),
    "Taskfile.yml should be serialized as YAML, not JSON",
  );
  assert.equal(config.version, "3");
  assert.deepEqual(config.tasks.example.deps, ["prepare"]);
  assert.deepEqual(config.tasks.example.aliases, ["alias"]);
  assert.deepEqual(config.tasks.example.cmds, ["printf 'body\\n'"]);
  assert.equal(config.tasks.prepare.cmd, "printf 'prepare\\n'");
  assert.equal(config.tasks.prepare.cmds, undefined);
  assert.equal(config.tasks.aggregate.cmds, undefined);

  for (const field of ["preCmds", "postCmds", "banner", "terminalStatus"]) {
    assert.equal(
      config.tasks.wrapped[field],
      undefined,
      `${field} must not leak into Taskfile.yml`,
    );
  }
});

test("preCmds, postCmds, and banner run in order and fail-fast on error", () => {
  const ok = run("wrapped");
  assert.equal(ok.status, 0, ok.stderr);
  assert.equal(ok.stdout, "=== Banner ===\npre\nmain\npost\n");

  const fail = run("wrapped-fail");
  assert.notEqual(fail.status, 0);
  assert.equal(fail.stdout, "pre\n");
});

test("dependencies, aliases, and failure exit codes work with upstream go-task", () => {
  for (const name of ["example", "alias", "aggregate"]) {
    const result = run(name);
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.stdout, "prepare\nbody\n");
  }
  const fail = run("failure");
  assert.equal(fail.status, 201); // go-task wraps command exit code or exits non-zero
});

test("optional terminalStatus emits OSC 0 and OSC 7501 only on non-CI non-dumb TTYs", () => {
  const redirected = run("with-status", { terminal: false });
  assert.equal(redirected.status, 0, redirected.stderr);
  assert.equal(redirected.stdout, "status-body\n");
  assert.deepEqual(osc7501(redirected.stdout + redirected.stderr), []);
  assert.deepEqual(osc0(redirected.stdout + redirected.stderr), []);

  const tty = run("with-status", { terminal: true });
  assert.equal(tty.status, 0, tty.stdout + tty.stderr);
  assert.ok(
    osc0(tty.stdout + tty.stderr).includes("task with-status"),
    tty.stdout,
  );
  const reports = osc7501(tty.stdout + tty.stderr);
  assert.ok(reports.includes("state=working:app=task"), tty.stdout);
  assert.ok(reports.includes("state=clear:app=task"), tty.stdout);

  for (const env of [{ CI: "true" }, { TERM: "dumb" }]) {
    const suppressed = run("with-status", { terminal: true, env });
    assert.equal(suppressed.status, 0, suppressed.stdout + suppressed.stderr);
    assert.deepEqual(osc7501(suppressed.stdout + suppressed.stderr), []);
    assert.deepEqual(osc0(suppressed.stdout + suppressed.stderr), []);
  }
});

test("up-to-date tasks are not forced to execute", () => {
  const result = run("cached");
  assert.equal(result.status, 0, result.stderr);
  assert.ok(!result.stdout.includes("exit 99"));
});

test("format-json is nullglob-safe in an empty directory", () => {
  const emptyDir = mkdtempSync(join(tmpdir(), "taskfile-nullglob-"));
  try {
    const result = run("format-json", { cwd: emptyDir });
    assert.equal(result.status, 0, result.stderr);
  } finally {
    rmSync(emptyDir, { recursive: true, force: true });
  }
});
