// Runs scripts/install.sh with stub helm and kubectl commands: the questions for external servers,
// the key length check before anything is installed, and the output of a failed step.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, test } from 'node:test';
import { connect, createServer } from 'node:tls';

const script = new URL('../scripts/install.sh', import.meta.url).pathname;
// Commands that change the cluster.
const CHANGES = /install|apply|create/;
const dirs = [];
after(() => dirs.forEach((dir) => rmSync(dir, { recursive: true, force: true })));

// The questions with an answer of their own test are answered here; undefined asks them.
const ANSWERED = { KEEP_SETTINGS: 'false', ENCRYPT_TRAFFIC: 'false', NETWORK_POLICY: 'false' };
const ASKED = { ENCRYPT_TRAFFIC: undefined, NETWORK_POLICY: undefined };
// What the cluster answers when the encryption is on, and when Istio is there with all its parts.
const MESH_ON = { STUB_INSTALLED: '1', STUB_HISTORY: 'deployed', STUB_MESH: 'ambient ambient' };
const AMBIENT_ISTIO = { STUB_ISTIOD: 'deployment/istiod', STUB_AMBIENT_ENV: 'true', STUB_CNI: 'x', STUB_ZTUNNEL: 'x' };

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
  "kubectl get secret evtivity-redis-tls"*) [ -n "$STUB_INSTALLED" ] || exit 1 ;;
  "kubectl get secret evtivity-ocpp-tls evtivity-css-tls"*) [ -n "$STUB_INSTALLED" ] || exit 1 ;;
  "kubectl get secret evtivity-ocpp-tls --namespace"*) printf '%s' "$STUB_CERTIFICATE" ;;
  "kubectl get secret evtivity-secrets"*|"kubectl get secret evtivity-postgresql"*|"kubectl get secret evtivity-grafana"*)
    [ -z "$STUB_INSTALLED" ] || printf '%s-of-the-first-run-0123456789ab' "$(echo "$*" | sed 's/.*data.\\([A-Za-z_-]*\\).*/\\1/')" | base64 ;;
  "kubectl get deployment --namespace evtivity"*dataplane-mode*) echo "$STUB_MESH" ;;
  "kubectl get deployment -l app=istiod"*PILOT_ENABLE_AMBIENT*) echo "$STUB_AMBIENT_ENV" ;;
  "kubectl get deployment -l app=istiod"*) echo "$STUB_ISTIOD" ;;
  "kubectl get pods -A -l k8s-app=istio-cni-node"*) echo "$STUB_CNI" ;;
  "kubectl get pods -A -l app=ztunnel"*) echo "$STUB_ZTUNNEL" ;;
  "kubectl get nodes"*) echo "$STUB_NODE" ;;
  "kubectl get networkpolicy"*) echo "$STUB_POLICIES" ;;
  "kubectl get pod evtivity-network-check"*) printf '%s' "$STUB_CHECK" ;;
  "helm repo add"*) env | grep '^HELM_REPOSITORY' >> "${calls}" ;;
  "helm get values"*)
    if grep -q '^helm upgrade evtivity ' "${calls}"; then printf '%s\\n' "\${STUB_VALUES_AFTER:-$STUB_VALUES}"; else printf '%s\\n' "$STUB_VALUES"; fi ;;
  "kubectl get pods --namespace evtivity -l app.kubernetes.io/instance in"*) echo "$STUB_DATABASES_OUTSIDE" ;;
  "kubectl create secret generic"*)
    for arg in "$@"; do case "$arg" in --from-file=*) f="\${arg#--from-file=}"; cp "\${f#*=}" "${dir}/$4-\${f%%=*}" ;; esac; done ;;
  "helm version"*) printf '%s' "\${STUB_HELM:-v3.14.0}" ;;
  "kubectl get deployment --namespace evtivity"*/version*)
    if grep -q '^helm upgrade evtivity ' "${calls}"; then printf 0.2.0; else printf 0.1.56; fi ;;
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
  // The real openssl, with its calls written down.
  writeFileSync(join(dir, 'openssl'), `#!/bin/sh\necho "openssl $*" >> "${calls}"\nPATH="\${PATH#*:}" exec openssl "$@"\n`);
  chmodSync(join(dir, 'openssl'), 0o755);
  const run = spawnSync('bash', [script], {
    input: answers.join('\n') + '\n',
    encoding: 'utf8',
    env: { PATH: `${dir}:${process.env.PATH}`, HOME: dir, STUB_CONTEXT: 'other', ...ANSWERED, ...env },
  });
  const log = readFileSync(calls, 'utf8');
  const releases = log.split('\n').filter((l) => l.includes('--set fullnameOverride'));
  return { ...run, files: dir, calls: log, releases, release: releases[0] };
}

test('uses the bundled servers with the default answers', () => {
  const run = install(['', '', '', '', '']);
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.release, /dependencies\.postgresHost=evtivity-postgresql /);
  assert.match(run.release, /dependencies\.redisHost=evtivity-redis-master /);
  assert.match(run.calls, /helm upgrade --install evtivity-postgresql .*primary\.resourcesPreset=small/);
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

const ISTIO_PARTS = [/install istio-base base /, /install istiod istiod /, /install istio-cni cni /, /install ztunnel ztunnel /];

test('encrypts nothing with the default answers', () => {
  const run = install(['', '', '', '', '', ''], ASKED);
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.release, /istio\.enabled=true .*istio\.mesh=none .*networkPolicy\.enabled=false /);
  assert.doesNotMatch(run.calls, /istio-cni cni|ztunnel ztunnel|profile=ambient|primary\.(pod|network)|networkPolicy\.enabled=true/);
  assert.match(run.calls, /install istiod istiod .*--version 1\.32\.2 /);
  assert.match(run.calls, /install istiod istiod .*gateways\.seccompProfile\.type=RuntimeDefault/);
});

test('installs the ambient parts and puts the databases into the mesh', () => {
  const run = install(['1', 'y', '', '', '', ''], { ...ASKED, STUB_NODE: 'n1 kind://x v1.35.1 containerd://2 {}' });
  assert.equal(run.status, 0, run.stderr);
  const lines = run.calls.split('\n').filter((l) => ISTIO_PARTS.some((part) => part.test(l)));
  assert.equal(lines.length, 4);
  for (const line of lines) {
    assert.match(line, /--version 1\.32\.2 .*--set profile=ambient/);
    assert.doesNotMatch(line, /global\.platform/);
  }
  assert.match(run.calls, /evtivity-postgresql .*primary\.podLabels\.istio\\\.io\/dataplane-mode=ambient .*primary\.networkPolicy\.enabled=false/);
  assert.match(run.calls, /evtivity-redis .*master\.podLabels\.istio\\\.io\/dataplane-mode=ambient .*networkPolicy\.enabled=false/);
  // A first install needs no step between.
  assert.equal(run.releases.length, 1);
  assert.match(run.release, /istio\.mesh=ambient /);
  assert.doesNotMatch(run.release, /PERMISSIVE/);
});

test('sets the platform that the Istio documentation names', () => {
  const nodes = {
    minikube: 'minikube  v1.35.1 docker://28.4.0 {"minikube.k8s.io/name":"minikube"}',
    gke: 'gke-a gce://p/z/gke-a v1.35.1-gke.1 containerd://2.0 {"cloud.google.com/gke-nodepool":"p"}',
    k3s: 'node k3s://node v1.35.1+k3s1 containerd://2.0 {}',
    k3d: 'k3d-a-server-0 k3s://k3d-a v1.35.1+k3s1 containerd://2.0 {}',
    microk8s: 'node  v1.35.1 containerd://2.0 {"microk8s.io/cluster":"true"}',
  };
  for (const [platform, node] of Object.entries(nodes)) {
    const run = install(['', '', '', '', ''], { ENCRYPT_TRAFFIC: 'true', STUB_NODE: node });
    assert.match(run.calls, new RegExp(`install ztunnel ztunnel .*global\\.platform=${platform}\\b`));
  }
  const eks = 'ip-10 aws:///z/i-1 v1.35.1-eks-1 containerd://2.0 {"minikubes":"no"}';
  assert.doesNotMatch(install(['', '', '', '', ''], { ENCRYPT_TRAFFIC: 'true', STUB_NODE: eks }).calls, /global\.platform/);
  const openshift = install(['', '', '', '', ''], { ENCRYPT_TRAFFIC: 'true', STUB_NODE: 'n  v1.35 cri-o://1 {"node.openshift.io/os_id":"rhel"}' });
  assert.equal(openshift.status, 1);
  assert.doesNotMatch(openshift.calls, CHANGES);
});

test('stops before any change when the Istio of the cluster has no ambient parts', () => {
  for (const part of ['STUB_AMBIENT_ENV', 'STUB_CNI', 'STUB_ZTUNNEL']) {
    const run = install(['', '', '', '', ''], { ENCRYPT_TRAFFIC: 'true', ...AMBIENT_ISTIO, [part]: '' });
    assert.equal(run.status, 1);
    assert.match(run.stdout, /cannot encrypt the traffic[\s\S]*Nothing was changed/);
    assert.doesNotMatch(run.calls, CHANGES);
  }
  const complete = install(['', '', '', '', ''], { ENCRYPT_TRAFFIC: 'true', ...AMBIENT_ISTIO });
  assert.equal(complete.status, 0, complete.stderr);
  assert.doesNotMatch(complete.calls, /install istio/);
  // Without the encryption any Istio will do.
  assert.equal(install(['', '', '', '', ''], { STUB_ISTIOD: 'deployment/istiod' }).status, 0);
});

test('turns the encryption on and off for a running install in two steps', () => {
  const step = /istio\.enabled=true --set istio\.mesh=ambient --set networkPolicy\.enabled=false --set istio\.peerAuthentication\.mode=PERMISSIVE$/;
  const running = { STUB_INSTALLED: '1', STUB_HISTORY: 'deployed' };
  for (const [env, mesh] of [
    [{ ...running, ENCRYPT_TRAFFIC: 'true', ...AMBIENT_ISTIO }, 'ambient'],
    [{ ...MESH_ON, ENCRYPT_TRAFFIC: 'false', ...AMBIENT_ISTIO }, 'none'],
  ]) {
    const run = install(['', '', '', '', ''], env);
    assert.equal(run.status, 0, run.stderr);
    assert.equal(run.releases.length, 2);
    assert.match(run.stdout, /The bundled databases restart now, once/);
    assert.match(run.releases[0], step);
    assert.match(run.releases[1], new RegExp(`istio\\.mesh=${mesh} `));
    assert.doesNotMatch(run.releases[1], /PERMISSIVE/);
    const wait = run.calls.indexOf('rollout status deployment -l');
    assert.ok(run.calls.indexOf(run.releases[0]) < wait && wait < run.calls.lastIndexOf(run.releases[1]));
  }
});

test('keeps the encryption and the network policies of the first run', () => {
  const mesh = install(['', '', '', '', '', ''], { ...ASKED, ...MESH_ON, ...AMBIENT_ISTIO });
  assert.equal(mesh.status, 0, mesh.stderr);
  assert.equal(mesh.releases.length, 1);
  assert.match(mesh.release, /istio\.mesh=ambient/);
  const policies = install(['2', '', '', '', '', ''], { ...ASKED, STUB_INSTALLED: '1', STUB_POLICIES: 'networkpolicy/evtivity-api', STUB_CHECK: 'Failed' });
  assert.equal(policies.status, 0, policies.stderr);
  assert.match(policies.release, /networkPolicy\.enabled=true /);
});

test('restricts the traffic behind Envoy Gateway and checks that the cluster does it', () => {
  const run = (answer, env) => install(['2', answer, '', '', '', ''], { ...ASKED, ...env });
  const on = run('y', { STUB_CHECK: 'Failed' });
  assert.equal(on.status, 0, on.stderr);
  assert.match(on.release, /istio\.mesh=none .*networkPolicy\.enabled=true /);
  assert.match(on.calls, /evtivity-postgresql .*primary\.networkPolicy\.enabled=false/);
  assert.match(on.calls, /evtivity-redis .*networkPolicy\.enabled=false/);
  assert.match(on.calls, /image: busybox:[0-9.]+@sha256:[0-9a-f]{64}\n/);
  assert.match(on.stdout, /Network policies: enforced/);
  const open = run('y', { STUB_CHECK: 'Succeeded' });
  assert.equal(open.status, 0);
  assert.match(open.stdout, /WARNING: the network of this cluster does not enforce/);
  const off = run('', { STUB_CHECK: 'Succeeded' });
  assert.match(off.release, /networkPolicy\.enabled=false /);
  assert.doesNotMatch(off.calls, /network-check|networkPolicy\.enabled=true|primary\.networkPolicy/);
});

test('refuses a protection that the gateway does not have, or a value it does not know', () => {
  for (const [gateway, env] of [
    ['1', { NETWORK_POLICY: 'true' }],
    ['2', { ENCRYPT_TRAFFIC: 'true' }],
    ['1', { ENCRYPT_TRAFFIC: 'yes' }],
  ]) {
    const run = install([gateway, '', '', '', ''], env);
    assert.equal(run.status, 1);
    assert.match(run.stdout, /ENCRYPT_TRAFFIC=true needs Istio/);
    assert.doesNotMatch(run.calls, CHANGES);
  }
});

test('does not use the Helm repositories of the user', () => {
  const { calls } = install(['', '', '', '', '']);
  assert.match(calls, /HELM_REPOSITORY_CONFIG=.*\/helm\/repositories\.yaml/);
  assert.match(calls, /HELM_REPOSITORY_CACHE=.*\/helm\/cache/);
});

test('upgrades a working install and keeps its settings with the default answer', () => {
  for (const status of ['deployed', 'superseded']) {
    const run = install([''], { ...ASKED, KEEP_SETTINGS: undefined, STUB_HISTORY: status, STUB_INSTALLED: '1' });
    assert.equal(run.status, 0, run.stderr);
    const changes = run.calls.split('\n').filter((l) => CHANGES.test(l) || /upgrade|delete/.test(l));
    assert.equal(changes.length, 1);
    assert.match(changes[0], /^helm upgrade evtivity \/\S+ --namespace evtivity --reset-then-reuse-values --wait --timeout 15m$/);
    assert.match(run.stdout, /upgraded: 0\.1\.56 -> 0\.2\.0/);
    assert.doesNotMatch(run.stdout, /gateway implementation|Admin password/);
  }
});

test('goes through every question when the settings may be reset, and never asks on a first install', () => {
  const env = { KEEP_SETTINGS: undefined, STUB_INSTALLED: '1', STUB_HISTORY: 'deployed' };
  const run = install(['n', '', '', '', '', ''], env);
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.stdout, /settings that you added outside this script are reset/);
  assert.doesNotMatch(run.calls, /reset-then-reuse-values/);
  assert.match(run.release, /dependencies\.postgresHost=evtivity-postgresql /);
  for (const first of [{}, { STUB_HISTORY: 'failed' }]) {
    const fresh = install(['', '', '', '', ''], { KEEP_SETTINGS: undefined, ...first });
    assert.equal(fresh.status, 0, fresh.stderr);
    assert.doesNotMatch(fresh.calls, /reset-then-reuse-values/);
  }
});

test('names the Helm version that keeping the settings needs', () => {
  const run = (version) => install([], { KEEP_SETTINGS: 'true', STUB_HISTORY: 'deployed', STUB_INSTALLED: '1', STUB_HELM: version });
  for (const old of ['v3.12.0', 'v3.9.4']) {
    assert.equal(run(old).status, 1);
    assert.match(run(old).stdout, /needs Helm 3\.14 or later/);
    assert.doesNotMatch(run(old).calls, /upgrade/);
  }
  for (const recent of ['v3.14.0', 'v3.22.1', 'v4.0.1']) assert.equal(run(recent).status, 0);
});

/** helm get values --all -o json, as Helm prints it. */
const values = (mesh, mode, policies = false) =>
  JSON.stringify({
    css: { env: { mode: 'standby' } },
    istio: { enabled: mesh !== undefined, ...(mesh && { mesh }), peerAuthentication: { mode } },
    networkPolicy: { enabled: policies, gatewayFrom: [] },
  });
const KEEP = { ...ASKED, KEEP_SETTINGS: 'true', STUB_HISTORY: 'deployed', STUB_INSTALLED: '1' };

test('finishes an encryption that stopped between its two steps', () => {
  const open = { ...KEEP, STUB_VALUES: values('ambient', 'PERMISSIVE') };
  const run = install([], { ...open, STUB_VALUES_AFTER: values('ambient', 'STRICT') });
  assert.equal(run.status, 0, run.stderr);
  const upgrade = run.calls.split('\n').filter((l) => l.startsWith('helm upgrade'));
  assert.equal(upgrade.length, 1);
  assert.match(upgrade[0], /--reset-then-reuse-values --set istio\.enabled=true --set istio\.mesh=ambient --set istio\.peerAuthentication\.mode=STRICT /);
  // The rules come only after every pod joined.
  const wait = run.calls.indexOf('rollout status deployment');
  assert.ok(wait > 0 && wait < run.calls.indexOf(upgrade[0]));

  // Never a success in the open state.
  const stillOpen = install([], open);
  assert.equal(stillOpen.status, 1);
  assert.match(stillOpen.stdout, /not protected yet/);
  const noDatabase = install([], { ...open, STUB_DATABASES_OUTSIDE: 'pod/evtivity-redis-master-0' });
  assert.equal(noDatabase.status, 1);
  assert.match(noDatabase.stdout, /ENCRYPT_TRAFFIC=true bash /);
  assert.doesNotMatch(noDatabase.calls, /helm upgrade/);
  const failedWait = install([], open, 'rollout status deployment');
  assert.notEqual(failedWait.status, 0);
  assert.doesNotMatch(failedWait.calls, /helm upgrade/);
  const unread = install([], open, 'get values');
  assert.equal(unread.status, 1);
  assert.doesNotMatch(unread.calls, /helm upgrade/);
});

test('an upgrade that keeps the settings names a finished encryption and waits for nothing', () => {
  const run = install([], { ...KEEP, STUB_VALUES: values('ambient', 'STRICT') });
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.calls, /helm upgrade evtivity .*istio\.mesh=ambient .*mode=STRICT/);
  assert.doesNotMatch(run.calls, /rollout status/);
});

test('refuses a protection from the environment that the kept settings do not have', () => {
  const plain = values(undefined, 'STRICT');
  const cases = [
    [{ ENCRYPT_TRAFFIC: 'true' }, plain],
    [{ ENCRYPT_TRAFFIC: 'false' }, values('ambient', 'STRICT')],
    [{ NETWORK_POLICY: 'true' }, plain],
    [{ NETWORK_POLICY: 'false' }, values(undefined, 'STRICT', true)],
  ];
  for (const [env, stored] of cases) {
    const run = install([], { ...KEEP, ...env, STUB_VALUES: stored });
    const [name, value] = Object.entries(env)[0];
    assert.equal(run.status, 1);
    assert.match(run.stdout, new RegExp(`KEEP_SETTINGS=false ${name}=${value} bash .*/scripts/install\\.sh`));
    assert.doesNotMatch(run.calls, /helm upgrade/);
    // The value that is installed already changes nothing.
    const same = install([], { ...KEEP, [name]: value === 'true' ? 'false' : 'true', STUB_VALUES: stored });
    assert.equal(same.status, 0, same.stderr);
  }
});

test('never sets an install that serves HTTPS back to HTTP', () => {
  const https = JSON.stringify({ gatewayAPI: { gateway: { create: true, listeners: [{ name: 'https', port: 443, protocol: 'HTTPS' }] } } });
  const env = { STUB_HISTORY: 'deployed', STUB_INSTALLED: '1', STUB_VALUES: https };
  const reset = install(['', '', '', '', ''], env);
  assert.equal(reset.status, 1);
  assert.match(reset.stdout, /serves HTTPS[\s\S]*Nothing was changed/);
  assert.doesNotMatch(reset.calls, /install|apply|create|upgrade/);
  assert.equal(install([], { ...KEEP, ...env }).status, 0);
  // Unread values are no reason to go on either.
  assert.equal(install(['', '', '', '', ''], env, 'get values').status, 1);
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
  const env = { STUB_INSTALLED: '1', STUB_HISTORY: 'deployed', STUB_VALUES: '{}' };
  assert.match(install(['', '', '', '', ''], { ...env, STUB_CERTIFICATE: certificate('sha1') }).stdout, /explicit curve parameters/);
  const good = install(['', '', '', '', ''], { ...env, STUB_CERTIFICATE: certificate('sha256') });
  assert.doesNotMatch(good.stdout, /WARNING/);
  assert.doesNotMatch(good.calls, /rollout restart/);
  const renewed = install(['', '', '', '', ''], { ...env, OCPP_TLS_HOSTS: 'ocpp.example.com' });
  assert.match(renewed.calls, /rollout restart deployment\/evtivity-ocpp deployment\/evtivity-css/);
});
