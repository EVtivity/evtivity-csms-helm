// scripts/install.sh and uninstall.sh: questions, external servers, passwords, certificates.
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { chmodSync, existsSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { connect, createServer } from 'node:tls';
import { parse } from 'yaml';
import { ASKED, CHANGES, dirs, FRESH, install, KEEP, prepare, RUNNING, script } from './install-stub.mjs';

test('uses the bundled servers with the default answers', () => {
  const run = install(['', '', '', '', '']);
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.release, /dependencies\.postgresHost=evtivity-postgresql /);
  assert.match(run.release, /dependencies\.redisHost=evtivity-redis-master /);
  assert.match(run.calls, /helm upgrade --install evtivity-postgresql .*primary\.resources\.limits\.memory=768Mi/);
});

test('asks for the connection details of external servers', () => {
  const passwords = ['p1', 'p2', 'p3', 'p4', 'p5'];
  const run = install(['1', 'n', 'n', 'n', 'db.example.com', '', '', 'me', 'secret', 'cache.example.com', '6380', ...passwords]);
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.release, /secrets\.databaseUrl=postgres:\/\/me:secret@db\.example\.com:5432\/evtivity /);
  assert.match(run.release, /secrets\.redisUrls\.api=redis:\/\/api:p1@cache\.example\.com:6380 /);
  assert.doesNotMatch(run.calls, /helm upgrade --install evtivity-(postgresql|redis)/);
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
    const again = install(['', '', '', '', ''], { [name]: 'mysecret' }, RUNNING);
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
  const run = install(['', '', '', '', ''], {}, FRESH, 'upgrade --install evtivity-postgresql');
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
  const again = install(['', '', '', '', ''], {}, RUNNING);
  assert.match(again.release, /jwtSecret=JWT_SECRET-of-the-first-run/);
  assert.match(again.release, /settingsEncryptionKey=SETTINGS_ENCRYPTION_KEY-of-the-first-run/);
  assert.match(again.release, /databaseUrl=postgres:\/\/evtivity:password-of-the-first-run/);
  assert.match(again.release, /grafana\.adminPassword=admin-password-of-the-first-run/);
  assert.match(first, /settingsEncryptionKey=[A-Za-z0-9]{32} /);
});

test('installs again after a first install that failed, so the admin user is created', () => {
  const run = install(['', '', '', '', ''], {}, { ...RUNNING, history: 'failed' });
  assert.equal(run.status, 0, run.stderr);
  assert.ok(run.calls.indexOf('helm uninstall evtivity ') > 0);
  assert.ok(run.calls.indexOf('helm uninstall evtivity ') < run.calls.indexOf('fullnameOverride'));
  assert.match(run.release, /settingsEncryptionKey=SETTINGS_ENCRYPTION_KEY-of-the-first-run/);
  assert.match(run.stdout, /Admin password: \w+ \(must be changed/);
});

test('never removes a working install and prints no password it did not set', () => {
  for (const status of ['deployed', 'superseded']) {
    const run = install(['', '', '', '', ''], {}, { ...RUNNING, history: status });
    assert.equal(run.status, 0, run.stderr);
    assert.doesNotMatch(run.calls, /helm uninstall/);
    assert.match(run.stdout, /Admin password: unchanged/);
  }
});

test('keeps the OCPP certificate on a second run unless other names are asked for', () => {
  const made = /create secret generic evtivity-ocpp-tls/;
  assert.match(install(['', '', '', '', '']).calls, made);
  const again = install(['', '', '', '', ''], {}, RUNNING);
  assert.equal(again.status, 0, again.stderr);
  assert.doesNotMatch(again.calls, /(create|delete) secret (generic )?evtivity-(ocpp|css)-tls/);
  assert.match(again.release, /ocpp\.tls\.certSecret=evtivity-ocpp-tls /);
  assert.match(install(['', '', '', '', ''], { OCPP_TLS_HOSTS: 'ocpp.example.com' }, RUNNING).calls, made);
});

test('a full second run keeps the passwords the pods use', () => {
  const url = (service, when) => new RegExp(`secrets\\.redisUrls\\.${service}=redis:\\/\\/${service}:${when}-REDIS_URL_${service.toUpperCase()}@`);
  const second = install(['', '', '', '', ''], {}, RUNNING);
  const rotated = install(['', '', '', '', ''], {}, { ...RUNNING, rotation: 'true' });
  for (const service of ['api', 'ocpp', 'ocpi', 'worker', 'css']) {
    assert.match(second.release, url(service, 'stored'));
    assert.match(rotated.release, url(service, 'rotated'));
  }
  assert.match(second.upgrades.join('\n'), /evtivity-redis .*auth\.password=redis-password-of-the-first-run/);
  // Rotation stays on, and the owner password is the one it set.
  assert.match(rotated.release, /credentialRotation\.enabled=true/);
  assert.match(rotated.release, /databaseUrl=postgres:\/\/evtivity:rotated-owner@/);
  assert.doesNotMatch(rotated.calls, /delete secret evtivity-credentials/);
  const off = install(['', '', '', '', ''], { CREDENTIAL_ROTATION: 'false' }, { ...RUNNING, rotation: 'true' });
  assert.match(off.release, url('api', 'rotated'));
  assert.ok(off.calls.indexOf('delete secret evtivity-credentials') > off.calls.indexOf('--set fullnameOverride'));

  const running = install(['', '', '', '', ''], { STUB_PHASE: 'pending-rollout' }, { ...RUNNING, rotation: 'true' });
  assert.equal(running.status, 1);
  assert.match(running.stdout, /rotation has not finished/);
  assert.doesNotMatch(running.calls, CHANGES);
  const other = install(['', '', '', '', ''], { REDIS_API_PASSWORD: 'mine' }, { ...RUNNING, rotation: 'true' });
  assert.equal(other.status, 1);
  assert.match(other.stdout, /REDIS_API_PASSWORD differs from the password in use/);
  assert.doesNotMatch(other.calls, CHANGES);
});

test('does not use the Helm repositories of the user', () => {
  const { calls } = install(['', '', '', '', '']);
  assert.match(calls, /HELM_REPOSITORY_CONFIG=.*\/helm\/repositories\.yaml/);
  assert.match(calls, /HELM_REPOSITORY_CACHE=.*\/helm\/cache/);
});

test('upgrades a working install and keeps its settings with the default answer', () => {
  for (const status of ['deployed', 'superseded']) {
    const run = install([''], { ...KEEP, KEEP_SETTINGS: undefined }, { ...RUNNING, history: status });
    assert.equal(run.status, 0, run.stderr);
    const changes = run.calls.split('\n').filter((l) => CHANGES.test(l) || /upgrade|delete/.test(l));
    assert.equal(changes.length, 1);
    assert.match(changes[0], /^helm upgrade evtivity \/\S+ --namespace evtivity --reset-then-reuse-values --wait --timeout 15m$/);
    assert.match(run.stdout, /upgraded: 0\.1\.56 -> 0\.2\.0/);
    assert.doesNotMatch(run.stdout, /gateway implementation|Admin password/);
  }
});

test('goes through every question when the settings may be reset, and never asks on a first install', () => {
  const run = install(['n', '', '', '', '', ''], { KEEP_SETTINGS: undefined }, RUNNING);
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.stdout, /settings that you added outside this script are reset/);
  assert.doesNotMatch(run.calls, /reset-then-reuse-values/);
  assert.match(run.release, /dependencies\.postgresHost=evtivity-postgresql /);
  for (const first of [FRESH, { ...RUNNING, history: 'failed' }]) {
    const fresh = install(['', '', '', '', ''], { KEEP_SETTINGS: undefined }, first);
    assert.equal(fresh.status, 0, fresh.stderr);
    assert.doesNotMatch(fresh.calls, /reset-then-reuse-values/);
  }
});

test('names the Helm version that keeping the settings needs', () => {
  const run = (version) => install([], { ...KEEP, STUB_HELM: version }, RUNNING);
  for (const old of ['v3.12.0', 'v3.9.4']) {
    assert.equal(run(old).status, 1);
    assert.match(run(old).stdout, /needs Helm 3\.14 or later/);
    assert.doesNotMatch(run(old).calls, /upgrade/);
  }
  for (const recent of ['v3.14.0', 'v3.22.1', 'v4.0.1']) assert.equal(run(recent).status, 0);
});

test('a full run keeps TLS to Redis, wherever the installed release says it', () => {
  const run = (answers, cluster, env = {}) => install(answers, env, { ...RUNNING, ...cluster });
  // redisTls.enabled is missing: only the URL in use tells, in each Secret it can be in.
  for (const [cluster, password] of [
    [{ scheme: 'rediss' }, 'stored'],
    [{ scheme: 'rediss', secret: 'my-secret' }, 'stored'],
    [{ scheme: 'rediss', rotation: 'true' }, 'rotated'],
  ]) {
    const kept = run(['', '', '', '', ''], cluster);
    assert.equal(kept.status, 0, kept.stderr);
    assert.match(kept.release, new RegExp(`redisUrls\\.api=rediss://api:${password}-REDIS_URL_API@`));
    assert.match(kept.release, /redisTls\.enabled=true/);
    // A plain no is not enough.
    assert.match(run(['', '', '', 'n', '', ''], cluster).release, /redisUrls\.api=rediss:/);
    assert.match(run(['', '', '', 'n', 'turn off', ''], cluster).release, /redisUrls\.api=redis:/);
    assert.match(run(['', '', '', ''], cluster, { REDIS_TLS: 'false' }).release, /redisUrls\.api=redis:/);
    const keep = install([], { ...KEEP, REDIS_TLS: 'false' }, { ...RUNNING, ...cluster });
    assert.match(keep.stdout, /REDIS_TLS is set to a value/);
  }
  // The same for an external Redis, which has no question. Its passwords are known.
  const external = install(['', '', ''], { REDIS_HOST: 'cache.example.com', STUB_REDIS: 'cache.example.com' }, { ...RUNNING, scheme: 'rediss' });
  assert.equal(external.status, 0, external.stderr);
  assert.match(external.release, /redisUrls\.api=rediss:\/\/api:stored-REDIS_URL_API@cache\.example\.com/);
});

test('a full run keeps the keys and the database TLS of the installed release', () => {
  // The keys of secrets.existingSecret: other ones could not read the stored settings.
  const own = install(['', '', '', '', ''], {}, { ...RUNNING, secret: 'my-secret' });
  assert.match(own.release, /settingsEncryptionKey=SETTINGS_ENCRYPTION_KEY-of-the-first-run/);

  const env = { POSTGRES_HOST: 'db.example.com', STUB_POSTGRES: 'db.example.com' };
  for (const options of ['?sslmode=require', '?ssl=true']) {
    const kept = install(['', '', '', ''], env, { ...RUNNING, options });
    assert.equal(kept.status, 0, kept.stderr);
    assert.ok(kept.release.includes(`databaseUrl=postgres://evtivity:stored-owner@db.example.com:5432/evtivity${options} `));
    const bundled = install(['', '', '', '', ''], {}, { ...RUNNING, options });
    assert.equal(bundled.status, 1);
    assert.match(bundled.stdout, /with TLS, which the bundled PostgreSQL does not serve/);
    assert.doesNotMatch(bundled.calls, CHANGES);
  }
  const explicit = install(['', '', '', ''], { ...env, POSTGRES_DB: 'evtivity?sslmode=disable' }, { ...RUNNING, options: '?sslmode=require' });
  assert.match(explicit.release, /\/evtivity\?sslmode=disable /);
});

test('a full run keeps an OCPP certificate of the user', () => {
  const own = { ...RUNNING, certificate: 'my-ocpp-tls-secret' };
  const kept = install(['', '', '', '', ''], {}, own);
  assert.equal(kept.status, 0, kept.stderr);
  assert.match(kept.release, /ocpp\.tls\.certSecret=my-ocpp-tls-secret /);
  assert.match(kept.release, /ocpp\.tls\.clientCa=true /);
  // A chart before ocpp.tls.clientCa stored no value for it.
  const older = install(['', '', '', '', ''], {}, { ...own, clientCa: '' });
  assert.match(older.release, /ocpp\.tls\.certSecret=my-ocpp-tls-secret .*ocpp\.tls\.clientCa=true /);
  const without = install(['', '', '', '', ''], {}, { ...own, clientCa: '"clientCa":false,' });
  assert.match(without.release, /ocpp\.tls\.certSecret=my-ocpp-tls-secret .*ocpp\.tls\.clientCa=false /);
  assert.doesNotMatch(kept.calls, /(create|delete) secret (generic )?(evtivity-(ocpp|css)-tls|my-ocpp)/);
  // A new one goes under our own name and leaves theirs alone.
  const renewed = install(['', '', '', '', ''], { OCPP_TLS_HOSTS: 'ocpp.example.com' }, own);
  assert.match(renewed.release, /ocpp\.tls\.certSecret=evtivity-ocpp-tls .*ocpp\.tls\.clientCa=true /);
  assert.doesNotMatch(renewed.calls, /(create|delete) secret (generic )?my-ocpp/);
});

test('never sets an install that serves HTTPS back to HTTP', () => {
  // A Gateway of the user may serve HTTPS, and this script would replace it.
  const shared = install(['', '', '', '', ''], {}, { ...RUNNING, gateway: 'false' });
  assert.equal(shared.status, 1);
  assert.match(shared.stdout, /a Gateway of your own/);
  // Added to the running Gateway by hand, in no value.
  assert.equal(install(['', '', '', '', ''], { STUB_PROTOCOLS: 'HTTP HTTPS' }, RUNNING).status, 1);
  const https = { ...RUNNING, listener: 'HTTPS' };
  const reset = install(['', '', '', '', ''], {}, https);
  assert.equal(reset.status, 1);
  assert.match(reset.stdout, /serves HTTPS[\s\S]*Nothing was changed/);
  assert.doesNotMatch(reset.calls, /install|apply|create|upgrade/);
  assert.equal(install([], KEEP, https).status, 0);
  // Unread values are no reason to go on either.
  assert.equal(install(['', '', '', '', ''], {}, https, 'get values').status, 1);
});

test('makes certificates that OpenSSL 3 accepts, also with the LibreSSL of macOS', async () => {
  const { calls, files } = install(['', '', '', '', ''], { REDIS_TLS: 'true' });
  const lines = calls.split('\n');
  const signing = lines.filter((l) => /^openssl (req|x509 -req)/.test(l));
  assert.equal(signing.length, 8);
  for (const line of signing) assert.match(line, / -sha256 /);
  const keys = lines.filter((l) => /^openssl req/.test(l));
  assert.equal(keys.length, 5);
  for (const line of keys) assert.match(line, /ec_param_enc:named_curve/);

  // The station side: both certificates checked against the CA, with the OpenSSL of Node.
  const read = (secret, name) => readFileSync(join(files, `${secret}-${name}`));
  const server = createServer({
    cert: read('evtivity-ocpp-tls', 'tls.crt'), key: read('evtivity-ocpp-tls', 'tls.key'), ca: read('evtivity-ocpp-tls', 'ca.crt'),
    requestCert: true, rejectUnauthorized: true,
  }, (socket) => socket.end('hello'));
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const text = await new Promise((resolve, reject) => {
    const client = connect({
      host: '127.0.0.1', port: server.address().port, servername: 'evtivity-ocpp',
      cert: read('evtivity-css-tls', 'client.pem'), key: read('evtivity-css-tls', 'client-key.pem'), ca: read('evtivity-css-tls', 'ca.pem'),
    });
    client.on('data', (data) => resolve(data.toString()));
    client.on('error', reject);
  }).finally(() => server.close());
  assert.equal(text, 'hello');
});

test('names an OCPP certificate that is in a form that is refused, and loads a new one', () => {
  const certificate = (digest) => {
    const pem = spawnSync('openssl', ['req', '-x509', `-${digest}`, '-newkey', 'rsa:2048', '-nodes', '-keyout', '/dev/null', '-subj', '/CN=x', '-days', '1'], { encoding: 'utf8' }).stdout;
    return Buffer.from(pem).toString('base64');
  };
  assert.match(install(['', '', '', '', ''], { STUB_CERTIFICATE: certificate('sha1') }, RUNNING).stdout, /explicit curve parameters/);
  const good = install(['', '', '', '', ''], { STUB_CERTIFICATE: certificate('sha256') }, RUNNING);
  assert.doesNotMatch(good.stdout, /WARNING/);
  assert.doesNotMatch(good.calls, /rollout restart/);
  const renewed = install(['', '', '', '', ''], { OCPP_TLS_HOSTS: 'ocpp.example.com' }, RUNNING);
  assert.match(renewed.calls, /rollout restart deployment\/evtivity-ocpp deployment\/evtivity-css/);
});

test('uninstall removes the accounts that Helm keeps, and takes yes in any form', () => {
  const uninstall = (...answers) => {
    const dir = mkdtempSync(join(tmpdir(), 'uninstall-'));
    dirs.push(dir);
    for (const name of ['helm', 'kubectl']) {
      writeFileSync(join(dir, name), `#!/bin/sh\necho "${name} $*" >> "${dir}/calls"\n`);
      chmodSync(join(dir, name), 0o755);
    }
    writeFileSync(join(dir, 'calls'), '');
    const run = spawnSync('bash', [join(script, '../uninstall.sh')], { input: answers.map((a) => `${a}\n`).join(''), encoding: 'utf8', env: { PATH: `${dir}:${process.env.PATH}` } });
    return { ...run, calls: readFileSync(join(dir, 'calls'), 'utf8') };
  };
  const run = uninstall('Yes', 'n');
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.calls, /kubectl delete serviceaccount -l app\.kubernetes\.io\/instance=evtivity,app\.kubernetes\.io\/part-of=evtivity-csms -n evtivity/);
  assert.doesNotMatch(run.calls, /delete pvc/);
  assert.match(uninstall('y', 'YES').calls, /delete pvc/);
  assert.equal(uninstall('no').calls, '');
  assert.equal(uninstall('').calls, '');
});

/** The files with passwords that helm got: path, mode of the file, mode of the folder. */
const secretFiles = (dir) => readFileSync(join(dir, 'secret-files'), 'utf8').trim().split('\n').map((l) => l.split(' '));

test('no command gets a password or key as an argument, and only the user can read the files', () => {
  const given = Object.fromEntries(
    ['POSTGRES_PASSWORD', 'REDIS_PASSWORD', 'JWT_SECRET', 'SETTINGS_ENCRYPTION_KEY', 'GRAFANA_ADMIN_PASSWORD', 'ADMIN_PASSWORD',
      ...['API', 'OCPP', 'OCPI', 'WORKER', 'CSS'].map((u) => `REDIS_${u}_PASSWORD`)].map((name) => [name, `mine-${name}-0123456789abcdef0123456789`]),
  );
  const watch = { STUB_WATCH: 'grep sed awk tr cut base64', REDIS_TLS: 'true' };
  const mesh = { STUB_ISTIOD: 'deployment/istiod', STUB_AMBIENT_ENV: 'true', STUB_CNI: 'x', STUB_ZTUNNEL: 'x', ENCRYPT_TRAFFIC: 'true' };
  for (const [env, cluster, secrets, files] of [
    [{ ...given, CREDENTIAL_ROTATION: 'true' }, FRESH, Object.values(given), 4],
    [{}, FRESH, [], 4],
    [{}, { ...RUNNING, rotation: 'true' }, ['rotated-owner', 'rotated-REDIS_URL_API', 'JWT_SECRET-of', 'KEY-of', 'password-of'], 4],
    // Turning the encryption on upgrades twice.
    [mesh, RUNNING, ['stored-owner', 'stored-REDIS_URL_API', 'JWT_SECRET-of', 'KEY-of', 'password-of'], 5],
  ]) {
    const run = install(['', '', '', '', ''], { ...watch, ...env }, cluster);
    assert.equal(run.status, 0, run.stdout + run.stderr);
    // Every value of the files, generated ones too, and the passwords inside the URLs.
    const values = [...run.upgrades.join(' ').matchAll(/(?:password|Password|jwtSecret|settingsEncryptionKey|databaseUrl|redisUrls\.\w+)=(\S+)/g)].map((m) => m[1]);
    assert.ok(values.length >= 10, `${values.length} values`);
    for (const value of [...secrets, ...values, ...values.flatMap((v) => /:([^:@/]+)@/.exec(v)?.[1] ?? [])]) {
      assert.ok(!run.calls.includes(value), `an argument holds ${value}`);
    }
    const seen = secretFiles(run.files);
    assert.equal(seen.length, files);
    for (const [path, file, folder] of seen) {
      assert.equal(file, '-rw-------', path);
      assert.equal(folder, 'drwx------', path);
      assert.ok(!existsSync(path), `left behind: ${path}`);
    }
  }
});

test('an upgrade that keeps the settings passes no password at all', () => {
  const run = install([], { ...KEEP, STUB_WATCH: 'grep sed awk tr cut base64' }, RUNNING);
  assert.equal(run.status, 0, run.stderr);
  assert.ok(!existsSync(join(run.files, 'secret-files')));
  assert.doesNotMatch(run.calls, /stored-|of-the-first-run/);
});

test('Helm reads the files as the passwords they hold', () => {
  const odd = `it's "5" \\ # {a}, %40: 012`;
  const functions = readFileSync(script, 'utf8').match(/^yaml_text\(\)[\s\S]*?^password_values.*$/m)[0];
  const text = spawnSync('bash', ['-c', `${functions}\npassword_values "$1"`, 'x', odd], { encoding: 'utf8' }).stdout;
  assert.equal(parse(text).auth.password, odd);
});

test('removes the files with passwords when it is stopped', async () => {
  for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
    const { path, code } = await stopped(signal);
    assert.notEqual(code, 0);
    assert.ok(!existsSync(path), `${signal} left ${path}`);
  }
  // A step that fails, too.
  const failed = install(['', '', '', '', ''], { STUB_FAIL_LATE: 'fullnameOverride' });
  assert.notEqual(failed.status, 0);
  for (const [path] of secretFiles(failed.files)) assert.ok(!existsSync(path));
});

/** Ends a run while Helm installs the CSMS, as Ctrl+C or a closed terminal does: the whole group gets it. */
async function stopped(signal) {
  const at = prepare({ STUB_HANG: '1' }, FRESH, 'nothing');
  const child = spawn('bash', [script], { env: at.env, detached: true, stdio: ['pipe', 'ignore', 'ignore'] });
  child.stdin.on('error', () => {});
  child.stdin.end('\n\n\n\n\n');
  const ended = new Promise((resolve) => child.on('close', (code, by) => resolve(code ?? by)));
  const hanging = join(at.dir, 'hanging');
  for (let i = 0; !existsSync(hanging); i++) {
    assert.ok(i < 1500, 'the install did not start');
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  const path = secretFiles(at.dir).at(-1)[0];
  assert.match(path, /csms-secrets\.yaml$/);
  assert.ok(existsSync(path));
  process.kill(-child.pid, signal);
  return { path, code: await ended };
}

test('asks before it goes on with an Istio that misses security fixes', () => {
  const run = (pilot, answers = ['', '', '', '', ''], env = {}, cluster = FRESH) =>
    install(answers, { STUB_ISTIOD: 'deployment/istiod', STUB_ISTIOD_IMAGE: `docker.io/istio/pilot:${pilot}`, STUB_ZTUNNEL_IMAGE: '', ...env }, cluster);
  for (const old of ['1.32.1-distroless', '1.31.5', '1.30.10', '1.9.0']) {
    const no = run(old, ['', '', '', '', '', '']);
    assert.equal(no.status, 1, old);
    assert.match(no.stdout, new RegExp(`Istio ${old.replace('-distroless', '')} is installed and misses security fixes[\\s\\S]*Nothing was changed`));
    assert.doesNotMatch(no.calls, CHANGES);
    assert.equal(run(old, ['', 'y', '', '', '', '']).status, 0);
    assert.equal(run(old, undefined, { ACCEPT_OLD_ISTIO: 'true' }).status, 0);
  }
  for (const good of ['1.32.2', '1.31.6-distroless', '1.32.10', '1.33.0', '2.0.0']) {
    const quiet = run(good);
    assert.equal(quiet.status, 0, good);
    assert.doesNotMatch(quiet.stdout, /NOTE/);
  }
  // The rules are applied by ztunnel, which can be older than istiod.
  assert.match(run('1.32.2', ['', '', '', '', '', ''], { STUB_ZTUNNEL_IMAGE: 'hub/ztunnel:1.32.2 hub/ztunnel:1.32.0' }).stdout, /Istio 1\.32\.0 is installed/);
  // A version that no image names is said, and stops nothing.
  const unknown = install(['', '', '', '', ''], { STUB_ISTIOD: 'deployment/istiod', STUB_ISTIOD_IMAGE: 'hub/pilot@sha256:1234', STUB_ZTUNNEL_IMAGE: '' });
  assert.equal(unknown.status, 0);
  assert.match(unknown.stdout, /version of the installed Istio is not known/);
  // An upgrade that keeps the settings says it and goes on.
  const values = { ...RUNNING, values: JSON.stringify({ old: true }) };
  const kept = run('1.31.2', [], KEEP, values);
  assert.equal(kept.status, 0, kept.stdout + kept.stderr);
  assert.match(kept.stdout, /upgraded:[\s\S]*Istio 1\.31\.2 is installed/);
  assert.doesNotMatch(run('1.32.2', [], KEEP, values).stdout, /NOTE/);
});
