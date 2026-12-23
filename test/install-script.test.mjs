// Runs scripts/install.sh with stub helm and kubectl commands: the questions for external servers,
// the key length check before anything is installed, and the output of a failed step.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, test } from 'node:test';

const script = new URL('../scripts/install.sh', import.meta.url).pathname;
// Commands that change the cluster.
const CHANGES = /install|apply|create/;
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
  "kubectl get secret evtivity-ocpp-tls evtivity-css-tls"*) [ -n "$STUB_INSTALLED" ] || exit 1 ;;
  "kubectl get secret evtivity-secrets"*|"kubectl get secret evtivity-postgresql"*|"kubectl get secret evtivity-grafana"*)
    [ -z "$STUB_INSTALLED" ] || printf '%s-of-the-first-run-0123456789ab' "$(echo "$*" | sed 's/.*data.\\([A-Za-z_-]*\\).*/\\1/')" | base64 ;;
  "helm status"*) [ -n "$STUB_INSTALLED" ] || exit 1 ;;
  "helm history"*)
    [ -n "$STUB_HISTORY" ] || exit 1
    printf 'REVISION\\tUPDATED\\tSTATUS\\tCHART\\n1\\tWed Dec 23\\t%s\\tevtivity-csms\\n' "$STUB_HISTORY" ;;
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
  assert.doesNotMatch(run.calls, CHANGES);
});

test('refuses a short key before it installs anything', () => {
  for (const name of ['JWT_SECRET', 'SETTINGS_ENCRYPTION_KEY']) {
    const run = install(['', '', '', '', ''], { [name]: 'mysecret' });
    assert.equal(run.status, 1);
    assert.match(run.stdout, /at least 32 characters/);
    assert.doesNotMatch(run.calls, CHANGES);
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
  assert.doesNotMatch(run.calls, CHANGES);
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

test('keeps the keys and the database password of the first run', () => {
  const first = install(['', '', '', '', '']).release;
  const again = install(['', '', '', '', ''], { STUB_INSTALLED: '1' });
  assert.match(again.release, /jwtSecret=JWT_SECRET-of-the-first-run/);
  assert.match(again.release, /settingsEncryptionKey=SETTINGS_ENCRYPTION_KEY-of-the-first-run/);
  assert.match(again.release, /databaseUrl=postgres:\/\/evtivity:password-of-the-first-run/);
  assert.match(again.release, /grafana\.adminPassword=admin-password-of-the-first-run/);
  assert.match(first, /settingsEncryptionKey=[A-Za-z0-9]{32} /);
});

test('installs again after a first install that failed, so the admin user is created', () => {
  const run = install(['', '', '', '', ''], { STUB_HISTORY: 'failed', STUB_INSTALLED: '1' });
  assert.equal(run.status, 0, run.stderr);
  assert.ok(run.calls.indexOf('helm uninstall evtivity ') > 0);
  assert.ok(run.calls.indexOf('helm uninstall evtivity ') < run.calls.indexOf('fullnameOverride'));
  assert.match(run.release, /settingsEncryptionKey=SETTINGS_ENCRYPTION_KEY-of-the-first-run/);
  assert.match(run.stdout, /Admin password: \w+ \(must be changed/);
});

test('never removes a working install and prints no password it did not set', () => {
  for (const status of ['deployed', 'superseded']) {
    const run = install(['', '', '', '', ''], { STUB_HISTORY: status, STUB_INSTALLED: '1' });
    assert.equal(run.status, 0, run.stderr);
    assert.doesNotMatch(run.calls, /helm uninstall/);
    assert.match(run.stdout, /Admin password: unchanged/);
  }
});

test('keeps the OCPP certificate on a second run unless other names are asked for', () => {
  const made = /create secret generic evtivity-ocpp-tls/;
  assert.match(install(['', '', '', '', '']).calls, made);
  const again = install(['', '', '', '', ''], { STUB_INSTALLED: '1' });
  assert.equal(again.status, 0, again.stderr);
  assert.doesNotMatch(again.calls, /(create|delete) secret (generic )?evtivity-(ocpp|css)-tls/);
  assert.match(again.release, /ocpp\.tls\.certSecret=evtivity-ocpp-tls /);
  const env = { STUB_INSTALLED: '1', OCPP_TLS_HOSTS: 'ocpp.example.com' };
  assert.match(install(['', '', '', '', ''], env).calls, made);
});
