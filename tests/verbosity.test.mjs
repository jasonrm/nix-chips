import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import test from 'node:test';

// Exercise the actual no-op logging blocks, including their exit status under
// the strict shell options used by the generated setup scripts.
for (const [file, count] of [
  ['mutableFiles.nix', 1],
  ['loopback.nix', 2],
  ['dns.nix', 1],
]) {
  const source = readFileSync(new URL(`../modules/chips/config/${file}`, import.meta.url), 'utf8');
  const blocks = [...source.matchAll(/if \[ "''\$\{NIX_CHIPS_VERBOSE:-0\}" = 1 \]; then\n\s+echo "([^\n]+)"\n\s+fi/g)];
  test(`${file}: expected routine messages are guarded`, () => {
    assert.equal(blocks.length, count);
  });
  for (const [index, match] of blocks.entries()) {
    for (const value of [undefined, '', '0', '1', 'true']) {
      test(`${file} message ${index}: verbosity ${JSON.stringify(value)}`, () => {
        const env = { ...process.env };
        delete env.NIX_CHIPS_VERBOSE;
        if (value !== undefined) env.NIX_CHIPS_VERBOSE = value;
        const script = match[0]
          .replaceAll("''${", '${')
          .replaceAll('${cfg.address}', '127.42.0.1')
          .replaceAll('${resolverFile}', '/etc/resolver/example');
        const result = spawnSync('bash', ['-c', `set -euo pipefail\nmutable_dest=/tmp/example\n${script}`], { env, encoding: 'utf8' });
        assert.equal(result.status, 0, result.stderr);
        assert.equal(result.stderr, '');
        assert.equal(result.stdout.length > 0, value === '1');
      });
    }
  }
}
