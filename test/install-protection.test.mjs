// scripts/install.sh: turning the encryption and the network policies on and off, and never losing
// them without a word.
import assert from 'node:assert/strict';
import { availableParallelism } from 'node:os';
import { test } from 'node:test';
import { AMBIENT_ISTIO, ASKED, CHANGES, ENCRYPTED, FRESH, install, installAsync, KEEP, RUNNING, script } from './install-stub.mjs';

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
    assert.ok(run.calls.indexOf(run.releaseCalls[0]) < wait && wait < run.calls.lastIndexOf(run.releaseCalls[1]));
    // The databases never leave the mesh, so an interrupted switch leaves none outside.
    assert.equal(run.cluster.postgresql, 'ambient');
    assert.equal(run.cluster.redis, 'ambient');
    assert.match(run.stdout, mesh === 'ambient' ? /services: encrypted/ : /services: not encrypted and not restricted/);
  }
});

test('adds the rules only after the last old pod is gone', () => {
  const run = install(['', '', '', '', ''], { ENCRYPT_TRAFFIC: 'true', ...AMBIENT_ISTIO }, { ...RUNNING, oldpods: '2' });
  assert.equal(run.status, 0, run.stderr);
  const between = run.calls.slice(run.calls.indexOf(run.releaseCalls[0]) + run.releaseCalls[0].length, run.calls.lastIndexOf(run.releaseCalls[1]));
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
    assert.equal(install([yes], { ...KEEP, KEEP_SETTINGS: undefined }, RUNNING).releases.length, 0);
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

// A failed read must never count as "not there" or "off". Lets every read of a run fail in turn, so a
// read that is added without the rule of read_cluster fails here.
test('stops when it cannot read the cluster, whatever it is that it cannot read', async () => {
  const WRITE = /^(helm (upgrade|install|uninstall|repo add)|kubectl (apply|create secret|delete|rollout restart))/;
  // Reads that decide nothing: hints, the version in the last message, the form of a kept certificate.
  const DECIDES_NOTHING = /config current-context|kubernetes\\\.io\/version|\.data\.tls\\\.crt|^helm version|network-check|get service |get certificates|status\.(addresses|loadBalancer)|helm list -n/;
  const rotated = { ...ENCRYPTED, rotation: 'true' };
  const scenarios = [
    [[], KEEP, ENCRYPTED],
    [[], KEEP, { ...ENCRYPTED, mode: 'PERMISSIVE' }],
    [['', '', '', '', ''], { ENCRYPT_TRAFFIC: 'true', CREDENTIAL_ROTATION: 'true', REDIS_TLS: 'true', ...AMBIENT_ISTIO }, rotated],
    [['', '', '', '', ''], { ENCRYPT_TRAFFIC: 'true', STUB_NODE: 'n kind://x v1 containerd://2 {}' }, FRESH],
    [['2', '', '', '', ''], { NETWORK_POLICY: 'true', STUB_CHECK: 'Failed' }, { ...RUNNING, policies: 'true' }],
    [['', '', '', '', ''], { DOMAIN: 'charging.example.com', TLS_ISSUER: 'letsencrypt', STUB_PENDING: '1' }, FRESH],
  ];
  const jobs = [];
  const reads = new Set();
  for (const [answers, env, cluster] of scenarios) {
    const good = await installAsync(answers, env, cluster);
    assert.equal(good.status, 0, good.stdout);
    const calls = good.calls.split('\n');
    for (const read of new Set(calls.filter((l) => /^(kubectl get|helm (get|list|history|status))/.test(l) && !DECIDES_NOTHING.test(l)))) {
      reads.add(read);
      jobs.push(async () => {
        const run = await installAsync(answers, { ...env, STUB_UNREADABLE: read }, cluster);
        assert.notEqual(run.status, 0, `went on without: ${read}`);
        assert.match(run.stdout, /could not read the state of the installed release/, read);
        assert.ok(run.stdout.includes('the cluster said no'), read);
        const after = run.calls.split('\n');
        assert.ok(!after.slice(after.indexOf(read) + 1).some((l) => WRITE.test(l)), `changed something after: ${read}`);
        if (!after.some((l) => WRITE.test(l))) assert.match(run.stdout, /Nothing was changed/, read);
      });
    }
  }
  assert.ok(reads.size > 25, `${reads.size} reads`);
  const workers = Array.from({ length: Math.max(2, Math.floor(availableParallelism() / 2)) }, async () => {
    for (let job = jobs.pop(); job != null; job = jobs.pop()) await job();
  });
  await Promise.all(workers);
});

test('stops when the installed release has no Redis URL, database URL or keys', () => {
  for (const cluster of [ENCRYPTED, { ...RUNNING, rotation: 'true' }]) {
    const run = install([], { ...KEEP, STUB_NO_URL: '1' }, cluster);
    assert.equal(run.status, 1);
    assert.match(run.stdout, /could not read .*: the Redis URL[\s\S]*Nothing was changed/);
    assert.doesNotMatch(run.calls, /helm upgrade/);
  }
  const gone = install([], KEEP, { ...RUNNING, secret: 'my-secret' }, 'get secret my-secret');
  assert.equal(gone.status, 1);
  assert.doesNotMatch(gone.calls, /helm upgrade/);
});
