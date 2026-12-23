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
const AMBIENT_ISTIO = { STUB_ISTIOD: 'deployment/istiod', STUB_AMBIENT_ENV: 'true', STUB_CNI: 'x', STUB_ZTUNNEL: 'x' };

/**
 * What the stub cluster holds, one file per entry. The stub helm changes it as the real one would,
 * so a test can stop a run halfway and start the next one on the result.
 */
const RUNNING = { history: 'deployed', mesh: 'none', mode: 'none', stored: 'none', policies: 'false', rotation: 'false', postgresql: 'none', redis: 'none', memory: '192Mi', tls: 'false', listener: 'HTTP', oldpods: '0', scheme: 'redis', options: '', secret: 'evtivity-secrets', gateway: 'true', certificate: 'evtivity-ocpp-tls' };
const FRESH = { ...RUNNING, history: 'none', memory: 'none' };
const ENCRYPTED = { ...RUNNING, mesh: 'ambient', mode: 'STRICT', stored: 'ambient', postgresql: 'ambient', redis: 'ambient', memory: '768Mi' };

const STUB = `#!/bin/sh
tool=$(basename "$0")
echo "$tool $*" >> "$STUB_DIR/calls"
has() { cat "$STUB_DIR/$1"; }
installed() { [ "$(has history)" != none ]; }
case "$tool $*" in
  *"$STUB_FAIL"*) echo "the cluster said no"; exit 1 ;;
  "kubectl get gatewayclass eg"*) exit 1 ;;
  "kubectl get gateways.gateway"*) echo "$STUB_PROTOCOLS" ;;
  "kubectl get secret evtivity-redis-tls"*) installed || exit 1 ;;
  "kubectl get secret evtivity-ocpp-tls evtivity-css-tls"*) installed || exit 1 ;;
  "kubectl get secret evtivity-ocpp-tls --namespace"*) printf '%s' "$STUB_CERTIFICATE" ;;
  "kubectl get secret evtivity-credentials"*rotation-phase*) printf '%s' "$STUB_PHASE" ;;
  "kubectl get secret"*)
    installed || exit 0
    case "$*" in *"secret evtivity-credentials"* | *"secret $(has secret) "* | *"secret evtivity-postgresql"* | *"secret evtivity-redis "* | *"secret evtivity-grafana"*) ;; *) exit 1 ;; esac
    key=$(echo "$*" | sed 's/.*data.\\([A-Za-z_-]*\\).*/\\1/'); when=stored
    case "$*" in *"secret evtivity-credentials"*) when=rotated ;; esac
    case "$key" in
      REDIS_URL_*) printf '%s://x:%s-%s@evtivity-redis-master:6379' "$(has scheme)" "$when" "$key" ;;
      *DATABASE_URL) printf 'postgres://evtivity:%s-owner@evtivity-postgresql:5432/evtivity%s' "$when" "$(has options)" ;;
      *) printf '%s-of-the-first-run-0123456789ab' "$key" ;;
    esac | base64 ;;
  "kubectl get deployment --namespace evtivity"*dataplane-mode*) [ "$(has mesh)" != ambient ] || echo "ambient ambient" ;;
  "kubectl get deployment --namespace evtivity"*/version*)
    if grep -q '^helm upgrade evtivity ' "$STUB_DIR/calls"; then printf 0.2.0; else printf 0.1.56; fi ;;
  "kubectl get deployment -l app=istiod"*PILOT_ENABLE_AMBIENT*) echo "$STUB_AMBIENT_ENV" ;;
  "kubectl get deployment -l app=istiod"*) echo "$STUB_ISTIOD" ;;
  "kubectl get deployment evtivity-"*) echo "$STUB_MONITORING" ;;
  "kubectl get peerauthentication evtivity-api"*) [ "$(has mode)" = none ] || has mode ;;
  "kubectl get cronjob"*) [ "$(has rotation)" = false ] || echo cronjob ;;
  "kubectl get networkpolicy"*) [ "$(has policies)" = false ] || echo networkpolicy ;;
  "kubectl get statefulset evtivity-postgresql"*) [ "$(has memory)" = none ] || has memory ;;
  "kubectl get pods -A -l k8s-app=istio-cni-node"*) echo "$STUB_CNI" ;;
  "kubectl get pods -A -l app=ztunnel"*) echo "$STUB_ZTUNNEL" ;;
  "kubectl get pods --namespace evtivity -l app.kubernetes.io/instance=evtivity-"*)
    database=$(echo "$*" | sed 's/.*name=\\([a-z]*\\),.*/\\1/'); installed || exit 0
    case "$*" in
      *"!=ambient"*) [ "$(has "$database")" = ambient ] || echo "pod/$database" ;;
      *) [ "$(has "$database")" != ambient ] || echo "pod/$database" ;;
    esac ;;
  "kubectl get pods --namespace evtivity"*"!=ambient"*)
    left=$(has oldpods); [ "$left" = 0 ] || { echo pod/old; echo $((left - 1)) > "$STUB_DIR/oldpods"; } ;;
  "kubectl get nodes"*) echo "$STUB_NODE" ;;
  "kubectl get pod evtivity-network-check"*) printf '%s' "$STUB_CHECK" ;;
  "kubectl config current-context") echo "$STUB_CONTEXT" ;;
  "kubectl apply -f -") cat >> "$STUB_DIR/calls" ;;
  "kubectl create secret generic"*)
    for arg in "$@"; do case "$arg" in --from-file=*) f="\${arg#--from-file=}"; cp "\${f#*=}" "$STUB_DIR/$4-\${f%%=*}" ;; esac; done ;;
  "helm repo add"*) env | grep '^HELM_REPOSITORY' >> "$STUB_DIR/calls" ;;
  "helm version"*) printf '%s' "\${STUB_HELM:-v3.14.0}" ;;
  "helm status"*) installed || exit 1 ;;
  "helm history"*)
    installed || exit 1
    printf 'REVISION\\tUPDATED\\tSTATUS\\tCHART\\n1\\tWed Dec 23\\t%s\\tevtivity-csms\\n' "$(has history)" ;;
  "helm uninstall evtivity "*) echo none > "$STUB_DIR/history" ;;
  "helm get values evtivity-redis"*) printf 'password: %s\\n' "\${STUB_REDIS_VALUES:-stored-REDIS_URL_API}" ;;
  "helm get values"*)
    printf '{"css":{"env":{"mode":"standby"}},"dependencies":{"postgresHost":"%s","postgresPort":5432,"redisHost":"%s","redisPort":6379},"gatewayAPI":{"gateway":{"annotations":{},"create":%s,"listeners":[{"port":1,"protocol":"%s"}]}},"istio":{"enabled":true,"mesh":"%s","peerAuthentication":{"mode":"STRICT"}},"ocpp":{"tls":{"certSecret":"%s","enabled":true,"port":8443}},"redisTls":{"caKey":"ca.crt","caSecret":"evtivity-redis-tls","enabled":%s},"secrets":{"create":true,"databaseUrl":"","existingSecret":"%s","redisUrls":{}}}\\n' \\
      "\${STUB_POSTGRES:-evtivity-postgresql}" "\${STUB_REDIS:-evtivity-redis-master}" "$(has gateway)" "$(has listener)" "$(has stored)" "$(has certificate)" "$(has tls)" "$(has secret | sed 's/^evtivity-secrets$//')" ;;
  "helm upgrade --install evtivity-postgresql"* | "helm upgrade --install evtivity-redis"*)
    name=\${3#evtivity-}; label=none
    case "$*" in *dataplane-mode=ambient*) label=ambient ;; esac
    echo "$label" > "$STUB_DIR/$name"
    [ "$name" = redis ] || echo 768Mi > "$STUB_DIR/memory" ;;
  "helm upgrade "*)
    [ "$3" != evtivity ] || { echo none > "$STUB_DIR/stored"; echo false > "$STUB_DIR/rotation"; }
    mode=STRICT
    for arg in "$@"; do case "$arg" in
      istio.mesh=*) echo "\${arg#*=}" > "$STUB_DIR/stored" ;;
      istio.peerAuthentication.mode=*) mode=\${arg#*=} ;;
      networkPolicy.enabled=*) echo "\${arg#*=}" > "$STUB_DIR/policies" ;;
      credentialRotation.enabled=*) echo "\${arg#*=}" > "$STUB_DIR/rotation" ;;
      redisTls.enabled=*) echo "\${arg#*=}" > "$STUB_DIR/tls" ;;
    esac; done
    has stored > "$STUB_DIR/new"; mv "$STUB_DIR/new" "$STUB_DIR/mesh"
    if [ "$(has mesh)" = ambient ]; then echo "$mode" > "$STUB_DIR/mode"; else echo none > "$STUB_DIR/mode"; fi
    echo deployed > "$STUB_DIR/history" ;;
esac
`;

/** Runs the script on a cluster (or on the one an earlier run left, its "cluster"). */
function install(answers, env = {}, cluster = FRESH, failOn = 'nothing') {
  const dir = mkdtempSync(join(tmpdir(), 'install-'));
  dirs.push(dir);
  writeFileSync(join(dir, 'calls'), '');
  for (const [name, value] of Object.entries(cluster)) writeFileSync(join(dir, name), `${value}\n`);
  for (const name of ['helm', 'kubectl']) {
    writeFileSync(join(dir, name), STUB);
    chmodSync(join(dir, name), 0o755);
  }
  // The real openssl, with its calls written down.
  writeFileSync(join(dir, 'openssl'), `#!/bin/sh\necho "openssl $*" >> "${dir}/calls"\nPATH="\${PATH#*:}" exec openssl "$@"\n`);
  chmodSync(join(dir, 'openssl'), 0o755);
  // Waiting costs no time here.
  writeFileSync(join(dir, 'sleep'), '#!/bin/sh\n');
  chmodSync(join(dir, 'sleep'), 0o755);
  const run = spawnSync('bash', [script], {
    input: answers.map((answer) => `${answer}\n`).join(''),
    encoding: 'utf8',
    env: { PATH: `${dir}:${process.env.PATH}`, HOME: dir, STUB_DIR: dir, STUB_FAIL: failOn, STUB_CONTEXT: 'other', ...ANSWERED, ...env },
  });
  const calls = readFileSync(join(dir, 'calls'), 'utf8');
  const releases = calls.split('\n').filter((l) => l.includes('--set fullnameOverride'));
  const after = Object.fromEntries(Object.keys(cluster).map((name) => [name, readFileSync(join(dir, name), 'utf8').trim()]));
  return { ...run, files: dir, calls, releases, release: releases[0], cluster: after };
}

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

const STEP_1 = /istio\.enabled=true --set istio\.mesh=ambient --set networkPolicy\.enabled=false --set istio\.peerAuthentication\.mode=PERMISSIVE$/;

test('turns the encryption on and off for a running install in two steps', () => {
  for (const [env, before, mesh] of [
    [{ ENCRYPT_TRAFFIC: 'true' }, RUNNING, 'ambient'],
    [{ ENCRYPT_TRAFFIC: 'false' }, ENCRYPTED, 'none'],
  ]) {
    const run = install(['', '', '', '', ''], { ...env, ...AMBIENT_ISTIO }, before);
    assert.equal(run.status, 0, run.stdout + run.stderr);
    assert.equal(run.releases.length, 2);
    assert.match(run.releases[0], STEP_1);
    assert.match(run.releases[1], new RegExp(`istio\\.mesh=${mesh} `));
    assert.doesNotMatch(run.releases[1], /PERMISSIVE/);
    const wait = run.calls.indexOf('rollout status deployment -l');
    assert.ok(run.calls.indexOf(run.releases[0]) < wait && wait < run.calls.lastIndexOf(run.releases[1]));
    // The databases never leave the mesh, so an interrupted switch leaves none outside.
    assert.equal(run.cluster.postgresql, 'ambient');
    assert.equal(run.cluster.redis, 'ambient');
    assert.match(run.stdout, mesh === 'ambient' ? /services: encrypted/ : /services: not encrypted and not restricted/);
  }
});

test('adds the rules only after the last old pod is gone', () => {
  const run = install(['', '', '', '', ''], { ENCRYPT_TRAFFIC: 'true', ...AMBIENT_ISTIO }, { ...RUNNING, oldpods: '2' });
  assert.equal(run.status, 0, run.stderr);
  const between = run.calls.slice(run.calls.indexOf(run.releases[0]) + run.releases[0].length, run.calls.lastIndexOf(run.releases[1]));
  assert.equal(between.match(/kubectl get pods --namespace evtivity .*!=ambient/g).length, 3);
});

test('says before a database restarts, and only then', () => {
  const env = { ...AMBIENT_ISTIO };
  const out = (values, cluster) => install(['', '', '', '', ''], { ...env, ...values }, cluster).stdout;
  assert.match(out({ ENCRYPT_TRAFFIC: 'true' }, { ...RUNNING, memory: '768Mi' }), /restarts now, once: it joins the mesh\./);
  assert.match(out({}, RUNNING), /restarts now, once: PostgreSQL gets more memory\./);
  assert.doesNotMatch(out({}, { ...RUNNING, memory: '768Mi' }), /restarts now/);
  assert.doesNotMatch(out({}, FRESH), /restarts now/);
  const rotated = { ...RUNNING, memory: '768Mi', rotation: 'true' };
  assert.match(out({}, rotated), /restarts now, once: Redis takes over the rotated passwords\./);
  assert.doesNotMatch(out({ STUB_REDIS_VALUES: 'rotated-REDIS_URL_API' }, rotated), /restarts now/);
});

test('keeps the encryption and the network policies of the first run', () => {
  const mesh = install(['', '', '', '', '', ''], { ...ASKED, ...AMBIENT_ISTIO }, ENCRYPTED);
  assert.equal(mesh.status, 0, mesh.stderr);
  assert.equal(mesh.releases.length, 1);
  assert.match(mesh.release, /istio\.mesh=ambient/);
  const policies = install(['2', '', '', '', '', ''], { ...ASKED, STUB_CHECK: 'Failed' }, { ...RUNNING, policies: 'true' });
  assert.equal(policies.status, 0, policies.stderr);
  assert.match(policies.release, /networkPolicy\.enabled=true /);
});

test('takes yes and no in any form, and asks again for anything else', () => {
  for (const yes of ['Y', 'yes', 'YES']) {
    const run = install(['', 'maybe', yes, '', '', '', ''], { ...ASKED });
    assert.equal(run.status, 0, run.stderr);
    assert.match(run.stderr, /Please answer yes or no/);
    assert.match(run.release, /istio\.mesh=ambient/);
    // On an encrypted install the same answers keep it.
    const kept = install(['', yes, '', '', '', ''], { ...ASKED, ...AMBIENT_ISTIO }, ENCRYPTED);
    assert.equal(kept.cluster.mesh, 'ambient');
    assert.equal(install([yes], { ...ASKED, KEEP_SETTINGS: undefined }, RUNNING).releases.length, 0);
  }
  for (const no of ['N', 'No']) assert.match(install(['', no, '', '', '', ''], ASKED).release, /istio\.mesh=none/);
  for (const [name, value] of [['KEEP_SETTINGS', 'yes'], ['KEEP_SETTINGS', 'Y']]) {
    const run = install([], { ...ASKED, [name]: value }, RUNNING);
    assert.equal(run.status, 0, run.stderr);
    assert.match(run.calls, /reset-then-reuse-values/);
  }
  for (const name of ['KEEP_SETTINGS', 'ENCRYPT_TRAFFIC', 'NETWORK_POLICY', 'CREDENTIAL_ROTATION', 'REDIS_TLS', 'CSMS_WAIT']) {
    const run = install(['', '', '', '', ''], { [name]: 'on please' }, RUNNING);
    assert.equal(run.status, 1);
    assert.match(run.stdout, new RegExp(`${name}=on please is not valid. Use true or false. Nothing was changed`));
    assert.equal(run.calls, '');
  }
});

test('a plain no turns no protection off', () => {
  const policies = { ...RUNNING, policies: 'true' };
  const run = (answers, cluster, env = {}) => install(answers, { ...ASKED, ...AMBIENT_ISTIO, STUB_CHECK: 'Failed', ...env }, cluster);
  for (const words of ['', 'yes']) {
    assert.equal(run(['1', 'n', words, '', '', '', ''], ENCRYPTED).cluster.mesh, 'ambient');
    assert.equal(run(['2', 'n', words, '', '', '', ''], policies).cluster.policies, 'true');
    // The other gateway would take the protection away.
    for (const [gateway, cluster] of [['2', ENCRYPTED], ['1', policies]]) {
      const other = run([gateway, words, '', '', '', '', ''], cluster);
      assert.equal(other.status, 1);
      assert.match(other.stdout, /so it stays\. Nothing was changed/);
      assert.doesNotMatch(other.calls, CHANGES);
    }
  }
  assert.equal(run(['1', 'n', 'turn off', '', '', '', ''], ENCRYPTED).cluster.mesh, 'none');
  assert.equal(run(['2', 'n', 'turn off', '', '', '', ''], policies).cluster.policies, 'false');
  assert.equal(run(['1', '', '', '', '', ''], ENCRYPTED, { ENCRYPT_TRAFFIC: 'false' }).cluster.mesh, 'none');
});

test('a full second run keeps the passwords the pods use', () => {
  const url = (service, when) => new RegExp(`secrets\\.redisUrls\\.${service}=redis:\\/\\/${service}:${when}-REDIS_URL_${service.toUpperCase()}@`);
  const second = install(['', '', '', '', ''], {}, RUNNING);
  const rotated = install(['', '', '', '', ''], {}, { ...RUNNING, rotation: 'true' });
  for (const service of ['api', 'ocpp', 'ocpi', 'worker', 'css']) {
    assert.match(second.release, url(service, 'stored'));
    assert.match(rotated.release, url(service, 'rotated'));
  }
  assert.match(second.calls, /evtivity-redis .*auth\.password=redis-password-of-the-first-run/);
  // Rotation stays on, and the owner password is the one it set.
  assert.match(rotated.release, /credentialRotation\.enabled=true/);
  assert.match(rotated.release, /databaseUrl=postgres:\/\/evtivity:rotated-owner@/);
  assert.doesNotMatch(rotated.calls, /delete secret evtivity-credentials/);
  const off = install(['', '', '', '', ''], { CREDENTIAL_ROTATION: 'false' }, { ...RUNNING, rotation: 'true' });
  assert.match(off.release, url('api', 'rotated'));
  assert.ok(off.calls.indexOf('delete secret evtivity-credentials') > off.calls.indexOf(off.release));

  const running = install(['', '', '', '', ''], { STUB_PHASE: 'pending-rollout' }, { ...RUNNING, rotation: 'true' });
  assert.equal(running.status, 1);
  assert.match(running.stdout, /rotation has not finished/);
  assert.doesNotMatch(running.calls, CHANGES);
  const other = install(['', '', '', '', ''], { REDIS_API_PASSWORD: 'mine' }, { ...RUNNING, rotation: 'true' });
  assert.equal(other.status, 1);
  assert.match(other.stdout, /REDIS_API_PASSWORD differs from the password in use/);
  assert.doesNotMatch(other.calls, CHANGES);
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
  // No answer is no success.
  const unknown = install(['2', 'y', '', '', '', ''], ASKED, FRESH, 'rollout status deployment/evtivity-csms');
  assert.match(unknown.stdout, /could not check whether the cluster enforces/);
});

test('refuses a protection that the gateway does not have', () => {
  for (const [gateway, env] of [
    ['1', { NETWORK_POLICY: 'true' }],
    ['2', { ENCRYPT_TRAFFIC: 'true' }],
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
    const run = install([''], { ...ASKED, KEEP_SETTINGS: undefined }, { ...RUNNING, history: status });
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
  const run = (version) => install([], { ...ASKED, KEEP_SETTINGS: 'true', STUB_HELM: version }, RUNNING);
  for (const old of ['v3.12.0', 'v3.9.4']) {
    assert.equal(run(old).status, 1);
    assert.match(run(old).stdout, /needs Helm 3\.14 or later/);
    assert.doesNotMatch(run(old).calls, /upgrade/);
  }
  for (const recent of ['v3.14.0', 'v3.22.1', 'v4.0.1']) assert.equal(run(recent).status, 0);
});

const KEEP = { ...ASKED, KEEP_SETTINGS: 'true' };

test('finishes an encryption that stopped between its two steps', () => {
  // A real interruption: the wait between the steps fails, and the next run starts on the result.
  const full = { ENCRYPT_TRAFFIC: 'true', ...AMBIENT_ISTIO };
  const stopped = install(['', '', '', '', ''], full, RUNNING, 'rollout status deployment');
  assert.notEqual(stopped.status, 0);
  assert.equal(stopped.cluster.mode, 'PERMISSIVE');
  const run = install([], KEEP, stopped.cluster);
  assert.equal(run.status, 0, run.stdout + run.stderr);
  assert.equal(run.cluster.mode, 'STRICT');
  assert.match(run.stdout, /services: encrypted/);
  const upgrade = run.calls.split('\n').filter((l) => l.startsWith('helm upgrade'));
  assert.equal(upgrade.length, 1);
  assert.match(upgrade[0], /--reset-then-reuse-values --set istio\.enabled=true --set istio\.mesh=ambient --set istio\.peerAuthentication\.mode=STRICT /);
  const wait = run.calls.indexOf('rollout status deployment');
  assert.ok(wait > 0 && wait < run.calls.indexOf(upgrade[0]));
  // The full setup finishes it too.
  assert.equal(install(['', '', '', '', ''], full, stopped.cluster).cluster.mode, 'STRICT');

  // Turning it off, stopped at the same place: the databases are still inside, so STRICT is true.
  const stoppedOff = install(['', '', '', '', ''], { ENCRYPT_TRAFFIC: 'false', ...AMBIENT_ISTIO }, ENCRYPTED, 'rollout status deployment');
  assert.equal(stoppedOff.cluster.mode, 'PERMISSIVE');
  const on = install([], KEEP, stoppedOff.cluster);
  assert.equal(on.status, 0, on.stdout);
  assert.match(on.stdout, /services: encrypted/);
  assert.equal(on.cluster.postgresql, 'ambient');

  for (const failOn of ['rollout status deployment', 'get values', 'get deployment --namespace']) {
    const failed = install([], KEEP, stopped.cluster, failOn);
    assert.notEqual(failed.status, 0);
    assert.doesNotMatch(failed.calls, /helm upgrade/);
  }
});

test('never calls it encrypted while a bundled database is outside the mesh', () => {
  for (const name of ['postgresql', 'redis']) {
    for (const mode of ['STRICT', 'PERMISSIVE']) {
      const keep = install([], KEEP, { ...ENCRYPTED, mode, [name]: 'none' });
      assert.equal(keep.status, 1);
      assert.match(keep.stdout, new RegExp(`only encrypted in part. Not in the mesh: ${name}\\.`));
      assert.match(keep.stdout, /ENCRYPT_TRAFFIC=true bash /);
      assert.doesNotMatch(keep.calls, /helm upgrade/);
    }
    // The full setup moves it in.
    const full = install(['', '', '', '', ''], { ENCRYPT_TRAFFIC: 'true', ...AMBIENT_ISTIO }, { ...ENCRYPTED, [name]: 'none' });
    assert.equal(full.status, 0, full.stdout);
    assert.equal(full.cluster[name], 'ambient');
    // An encryption with a gap counts as not finished.
    assert.equal(full.releases.length, 2);
    // An external server is no pod of ours, whatever its name starts with.
    const external = { [name === 'redis' ? 'STUB_REDIS' : 'STUB_POSTGRES']: `evtivity-${name === 'redis' ? 'redis-master' : name}.example.com` };
    assert.equal(install([], { ...KEEP, ...external }, { ...ENCRYPTED, [name]: 'none' }).status, 0);
  }
});

test('an upgrade that keeps the settings names a finished encryption and waits for nothing', () => {
  const run = install([], KEEP, ENCRYPTED);
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.calls, /helm upgrade evtivity .*istio\.mesh=ambient .*mode=STRICT/);
  assert.doesNotMatch(run.calls, /rollout status/);
});

test('an upgrade that keeps the settings refuses every variable it would not apply', () => {
  const cases = [
    [{ ENCRYPT_TRAFFIC: 'true' }, RUNNING], [{ ENCRYPT_TRAFFIC: 'false' }, ENCRYPTED],
    [{ NETWORK_POLICY: 'true' }, RUNNING], [{ NETWORK_POLICY: 'false' }, { ...RUNNING, policies: 'true' }],
    [{ CREDENTIAL_ROTATION: 'true' }, RUNNING], [{ CREDENTIAL_ROTATION: 'false' }, { ...RUNNING, rotation: 'true' }],
    [{ REDIS_TLS: 'true' }, RUNNING], [{ REDIS_TLS: 'false' }, { ...RUNNING, tls: 'true' }],
    ...[
      'REDIS_TLS_ISSUER', 'REDIS_TLS_ISSUER_KIND', 'REDIS_TLS_CA_SECRET', 'OCPP_TLS_HOSTS', 'OCPP_TLS_IPS', 'POSTGRES_HOST', 'POSTGRES_PORT',
      'POSTGRES_USER', 'POSTGRES_PASSWORD', 'POSTGRES_DB', 'REDIS_HOST', 'REDIS_PORT', 'REDIS_PASSWORD', 'REDIS_API_PASSWORD', 'JWT_SECRET',
      'SETTINGS_ENCRYPTION_KEY', 'GRAFANA_ADMIN_PASSWORD', 'POSTGRES_CHART_VERSION', 'REDIS_CHART_VERSION', 'ISTIO_VERSION', 'ISTIO_PLATFORM',
    ].map((name) => [{ [name]: 'another-value' }, RUNNING]),
  ];
  for (const [env, cluster] of cases) {
    const run = install([], { ...KEEP, ...env }, cluster);
    const [name, value] = Object.entries(env)[0];
    assert.equal(run.status, 1, name);
    assert.match(run.stdout, new RegExp(`${name} is set to a value[\\s\\S]*KEEP_SETTINGS=false ${name}=\\.\\.\\. bash .*install\\.sh[\\s\\S]*Nothing was changed`));
    assert.doesNotMatch(run.stdout, /another-value/);
    assert.doesNotMatch(run.calls, /helm upgrade/);
    if (value === 'true' || value === 'false') {
      const same = install([], { ...KEEP, [name]: value === 'true' ? 'false' : 'true' }, cluster);
      assert.equal(same.status, 0, `${name} ${same.stdout}`);
    }
  }
  // The values in use pass, so a script that always sets them works.
  const same = {
    POSTGRES_HOST: 'evtivity-postgresql', POSTGRES_PORT: '5432', POSTGRES_USER: 'evtivity', POSTGRES_PASSWORD: 'stored-owner', POSTGRES_DB: 'evtivity',
    REDIS_HOST: 'evtivity-redis-master', REDIS_PORT: '6379', REDIS_API_PASSWORD: 'stored-REDIS_URL_API', JWT_SECRET: 'JWT_SECRET-of-the-first-run-0123456789ab',
  };
  assert.equal(install([], { ...KEEP, ...same }, RUNNING).status, 0);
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
  assert.doesNotMatch(kept.calls, /(create|delete) secret (generic )?(evtivity-(ocpp|css)-tls|my-ocpp)/);
  // A new one goes under our own name and leaves theirs alone.
  const renewed = install(['', '', '', '', ''], { OCPP_TLS_HOSTS: 'ocpp.example.com' }, own);
  assert.match(renewed.release, /ocpp\.tls\.certSecret=evtivity-ocpp-tls /);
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
