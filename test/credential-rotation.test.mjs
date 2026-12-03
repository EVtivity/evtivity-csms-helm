// Unit tests of the credential rotation hook script (files/credential-rotation.mjs).
// Run: node --test test/

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { loadPostgres, pgConnect } from '../files/credential-rotation.mjs';

const SCRIPT = fileURLToPath(new URL('../files/credential-rotation.mjs', import.meta.url));

// A stand-in for require('postgres'): records each connect call.
function stubLoader(shape) {
  const calls = [];
  const connect = (url, options) => {
    calls.push({ url, options });
    return { url };
  };
  const load = (name) => {
    assert.equal(name, 'postgres');
    return shape === 'esm' ? { default: connect } : connect;
  };
  return { load, calls };
}

for (const shape of ['esm', 'cjs']) {
  test(`pgConnect connects through the postgres.js ${shape} export`, () => {
    const { load, calls } = stubLoader(shape);
    const sql = pgConnect('postgres://u:p@db:5432/evtivity', load);
    assert.deepEqual(sql, { url: 'postgres://u:p@db:5432/evtivity' });
    assert.equal(calls.length, 1);
    const { options } = calls[0];
    assert.equal(options.infer, true);
    assert.equal(options.max, 1);
    assert.deepEqual(options.connection, { application_name: 'evtivity-credential-rotation' });
  });
}

test('loadPostgres refuses a module without a connect function', () => {
  assert.throws(() => loadPostgres(() => ({ default: {} })), /exports no connect function/);
  assert.throws(() => loadPostgres(() => undefined), /exports no connect function/);
});

// postgres.js 4 is an ESM only package: Node's require() of it returns the module namespace.
test('loadPostgres loads an ESM only postgres package through require', () => {
  const root = mkdtempSync(join(tmpdir(), 'rotation-postgres-'));
  try {
    const pkg = join(root, 'node_modules', 'postgres');
    mkdirSync(pkg, { recursive: true });
    writeFileSync(
      join(pkg, 'package.json'),
      JSON.stringify({ name: 'postgres', type: 'module', exports: './index.js' }),
    );
    writeFileSync(join(pkg, 'index.js'), 'export default function postgres() { return "connected"; }\n');
    writeFileSync(join(root, 'package.json'), JSON.stringify({ name: 'app' }));
    const load = createRequire(join(root, 'package.json'));
    assert.notEqual(typeof load('postgres'), 'function');
    assert.equal(loadPostgres(load)(), 'connected');
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('importing the script runs nothing; running it without MODE fails with the rotation log line', () => {
  const run = spawnSync(process.execPath, [SCRIPT], {
    env: { PATH: process.env.PATH },
    encoding: 'utf8',
  });
  assert.equal(run.status, 1);
  assert.match(run.stderr, /\[rotation\] failed: MODE is not set/);
});
