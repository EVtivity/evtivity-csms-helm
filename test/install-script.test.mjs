// Runs scripts/install.sh with stub helm and kubectl commands: the questions for external servers,
// the key length check before anything is installed, and the output of a failed step.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, test } from 'node:test';

const script = new URL('../scripts/install.sh', import.meta.url).pathname;
const dirs = [];
after(() => dirs.forEach((dir) => rmSync(dir, { recursive: true, force: true })));

function install(answers, env = {}, failOn = 'nothing') {
  const dir = mkdtempSync(join(tmpdir(), 'install-'));
  dirs.push(dir);
  const calls = join(dir, 'calls');
  writeFileSync(calls, '');
  for (const name of ['helm', 'kubectl']) {
    writeFileSync(
      join(dir, name),
      `#!/bin/sh
echo "${name} $*" >> "${calls}"
case "${name} $*" in
  *"${failOn}"*) echo "the cluster said no"; exit 1 ;;
  "kubectl get gatewayclass eg"*) exit 1 ;;
  "helm status"*) [ -n "$STUB_INSTALLED" ] || exit 1 ;;
  "kubectl config current-context") echo "$STUB_CONTEXT" ;;
  "kubectl apply -f -") cat >> "${calls}" ;;
esac
`,
    );
    chmodSync(join(dir, name), 0o755);
  }
  const run = spawnSync('bash', [script], {
    input: answers.join('\n') + '\n',
    encoding: 'utf8',
    env: { PATH: `${dir}:${process.env.PATH}`, HOME: dir, STUB_CONTEXT: 'other', ...env },
  });
  const log = readFileSync(calls, 'utf8');
  return { ...run, calls: log, release: log.split('\n').find((l) => l.includes('--set fullnameOverride')) };
}

test('uses the bundled servers with the default answers', () => {
  const run = install(['', '', '', '', '']);
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.release, /dependencies\.postgresHost=evtivity-postgresql /);
  assert.match(run.release, /dependencies\.redisHost=evtivity-redis-master /);
  assert.match(run.calls, /helm upgrade --install evtivity-postgresql /);
});

test('asks for the connection details of external servers', () => {
  const passwords = ['p1', 'p2', 'p3', 'p4', 'p5'];
  const run = install(['1', 'n', 'n', 'n', 'db.example.com', '', '', 'me', 'secret', 'cache.example.com', '6380', ...passwords]);
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.release, /secrets\.databaseUrl=postgres:\/\/me:secret@db\.example\.com:5432\/evtivity /);
  assert.match(run.release, /secrets\.redisUrls\.api=redis:\/\/api:p1@cache\.example\.com:6380 /);
  assert.doesNotMatch(run.calls, /evtivity-postgresql|evtivity-redis /);
  assert.ok(run.calls.indexOf('create namespace') < run.calls.indexOf('create secret'));
});

test('stops without a host for an external server', () => {
  const run = install(['1', 'n', 'y', 'n', 'n', '', '', '', '', '']);
  assert.equal(run.status, 1);
  assert.match(run.stdout, /need a host name/);
  assert.equal(run.calls, '');
});

test('refuses a short key before it installs anything', () => {
  for (const name of ['JWT_SECRET', 'SETTINGS_ENCRYPTION_KEY']) {
    const run = install(['', '', '', '', ''], { [name]: 'mysecret' });
    assert.equal(run.status, 1);
    assert.match(run.stdout, /at least 32 characters/);
    assert.doesNotMatch(run.calls, /install|apply|create/);
    // An existing release keeps the key it was installed with.
    const again = install(['', '', '', '', ''], { [name]: 'mysecret', STUB_INSTALLED: '1' });
    assert.equal(again.status, 0, again.stderr);
  }
});

test('keeps an external server named in the environment with the default answers', () => {
  const env = {
    POSTGRES_HOST: 'db.example.com',
    POSTGRES_PASSWORD: 'secret',
    REDIS_HOST: 'cache.example.com',
  };
  for (const name of ['API', 'OCPP', 'OCPI', 'WORKER', 'CSS']) env[`REDIS_${name}_PASSWORD`] = 'p';
  const run = install(['', '', ''], env);
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.release, /secrets\.databaseUrl=postgres:\/\/evtivity:secret@db\.example\.com:5432\/evtivity /);
  assert.match(run.release, /dependencies\.redisHost=cache\.example\.com /);
  assert.doesNotMatch(run.calls, /bitnami/);
});

test('refuses a PostgreSQL password that breaks the connection URL', () => {
  const run = install(['1', 'n', 'y', 'n', 'n', 'db.example.com', '', '', '', 'p@s,s/w#']);
  assert.equal(run.status, 1);
  assert.match(run.stdout, /may hold only letters/);
  assert.equal(run.calls, '');
});

test('shows why a step failed', () => {
  const run = install(['', '', '', '', ''], {}, 'upgrade --install evtivity-postgresql');
  assert.equal(run.status, 1);
  assert.match(run.stderr, /this step failed: helm upgrade --install[\s\S]*the cluster said no/);
  assert.equal(run.release, undefined);
});

test('creates the GatewayClass of Envoy Gateway only', () => {
  assert.match(install(['2', '', '', '', '']).calls, /kind: GatewayClass/);
  assert.doesNotMatch(install(['1', '', '', '', '']).calls, /kind: GatewayClass/);
});

test('names the tunnel on minikube', () => {
  assert.match(install(['', '', '', '', ''], { STUB_CONTEXT: 'minikube' }).stdout, /minikube tunnel/);
  assert.doesNotMatch(install(['', '', '', '', '']).stdout, /minikube tunnel/);
});
